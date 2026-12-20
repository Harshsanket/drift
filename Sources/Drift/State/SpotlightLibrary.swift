// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Observation

@MainActor @Observable final class SpotlightLibrary {
    static let shared = SpotlightLibrary()
    struct Entry: Codable, Sendable, Equatable {
        let id: String
        let path: String
        let size: Int64
        let device: dev_t
        let inode: ino_t

        static func make(root: String, name: String, size: Int64, id: String = UUID().uuidString) -> Entry? {
            guard root.hasPrefix("/"), !name.hasPrefix("/"), !name.split(separator: "/").contains(".."),
                  !name.utf8.contains(0), !root.utf8.contains(0) else { return nil }
            let base = URL(fileURLWithPath: root).resolvingSymlinksInPath()
            let url = base.appendingPathComponent(name)
            var info = stat()
            guard url.resolvingSymlinksInPath().path == url.path,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else { return nil }
            return Entry(id: id, path: URL(fileURLWithPath: root).appendingPathComponent(name).path,
                         size: size, device: info.st_dev, inode: info.st_ino)
        }
        var valid: Bool {
            let url = URL(fileURLWithPath: path)
            return Self.make(root: url.deletingLastPathComponent().path, name: url.lastPathComponent,
                             size: size, id: id) == self
        }
    }

    private let launcherSource: URL
    private let launcher: URL
    private var installedID: String? {
        var info = stat()
        guard lstat(launcher.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    func opensPrompt(_ url: URL) -> Bool {
        launcherEnabled && url.absoluteString == "drift-download://prompt"
    }

    func setLauncher(_ value: Bool) {
        let manager = FileManager.default
        message = nil
        do {
            if value {
                if installedID == nil {
                    try manager.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try manager.copyItem(at: launcherSource, to: launcher)
                } else if defaults.string(forKey: "spotlight.launcherID") != installedID {
                    throw CocoaError(.fileWriteFileExists)
                }
                guard let id = installedID else { throw CocoaError(.fileWriteUnknown) }
                // Register the installed copy immediately, before Spotlight finishes indexing.
                LSRegisterURL(launcher as CFURL, true)
                defaults.set(launcher.deletingLastPathComponent().path == "/Applications", forKey: "spotlight.launcherSystem")
                defaults.set(id, forKey: "spotlight.launcherID")
            } else {
                if let id = installedID, defaults.string(forKey: "spotlight.launcherID") == id {
                    try manager.trashItem(at: launcher, resultingItemURL: nil)
                }
                defaults.removeObject(forKey: "spotlight.launcherID")
            }
            launcherEnabled = value
            defaults.set(value, forKey: "spotlight.launcher")
        } catch {
            message = "Couldn’t update Drift Add. Check permissions and existing apps in \(launcher.deletingLastPathComponent().path)."
        }
    }

    enum Change: Sendable { case add(Entry), remove([Entry]) }
    let directory: URL
    private let usesFiles: Bool
    private let defaults: UserDefaults
    private let apply: (Change) async throws -> Void
    private(set) var launcherEnabled: Bool
    private(set) var enabled: Bool
    private(set) var busy = false
    private(set) var message: String?
    private(set) var entries: [String: Entry] {
        didSet { defaults.set(try? JSONEncoder().encode(entries), forKey: "spotlight.entries") }
    }
    private var nextCheck = Date.distantPast

    init(defaults: UserDefaults = .standard,
         directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Drift Spotlight"),
         launcherSource: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Drift Add.app"),
         applications: URL? = nil,
         apply: ((Change) async throws -> Void)? = nil) {
        self.launcherSource = launcherSource
        let system = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let user = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let existing = defaults.object(forKey: "spotlight.launcherSystem") as? Bool ?? false
        let preferSystem = defaults.string(forKey: "spotlight.launcherID") == nil
            ? FileManager.default.isWritableFile(atPath: system.path) : existing
        self.launcher = (applications ?? (preferSystem ? system : user)).appendingPathComponent("Drift Add.app")
        self.defaults = defaults
        self.directory = directory
        usesFiles = apply == nil
        self.apply = apply ?? { change in
            try await Task.detached(priority: .utility) {
                try Self.write(change, directory: directory)
            }.value
        }
        launcherEnabled = false
        enabled = defaults.bool(forKey: "spotlight.enabled")
        entries = (try? JSONDecoder().decode([String: Entry].self, from: defaults.data(forKey: "spotlight.entries") ?? Data())) ?? [:]
        if let id = installedID {
            launcherEnabled = defaults.bool(forKey: "spotlight.launcher") && defaults.string(forKey: "spotlight.launcherID") == id
        }
    }

    // The shortcut contains only an opaque ID. Never trust a path supplied by a document.
    nonisolated static func shortcut(_ entry: Entry, in directory: URL) -> URL {
        var name = URL(fileURLWithPath: entry.path).lastPathComponent
        while name.utf8.count > 190 { name.removeLast() }
        return directory.appendingPathComponent("Drift – " + name + " – " + entry.id.prefix(12) + ".driftlink")
    }

    nonisolated private static func matches(_ entry: Entry, in directory: URL) -> Bool {
        let file = shortcut(entry, in: directory)
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == entry.id.utf8.count else { return false }
        return (try? Data(contentsOf: file)) == Data(entry.id.utf8)
    }

    nonisolated private static func write(_ change: Change, directory: URL) throws {
        let manager = FileManager.default
        let parent = directory.deletingLastPathComponent().resolvingSymlinksInPath()
        guard directory.resolvingSymlinksInPath().path == parent.appendingPathComponent(directory.lastPathComponent).path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        switch change {
        case .add(let entry):
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try Data(entry.id.utf8).write(to: shortcut(entry, in: directory), options: .withoutOverwriting)
        case .remove(let entries):
            for entry in entries {
                let url = shortcut(entry, in: directory)
                var info = stat()
                if lstat(url.path, &info) != 0 {
                    if errno == ENOENT { continue }
                    throw CocoaError(.fileReadNoPermission)
                }
                guard matches(entry, in: directory) else { continue }
                // unlink cannot recursively remove a substituted directory.
                if unlink(url.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteNoPermission) }
            }
            // Only succeeds for an empty folder.
            if !entries.isEmpty { _ = rmdir(directory.path) }
        }
    }

    func setEnabled(_ value: Bool) async {
        guard !busy else { return }
        enabled = value
        defaults.set(value, forKey: "spotlight.enabled")
        if !value || defaults.bool(forKey: "spotlight.pendingClear") { await clear() }
    }

    func clear() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        defaults.set(true, forKey: "spotlight.pendingClear")
        do {
            try await apply(.remove(Array(entries.values)))
            entries = [:]
            defaults.removeObject(forKey: "spotlight.pendingClear")
            message = nil
        } catch { message = "Spotlight cleanup failed. Drift will retry." }
    }

