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
    case recovery = "Backup & Recovery"
    case duplicates = "Find Duplicates"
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

    struct Options: Codable, Equatable {
        var anyKeyword = false
        var anyCondition: Bool?
        var type = ""
        var status = ""
        var tracker = ""
        var minimum = 0
        var maximum = 0
        var days = 0
        var icon = "folder"
        var color = "Blue"
        var routing = "Manual"
        var cleanupDays = 0
        var needsMetadata: Bool {
            !status.isEmpty || !tracker.isEmpty || minimum > 0 || maximum > 0 || days > 0
        }
        static let types = [
            "Video": ["mp4","mov","m4v","mkv","avi","webm"],
            "Music": ["mp3","flac","m4a","wav","aac","ogg"],
            "Documents": ["pdf","epub","txt","docx"],
            "Archives": ["zip","7z","rar","gz","tar"],
            "Disk images": ["iso","dmg","img"]
        ]
    }
    private(set) var options: Options?
    var filters: Options {
        get { options ?? Options() }
        set { options = newValue }
    }
    private var terms: [String] {
        contains.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    var valid: Bool {
        let whitespace = CharacterSet.whitespacesAndNewlines
        let f = filters
        return !name.trimmingCharacters(in: whitespace).isEmpty
            && (!terms.isEmpty || !requiredTag.trimmingCharacters(in: whitespace).isEmpty || !f.type.isEmpty || f.needsMetadata)
            && [f.minimum,f.maximum,f.days].allSatisfy { (0...100000000).contains($0) }
            && (f.maximum == 0 || f.maximum >= f.minimum)
            && (f.routing == "Manual" || (!destination.isEmpty && (f.routing != "On add" || !f.needsMetadata)))
            && [0,7,30,90].contains(f.cleanupDays)
            && (0...2_000_000).contains(limit)
            && (!automatic || !addTag.trimmingCharacters(in: whitespace).isEmpty)
    }

    func matches(_ item: TorrentSummary) -> Bool {
        let f = filters
        if f.anyCondition == true {
            return basicMatch(item.name,item.tags,item.primaryExtension)
                || (!f.status.isEmpty && item.status.rawValue == f.status)
                || (!f.tracker.isEmpty && item.trackerHost.localizedCaseInsensitiveCompare(f.tracker) == .orderedSame)
                || ((f.minimum > 0 || f.maximum > 0) && item.size > 0 &&
                    Double(item.size) >= Double(f.minimum) * 1048576 &&
                    (f.maximum == 0 || Double(item.size) <= Double(f.maximum) * 1048576))
                || (f.days > 0 && item.addedOn > 0 && Date.now.timeIntervalSince1970 - item.addedOn <= Double(f.days) * 86400)
        }
        guard f.status.isEmpty || item.status.rawValue == f.status,
              f.tracker.isEmpty || item.trackerHost.localizedCaseInsensitiveCompare(f.tracker) == .orderedSame,
              f.minimum == 0 && f.maximum == 0 || item.size > 0,
              Double(item.size) >= Double(f.minimum) * 1048576,
              f.maximum == 0 || Double(item.size) <= Double(f.maximum) * 1048576,
              f.days == 0 || (item.addedOn > 0 && Date.now.timeIntervalSince1970 - item.addedOn <= Double(f.days) * 86400)
        else { return false }
        return basicMatch(item.name, item.tags, item.primaryExtension)
    }

    func matches(name: String, tags: [String], primary: String = "") -> Bool {
        !filters.needsMetadata && basicMatch(name, tags, primary)
    }

    private func basicMatch(_ name: String, _ tags: [String], _ primary: String = "") -> Bool {
        if filters.anyCondition == true {
            let ext = primary.isEmpty ? (name as NSString).pathExtension.lowercased() : primary
            let words = terms
            return (!requiredTag.isEmpty && tags.contains(requiredTag))
                || Options.types[filters.type]?.contains(ext) == true
                || (!words.isEmpty && (filters.anyKeyword ? words.contains(where:name.localizedCaseInsensitiveContains)
                    : words.allSatisfy(name.localizedCaseInsensitiveContains)))
        }
        guard requiredTag.isEmpty || tags.contains(requiredTag) else { return false }
        if !filters.type.isEmpty {
            let ext = primary.isEmpty ? (name as NSString).pathExtension.lowercased() : primary
            guard Options.types[filters.type]?.contains(ext) == true else { return false }
        }
        // Preserve literal commas in pre-upgrade rules.
        if options == nil { return contains.isEmpty || name.localizedCaseInsensitiveContains(contains) }
        let words = terms
        return words.isEmpty || (filters.anyKeyword ? words.contains(where: name.localizedCaseInsensitiveContains)
            : words.allSatisfy(name.localizedCaseInsensitiveContains))
    }

    func cleanupEligible(_ item: TorrentSummary, now: Date) -> Bool {
        filters.cleanupDays > 0 && item.status == .stopped && item.progress >= 1 && item.remainingBytes == 0 && item.completedOn > 0
            && now.timeIntervalSince1970 - item.completedOn >= Double(filters.cleanupDays) * 86400
            && matches(item)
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
    private(set) var events: [Entry]
    func log(_ action: String?) {
        if let action {
            events.insert(Entry(name:action,date:.now),at:0)
            if events.count > 100 { events.removeLast(events.count - 100) }
        } else { events.removeAll() }
        defaults.set(try? JSONEncoder().encode(events),forKey:"library.events")
    }
    private(set) var history: [Entry]
    var foldersEnabled: Bool {
        didSet { defaults.set(foldersEnabled, forKey: "library.foldersEnabled") }
    }
    // Keep stored rules available to backup and restore even when disabled.
    var activeFolders: [SmartFolder] { foldersEnabled ? folders : [] }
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
        events = (try? JSONDecoder().decode([Entry].self,from:defaults.data(forKey:"library.events") ?? Data())) ?? []
        days = defaults.integer(forKey: "library.days")
        foldersEnabled = defaults.object(forKey: "library.foldersEnabled") as? Bool ?? true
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
