// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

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
    private var processedKeys: Set<String> = []
    private var timerTask: Task<Void, Never>?
    private var handler: ((URL, AddOptions) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([WatchedFolderRule].self, from: data) {
            rules = decoded
        }
    }

    func start(handler: @escaping (URL, AddOptions) -> Void) {
        self.handler = handler
        guard timerTask == nil else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.scanNow()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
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

    func scanNow() {
        guard let handler else { return }
        let fm = FileManager.default
        for rule in rules where rule.enabled {
            let expanded = NSString(string: rule.folderPath).expandingTildeInPath
            guard let items = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: expanded, isDirectory: true),
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in items where fileURL.pathExtension.lowercased() == "torrent" {
                let attrs = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard attrs?.isRegularFile ?? true else { continue }
                let mtime = attrs?.contentModificationDate?.timeIntervalSince1970 ?? 0
                let key = "\(fileURL.path)|\(mtime)"
                guard !processedKeys.contains(key) else { continue }
                processedKeys.insert(key)

                let options = AddOptions(
                    savePath: rule.savePath,
                    category: rule.category.isEmpty ? nil : rule.category,
                    tags: rule.tags,
                    startAutomatically: rule.startAutomatically
                )
                handler(fileURL, options)
                importedCount += 1
                writeProbeLog("[watch] imported \(fileURL.lastPathComponent)")

                if rule.deleteAfterAdd {
                    try? fm.removeItem(at: fileURL)
                }
            }
        }
    }
}
