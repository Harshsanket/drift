// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

struct DriftPluginItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var name: String
    var summary: String
    var version: String
    var enabled: Bool
    var lastUpdated: Date?
    var statusText: String
    var remoteETag: String? = nil
    var updateAvailable: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name, summary, version, enabled, lastUpdated, statusText, remoteETag, updateAvailable
    }

    init(
        id: String,
        name: String,
        summary: String,
        version: String,
        enabled: Bool,
        lastUpdated: Date?,
        statusText: String,
        remoteETag: String? = nil,
        updateAvailable: Bool = false
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.version = version
        self.enabled = enabled
        self.lastUpdated = lastUpdated
        self.statusText = statusText
        self.remoteETag = remoteETag
        self.updateAvailable = updateAvailable
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        summary = try container.decode(String.self, forKey: .summary)
        version = try container.decode(String.self, forKey: .version)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        lastUpdated = try container.decodeIfPresent(Date.self, forKey: .lastUpdated)
        statusText = try container.decode(String.self, forKey: .statusText)
        remoteETag = try container.decodeIfPresent(String.self, forKey: .remoteETag)
        updateAvailable = try container.decodeIfPresent(Bool.self, forKey: .updateAvailable) ?? false
    }
}

/// Manages installed Drift plugins (tracker sync, IP blocklist updater, and
/// external indexer bridge) with persisted enablement, TunnelProxy transport,
/// and periodic Git upstream update detection.
@MainActor
@Observable
final class PluginsManager {
    static let shared = PluginsManager()

    /// Git raw endpoints are checked every 24 hours while Drift is running.
    static let checkInterval: TimeInterval = 24 * 60 * 60

    private static let storageKey = "drift.installedPlugins"
    private static let lastCheckKey = "drift.pluginsLastUpdateCheck"
    private static let trackersURL = URL(string: "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt")!
    private static let blocklistURL = URL(string: "https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/firehol_level1.netset")!

    private let defaults: UserDefaults
    private let sessionOverride: URLSession?
    private var updateLoopTask: Task<Void, Never>?
    private var promptedETags: [String: String] = [:]

    var plugins: [DriftPluginItem] = []
    private(set) var busyPluginIDs: Set<String> = []
    var pendingUpdatePrompt = false

    var enabledCount: Int {
        plugins.count { $0.enabled }
    }

    var pluginsWithUpdates: [DriftPluginItem] {
        plugins.filter { $0.enabled && $0.updateAvailable }
    }

    init(defaults: UserDefaults = .standard, session: URLSession? = nil) {
        self.defaults = defaults
        self.sessionOverride = session
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([DriftPluginItem].self, from: data),
           !saved.isEmpty {
            plugins = saved
        } else {
            plugins = Self.defaultPlugins()
            persist()
        }
    }

    func setEnabled(_ enabled: Bool, id: String, engine: (any TorrentEngine)?) {
        guard let idx = plugins.firstIndex(where: { $0.id == id }) else { return }
        plugins[idx].enabled = enabled
        if !enabled {
            plugins[idx].updateAvailable = false
            if id == "ip-blocklist" {
                EngineSettingsStore.shared.draft.ipFilterEnabled = false
                Task { await EngineSettingsStore.shared.apply(to: engine) }
            } else if id == "trackers-sync" {
                EngineSettingsStore.shared.draft.defaultTrackers = []
                Task { await EngineSettingsStore.shared.apply(to: engine) }
            }
            if pluginsWithUpdates.isEmpty {
                pendingUpdatePrompt = false
            }
        }
        persist()
    }

