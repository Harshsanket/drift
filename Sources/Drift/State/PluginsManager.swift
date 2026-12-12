// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

enum PluginKind: String, Codable, Equatable, Sendable {
    case builtIn
    case pythonSearch
}

enum PluginInstallError: LocalizedError {
    case invalidFileURL
    case invalidWebURL
    case fileTooLarge
    case badServerResponse(Int)
    case emptyDownload

    var errorDescription: String? {
        switch self {
        case .invalidFileURL: "Choose a readable .py plugin file."
        case .invalidWebURL: "Enter a valid HTTP or HTTPS plugin URL (e.g. https://…/plugin.py)."
        case .fileTooLarge: "Plugin files must be 1 MB or smaller."
        case .badServerResponse(let code): "Couldn’t download plugin (HTTP \(code))."
        case .emptyDownload: "Downloaded plugin file was empty."
        }
    }
}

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
    var kind: PluginKind = .builtIn
    var fileName: String? = nil
    var sourceURL: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, summary, version, enabled, lastUpdated, statusText, remoteETag, updateAvailable
        case kind, fileName, sourceURL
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
        updateAvailable: Bool = false,
        kind: PluginKind = .builtIn,
        fileName: String? = nil,
        sourceURL: String? = nil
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
        self.kind = kind
        self.fileName = fileName
        self.sourceURL = sourceURL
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
        kind = try container.decodeIfPresent(PluginKind.self, forKey: .kind) ?? .builtIn
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
    }
}

/// Manages installed Drift plugins (built-in search, tracker sync, IP blocklist updater,
/// Jackett/Prowlarr bridge, and user-installed `.py` search plugins) with persisted enablement,
/// TunnelProxy transport, and periodic upstream update detection.
@MainActor
@Observable
final class PluginsManager {
    static let shared = PluginsManager()

    /// Git raw endpoints are checked every 24 hours while Drift is running.
    static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let maxPluginBytes = 1_048_576

    private static let storageKey = "drift.installedPlugins"
    private static let lastCheckKey = "drift.pluginsLastUpdateCheck"
    private static let trackersURL = URL(string: "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt")!
    private static let blocklistURL = URL(string: "https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/firehol_level1.netset")!

    private let defaults: UserDefaults
    private let sessionOverride: URLSession?
    private let pluginsDirectory: URL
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

    var isBuiltInSearchEnabled: Bool {
        plugins.first(where: { $0.id == "built-in-search" })?.enabled ?? true
    }

    var isExternalSearchEnabled: Bool {
        plugins.first(where: { $0.id == "external-search" })?.enabled ?? true
    }

    var enabledPythonPlugins: [(id: String, name: String, scriptURL: URL)] {
        plugins.compactMap { item in
            guard item.kind == .pythonSearch, item.enabled, let fileName = item.fileName else { return nil }
            let url = pluginsDirectory.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (item.id, item.name, url)
        }
    }

    var hasAnySearchSource: Bool {
        isBuiltInSearchEnabled
            || !enabledPythonPlugins.isEmpty
            || (isExternalSearchEnabled && ExternalSearchSettings.shared.isConfigured)
    }

    var isPythonRuntimeAvailable: Bool {
        PythonSearchRunner.findPythonExecutable() != nil
    }

    init(
        defaults: UserDefaults = .standard,
        session: URLSession? = nil,
        pluginsDirectory: URL? = nil
    ) {
        self.defaults = defaults
        self.sessionOverride = session
        if let pluginsDirectory {
            self.pluginsDirectory = pluginsDirectory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.pluginsDirectory = support.appendingPathComponent("Drift/plugins", isDirectory: true)
        }

        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([DriftPluginItem].self, from: data),
           !saved.isEmpty {
            plugins = saved
            mergeMissingDefaults()
        } else {
            plugins = Self.defaultPlugins()
            persist()
        }
    }

    private func mergeMissingDefaults() {
        var changed = false
        for fallback in Self.defaultPlugins() where !plugins.contains(where: { $0.id == fallback.id }) {
            if fallback.id == "built-in-search" {
                plugins.insert(fallback, at: 0)
            } else {
                plugins.append(fallback)
            }
            changed = true
        }
        if changed { persist() }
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

    @discardableResult
    func installPlugin(fromFile url: URL) throws -> DriftPluginItem {
        guard url.isFileURL, url.pathExtension.lowercased() == "py" else {
            throw PluginInstallError.invalidFileURL
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: Self.maxPluginBytes + 1),
              data.count <= Self.maxPluginBytes else {
            throw PluginInstallError.fileTooLarge
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw PythonRunnerError.invalidScript("The selected file is not valid UTF-8 Python text.")
        }
        return try savePythonPlugin(
            text: text,
            fallbackName: url.deletingPathExtension().lastPathComponent,
            sourceURL: nil,
            remoteETag: nil
        )
    }

    @discardableResult
    func installPlugin(fromURL rawURL: String) async throws -> DriftPluginItem {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            throw PluginInstallError.invalidWebURL
        }

        let session = try makeSession()
        defer { if sessionOverride == nil { session.finishTasksAndInvalidate() } }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Drift/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw PluginInstallError.badServerResponse(http.statusCode)
        }
        guard !data.isEmpty else { throw PluginInstallError.emptyDownload }
        guard data.count <= Self.maxPluginBytes else { throw PluginInstallError.fileTooLarge }
        guard let text = String(data: data, encoding: .utf8) else {
            throw PythonRunnerError.invalidScript("Downloaded plugin is not valid UTF-8 Python text.")
        }

