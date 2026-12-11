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
}

/// Manages installed Drift plugins (tracker sync, IP blocklist updater, and
/// external indexer bridge) with persisted enablement and safe async actions.
@MainActor
@Observable
final class PluginsManager {
    static let shared = PluginsManager()

    private static let storageKey = "drift.installedPlugins"
    private let defaults: UserDefaults
    private let session: URLSession

    var plugins: [DriftPluginItem] = []
    private(set) var busyPluginIDs: Set<String> = []

    var enabledCount: Int {
        plugins.count { $0.enabled }
    }

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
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
        if id == "ip-blocklist", !enabled {
            EngineSettingsStore.shared.draft.ipFilterEnabled = false
            Task { await EngineSettingsStore.shared.apply(to: engine) }
        }
        persist()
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
    }

    private func syncPublicTrackers(index: Int, engine: (any TorrentEngine)?) async {
        let url = URL(string: "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt")!
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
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
            plugins[index].statusText = "Synced \(trackers.count) public trackers"
            persist()
        } catch {
            plugins[index].statusText = "Sync failed: \(error.localizedDescription)"
            persist()
        }
    }

    private func syncIPBlocklist(index: Int, engine: (any TorrentEngine)?) async {
        let url = URL(string: "https://raw.githubusercontent.com/Naunter/BT_BlockLists/master/bt_blocklists.gz")!
        // Fallback plain-text list if needed: FireHOL level1 netset (CIDR format supported by Drift's IP filter parser)
        let cidrURL = URL(string: "https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/firehol_level1.netset")!
        _ = url
        do {
            let (data, response) = try await session.data(from: cidrURL)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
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
            plugins[index].statusText = "Loaded \(lines) blocklist ranges"
            persist()
        } catch {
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
