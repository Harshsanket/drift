// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Darwin
import Foundation
import Observation

enum FileIntegrity {
    static func valid(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.allSatisfy(\.isHexDigit)
    }

    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var before = stat()
        guard fstat(file.fileDescriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var hash = SHA256()
        var count = 0
        while true {
            try Task.checkCancellation()
            guard let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty else { break }
            count += block.count
            hash.update(data: block)
        }
        var after = stat()
        guard stat(url.path, &after) == 0, before.st_dev == after.st_dev,
              before.st_ino == after.st_ino, before.st_size == count, after.st_size == count,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum LibraryTool: String, Identifiable {
    case verify = "Verify File", history = "Download History", folders = "Smart Folders", commands = "Command Palette"
    var id: Self { self }
}


struct SmartFolder: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var contains = ""
    var requiredTag = ""
    var addTag = ""
    var destination = ""
    var limit = 0
    var superSeed = false
    var automatic = false

    var valid: Bool {
        let whitespace = CharacterSet.whitespacesAndNewlines
        return !name.trimmingCharacters(in: whitespace).isEmpty
            && [contains, requiredTag].contains { !$0.trimmingCharacters(in: whitespace).isEmpty }
            && (0...2_000_000).contains(limit)
            && (!automatic || !addTag.trimmingCharacters(in: whitespace).isEmpty)
    }

    func matches(_ item: TorrentSummary) -> Bool {
        matches(name: item.name, tags: item.tags)
    }

    func matches(name: String, tags: [String]) -> Bool {
        (contains.isEmpty || name.localizedCaseInsensitiveContains(contains)) &&
        (requiredTag.isEmpty || tags.contains(requiredTag))
    }

    func conflicts(with other: Self) -> Bool {
        id != other.id && ((!destination.isEmpty && !other.destination.isEmpty && destination != other.destination)
            || (limit > 0 && other.limit > 0 && limit != other.limit))
    }
}

@MainActor @Observable final class TransferLibrary {
    static let shared = TransferLibrary(defaults: .standard)
    struct Entry: Identifiable, Codable {
        var id = UUID()
        let name: String
        let date: Date
    }
    private let defaults: UserDefaults
    private(set) var history: [Entry]
    var folders: [SmartFolder] {
        didSet { defaults.set(try? JSONEncoder().encode(folders), forKey: "library.folders") }
    }
    var days: Int {
        didSet {
            defaults.set(days, forKey: "library.days")
            prune()
        }
    }
    init(defaults: UserDefaults) {
        self.defaults = defaults
        days = defaults.integer(forKey: "library.days")
        folders = (try? JSONDecoder().decode([SmartFolder].self, from: defaults.data(forKey: "library.folders") ?? Data())) ?? []
        history = (try? JSONDecoder().decode([Entry].self, from: defaults.data(forKey: "library.history") ?? Data())) ?? []
        prune()
    }
    func record(_ name: String, at date: Date = .now) {
        guard days > 0 else { return }
        history.insert(Entry(name: String(name.prefix(255)), date: date), at: 0)
        prune(saveChanges: false)
        persist()
    }
    private var lastPrune = Date.distantPast
    func pruneIfDue() {
        if !history.isEmpty && Date.now.timeIntervalSince(lastPrune) >= 3600 { prune() }
    }
    func prune(now: Date = .now, saveChanges: Bool = true) {
        lastPrune = now
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        let old = history.count
        history = Array(history.lazy.filter { $0.date > cutoff && $0.date <= now }.prefix(500))
        if saveChanges && old != history.count { persist() }
    }
    func delete(_ id: UUID? = nil) {
        history.removeAll { id == nil || $0.id == id }
        persist()
    }
    private func persist() {
        defaults.set(history.isEmpty ? nil : try? JSONEncoder().encode(history), forKey: "library.history")
    }
}