        let http = response as? HTTPURLResponse
        let etag = http?.value(forHTTPHeaderField: "ETag") ?? http?.value(forHTTPHeaderField: "Last-Modified")
        let rawName = url.deletingPathExtension().lastPathComponent
        let fallbackName = rawName.isEmpty || rawName == "/" ? host : rawName
        return try savePythonPlugin(
            text: text,
            fallbackName: fallbackName,
            sourceURL: url.absoluteString,
            remoteETag: etag
        )
    }

    func removePlugin(id: String) {
        guard let idx = plugins.firstIndex(where: { $0.id == id }),
              plugins[idx].kind == .pythonSearch else { return }
        if let fileName = plugins[idx].fileName {
            let target = pluginsDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: target)
        }
        plugins.remove(at: idx)
        if pluginsWithUpdates.isEmpty {
            pendingUpdatePrompt = false
        }
        persist()
    }

    private func savePythonPlugin(
        text: String,
        fallbackName: String,
        sourceURL: String?,
        remoteETag: String?
    ) throws -> DriftPluginItem {
        try PythonSearchRunner.validateScriptText(text)
        let metadata = PythonSearchRunner.extractMetadata(fromScriptText: text, fallbackName: fallbackName)
        let slug = Self.sanitizedSlug(fallbackName.isEmpty ? metadata.name : fallbackName)
        let pluginID = "py-\(slug)"
        let fileName = "\(slug).py"

        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let destination = pluginsDirectory.appendingPathComponent(fileName)
        try Data(text.utf8).write(to: destination, options: .atomic)

        let summary: String
        if !metadata.siteURL.isEmpty {
            summary = "Python search plugin · \(metadata.siteURL)"
        } else if let sourceURL {
            summary = "Python search plugin · \(sourceURL)"
        } else {
            summary = "Python search plugin (.py)"
        }

        let item = DriftPluginItem(
            id: pluginID,
            name: metadata.name,
            summary: summary,
            version: metadata.version,
            enabled: true,
            lastUpdated: Date(),
            statusText: sourceURL != nil ? "Installed from web link" : "Installed from .py file",
            remoteETag: remoteETag,
            updateAvailable: false,
            kind: .pythonSearch,
            fileName: fileName,
            sourceURL: sourceURL
        )

        if let existing = plugins.firstIndex(where: { $0.id == pluginID }) {
            plugins[existing] = item
        } else {
            plugins.append(item)
        }
        persist()
        return item
    }

    private static func sanitizedSlug(_ raw: String) -> String {
        let lower = raw.lowercased()
        let chars = lower.map { char -> Character in
            (char.isASCII && (char.isLetter || char.isNumber)) ? char : "-"
        }
        let collapsed = String(chars)
            .split(separator: "-")
            .joined(separator: "-")
        return collapsed.isEmpty ? "plugin-\(UUID().uuidString.prefix(8).lowercased())" : collapsed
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

        var candidates: [(id: String, url: URL)] = [
            ("trackers-sync", Self.trackersURL),
            ("ip-blocklist", Self.blocklistURL),
        ]
        for plugin in plugins where plugin.kind == .pythonSearch && plugin.enabled {
            if let raw = plugin.sourceURL, let url = URL(string: raw) {
                candidates.append((plugin.id, url))
            }
        }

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
            if plugins[idx].kind == .pythonSearch, let sourceURL = plugins[idx].sourceURL {
                do {
                    _ = try await installPlugin(fromURL: sourceURL)
                } catch {
                    if let currentIdx = plugins.firstIndex(where: { $0.id == id }) {
                        plugins[currentIdx].statusText = "Update failed: \(error.localizedDescription)"
                        persist()
                    }
                }
            }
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
                id: "built-in-search",
                name: "Built-in Public Search",
                summary: "Searches public torrent directories directly without Jackett, Prowlarr, or Python plugins.",
                version: "1.0.0",
                enabled: true,
                lastUpdated: nil,
                statusText: "Active"
            ),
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