    func startUpdateChecks() {
        guard updateLoopTask == nil else { return }
        updateLoopTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.checkForUpdates(force: false)
                try? await Task.sleep(for: .seconds(Self.checkInterval))
            }
        }
    }

    func checkForUpdates(force: Bool = false) async {
        let lastCheck = defaults.object(forKey: Self.lastCheckKey) as? Date
        if !force, let lastCheck, Date().timeIntervalSince(lastCheck) < Self.checkInterval {
            if !pluginsWithUpdates.isEmpty && shouldPromptForUpdates() {
                pendingUpdatePrompt = true
            }
            return
        }

        let candidates: [(id: String, url: URL)] = [
            ("trackers-sync", Self.trackersURL),
            ("ip-blocklist", Self.blocklistURL),
        ]

        var anyChecked = false
        for candidate in candidates {
            guard let idx = plugins.firstIndex(where: { $0.id == candidate.id }),
                  plugins[idx].enabled,
                  plugins[idx].lastUpdated != nil else { continue }
            anyChecked = true
            if let remoteTag = await fetchRemoteETag(url: candidate.url),
               let localTag = plugins[idx].remoteETag,
               remoteTag != localTag {
                plugins[idx].updateAvailable = true
                plugins[idx].statusText = "New version available to sync"
                persist()
            }
        }

        if anyChecked {
            defaults.set(Date(), forKey: Self.lastCheckKey)
        }
        if !pluginsWithUpdates.isEmpty && shouldPromptForUpdates() {
            pendingUpdatePrompt = true
        }
    }

    func dismissUpdatePrompt() {
        for plugin in pluginsWithUpdates {
            if let tag = plugin.remoteETag {
                promptedETags[plugin.id] = tag
            }
        }
        pendingUpdatePrompt = false
    }

    func syncAvailableUpdates(engine: (any TorrentEngine)?) async {
        pendingUpdatePrompt = false
        let ids = pluginsWithUpdates.map(\.id)
        for id in ids {
            await runAction(id: id, engine: engine)
        }
    }

    func runAction(id: String, engine: (any TorrentEngine)?) async {
        guard !busyPluginIDs.contains(id),
              let idx = plugins.firstIndex(where: { $0.id == id }) else { return }
        busyPluginIDs.insert(id)
        defer { busyPluginIDs.remove(id) }

        switch id {
        case "trackers-sync":
            await syncPublicTrackers(index: idx, engine: engine)
        case "ip-blocklist":
            await syncIPBlocklist(index: idx, engine: engine)
        default:
            break
        }
        if pluginsWithUpdates.isEmpty {
            pendingUpdatePrompt = false
        }
    }

    private func shouldPromptForUpdates() -> Bool {
        pluginsWithUpdates.contains { plugin in
            guard let tag = plugin.remoteETag else { return true }
            return promptedETags[plugin.id] != tag
        }
    }

    private func fetchRemoteETag(url: URL) async -> String? {
        do {
            let session = try makeSession()
            defer { if sessionOverride == nil { session.finishTasksAndInvalidate() } }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.httpMethod = "HEAD"
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) else {
                return nil
            }
            return http.value(forHTTPHeaderField: "ETag")
                ?? http.value(forHTTPHeaderField: "Last-Modified")
        } catch {
            return nil
        }
    }

    private func makeSession() throws -> URLSession {
        try sessionOverride ?? TunnelProxy.makeSession()
    }

    private func syncPublicTrackers(index: Int, engine: (any TorrentEngine)?) async {
        do {
            let session = try makeSession()
            defer { if sessionOverride == nil { session.finishTasksAndInvalidate() } }
            let request = URLRequest(url: Self.trackersURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if let http, http.statusCode >= 400 {
                throw URLError(.badServerResponse)
            }
            let text = String(decoding: data, as: UTF8.self)
            let trackers = text
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && ($0.hasPrefix("udp://") || $0.hasPrefix("http://") || $0.hasPrefix("https://") || $0.hasPrefix("wss://")) }
            guard !trackers.isEmpty else {
                plugins[index].statusText = "No valid trackers returned"
                persist()
                return
            }
            EngineSettingsStore.shared.draft.defaultTrackers = trackers
            await EngineSettingsStore.shared.apply(to: engine)
            plugins[index].enabled = true
            plugins[index].lastUpdated = Date()
            plugins[index].remoteETag = http?.value(forHTTPHeaderField: "ETag")
                ?? http?.value(forHTTPHeaderField: "Last-Modified")
            plugins[index].updateAvailable = false
            plugins[index].statusText = "Synced \(trackers.count) public trackers"
            persist()
        } catch {
            DriftTelemetry.shared.diagnostic("plugin_sync_failed", metrics: ["error_code": Double((error as NSError).code)])
            plugins[index].statusText = "Sync failed: \(error.localizedDescription)"
            persist()
        }
    }

    private func syncIPBlocklist(index: Int, engine: (any TorrentEngine)?) async {
        do {
            let session = try makeSession()
            defer { if sessionOverride == nil { session.finishTasksAndInvalidate() } }
            let request = URLRequest(url: Self.blocklistURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if let http, http.statusCode >= 400 {
                throw URLError(.badServerResponse)
            }
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = support.appendingPathComponent("Drift", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent("blocklist.p2p")
            try data.write(to: target, options: .atomic)

            let lines = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") && !$0.isEmpty }
                .count

            EngineSettingsStore.shared.draft.ipFilterPath = target.path
            EngineSettingsStore.shared.draft.ipFilterEnabled = true
            await EngineSettingsStore.shared.apply(to: engine)

            plugins[index].enabled = true
            plugins[index].lastUpdated = Date()
            plugins[index].remoteETag = http?.value(forHTTPHeaderField: "ETag")
                ?? http?.value(forHTTPHeaderField: "Last-Modified")
            plugins[index].updateAvailable = false
            plugins[index].statusText = "Loaded \(lines) blocklist ranges"
            persist()
        } catch {
            DriftTelemetry.shared.diagnostic("plugin_sync_failed", metrics: ["error_code": Double((error as NSError).code)])
            plugins[index].statusText = "Update failed: \(error.localizedDescription)"
            persist()
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(plugins) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private static func defaultPlugins() -> [DriftPluginItem] {
        [
            DriftPluginItem(
                id: "trackers-sync",
                name: "Public Trackers Sync",
                summary: "Updates Drift's default tracker list from ngosang/trackerslist.",
                version: "1.0.0",
                enabled: true,
                lastUpdated: nil,
                statusText: "Ready to sync"
            ),
            DriftPluginItem(
                id: "ip-blocklist",
                name: "IP Blocklist Updater",
                summary: "Fetches public FireHOL IP blocklists into Drift's engine IP filter.",
                version: "1.0.0",
                enabled: false,
                lastUpdated: nil,
                statusText: "Not synced yet"
            ),
            DriftPluginItem(
                id: "external-search",
                name: "Jackett / Prowlarr Indexer Bridge",
                summary: "Connects Drift's Search pane to your Jackett or Prowlarr indexers.",
                version: "1.0.0",
                enabled: true,
                lastUpdated: nil,
                statusText: ExternalSearchSettings.shared.isConfigured ? "Connected" : "Awaiting provider URL"
            ),
        ]
    }
}