    func toggle(root: String, name: String, size: Int64) async {
        guard enabled, !busy, !defaults.bool(forKey: "spotlight.pendingClear") else { return }
        busy = true
        defer { busy = false }
        let path = URL(fileURLWithPath: root).appendingPathComponent(name).path
        do {
            if let existing = entries[path] {
                try await apply(.remove([existing]))
                entries[path] = nil
            } else {
                guard let entry = await Task.detached(operation: { Entry.make(root: root, name: name, size: size) }).value else {
                    message = "Cannot index this file. Check its location and size."
                    return
                }
                entries[path] = entry
                do { try await apply(.add(entry)) }
                catch { entries[path] = nil; throw error }
            }
            message = nil
        } catch { message = "Couldn’t update Spotlight. Try again." }
    }

    func pruneIfDue() {
        guard !busy, Date() >= nextCheck else { return }
        nextCheck = Date().addingTimeInterval(60)
        if defaults.bool(forKey: "spotlight.pendingClear") {
            Task { await clear() }
        } else if !entries.isEmpty {
            Task { await prune() }
        }
    }

    func prune() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let snapshot = entries
        let folder = directory
        let checkLinks = usesFiles
        let stale = await Task.detached(priority: .utility) {
            snapshot.values.filter { !$0.valid || (checkLinks && !Self.matches($0, in: folder)) }
        }.value
        guard !stale.isEmpty else { return }
        do {
            try await apply(.remove(stale))
            var remaining = snapshot
            for entry in stale { remaining[entry.path] = nil }
            entries = remaining
        } catch { message = "Couldn’t remove missing files from Spotlight. Drift will retry." }
    }

    @discardableResult
    func reveal(_ url: URL, select: @escaping @MainActor (URL) -> Void = {
        NSWorkspace.shared.activateFileViewerSelecting([$0])
    }) -> Bool {
        guard enabled, url.isFileURL, url.pathExtension == "driftlink",
              !defaults.bool(forKey: "spotlight.pendingClear"),
              url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              let entry = entries.values.first(where: { Self.shortcut($0, in: directory).lastPathComponent == url.lastPathComponent })
        else { return false }
        let folder = directory
        Task {
            // A disconnected volume can block stat. Recheck consent after the wait.
            let valid = await Task.detached { Self.matches(entry, in: folder) && entry.valid }.value
            guard valid, enabled, entries[entry.path] == entry else { return }
            select(URL(fileURLWithPath: entry.path))
        }
        return true
    }
}
