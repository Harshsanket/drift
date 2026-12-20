// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

typealias AutomaticImport = @MainActor (AddSource, AddOptions, @escaping @MainActor (Bool) -> Void) -> Void

struct WatchedFolderRule: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var folderPath: String
    var enabled: Bool = true
    var savePath: String = ""
    var category: String = ""
    var tags: [String] = []
    var startAutomatically: Bool = true
    var deleteAfterAdd: Bool = false
}

/// Monitors user-configured local folders for `.torrent` files and hands them
/// off to the torrent engine automatically.
@MainActor
@Observable
final class WatchedFolderMonitor {
    static let shared = WatchedFolderMonitor()

    private static let storageKey = "drift.watchedFolders"
    private let defaults: UserDefaults
    var rules: [WatchedFolderRule] = []
    private(set) var importedCount = 0
    private struct FileVersion: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let number = attrs[.systemFileNumber] as? NSNumber,
                  let length = attrs[.size] as? NSNumber,
                  let date = attrs[.modificationDate] as? Date else { return nil }
            inode = number.uint64Value
            size = length.uint64Value
            modified = date
        }
    }
    private var processed: [String: FileVersion] = [:]
    // Each queued request may hold a full base64-encoded torrent until the engine replies.
    private static let maxPending = 4
    private var pending = Set<String>()
    private var retryAfter: [String: (FileVersion, Date)] = [:]
    private var timerTask: Task<Void, Never>?
    private var handler: AutomaticImport?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([WatchedFolderRule].self, from: data) {
            rules = decoded
        }
    }

    func start(handler: @escaping AutomaticImport) {
        self.handler = handler
        guard timerTask == nil else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.scanNow(automatic: true)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
        handler = nil
    }

    func addRule(_ rule: WatchedFolderRule) {
        rules.append(rule)
        persist()
        scanNow()
    }

    func updateRule(_ rule: WatchedFolderRule) {
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx] = rule
        persist()
        scanNow()
    }

    func removeRule(id: UUID) {
        rules.removeAll { $0.id == id }
        persist()
    }

    func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    func scanNow(automatic: Bool = false) {
        guard let handler else { return }
        let fm = FileManager.default
        var present = Set<String>()
        for rule in rules where rule.enabled && !rule.folderPath.isEmpty {
            let expanded = NSString(string: rule.folderPath).expandingTildeInPath
            guard let items = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: expanded, isDirectory: true),
                includingPropertiesForKeys: [],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in items where fileURL.pathExtension.lowercased() == "torrent" {
                let path = fileURL.path
                present.insert(path)
                guard pending.count < Self.maxPending, !pending.contains(path), let version = FileVersion(fileURL),
                      processed[path] != version else { continue }
                if automatic, let (failed, date) = retryAfter[path], failed == version, date > .now { continue }
                pending.insert(path)

                let options = AddOptions(
                    savePath: rule.savePath,
                    category: rule.category.isEmpty ? nil : rule.category,
                    tags: rule.tags,
                    startAutomatically: rule.startAutomatically
                )
                handler(.torrentFile(fileURL), options) { [weak self] accepted in
                    guard let self else { return }
                    self.pending.remove(path)
                    guard accepted else {
                        self.retryAfter[path] = (version, Date().addingTimeInterval(60))
                        return
                    }
                    self.retryAfter[path] = nil
                    self.processed[path] = version
                    self.importedCount += 1
                    guard rule.deleteAfterAdd, self.handler != nil, self.rules.contains(rule),
                          FileVersion(fileURL) == version else { return }
                    try? fm.removeItem(at: fileURL)
                }
            }
        }
        processed = processed.filter { present.contains($0.key) }
        retryAfter = retryAfter.filter { present.contains($0.key) }
    }
}
