// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import CommonCrypto
import CryptoKit

struct SavedTorrent: Codable, Sendable, Identifiable {
    let id, name, path: String
    let torrent: Data?
    let magnet: String?
    let tags: [String]
    let category: String?
    let download, upload, seedPolicy: Int
    let sequential, edges, superSeed: Bool
    let priorities: [Int]
}

struct LibraryArchive: Codable, Sendable {
    var version = 1
    var date = Date.now
    var items = [SavedTorrent]()
    var folders = [SmartFolder]()
    var schedules = [String: TorrentSchedule]()
    var settings: Preferences?
    var tags = [String]()
    func hasRestoreSelection(selected: Set<String>, settings: Bool, folders: Bool, tags: Bool) -> Bool {
        !selected.isEmpty || (settings && self.settings != nil)
            || (folders && !self.folders.isEmpty) || (tags && !self.tags.isEmpty)
    }

    struct Preferences: Codable, Equatable {
        let notificationTag, menuBehavior: String?
        let background, idlePrevention: Bool?
        let appearance, units, battery, lowPower, network: String
        let download, upload, altDownload, altUpload: Int64
        let notifications: Bool
        let schedule: SpeedSettings.ScheduleConfig
        @MainActor init() {
            let app = AppSettings.shared, speed = SpeedSettings.shared
            appearance = app.appearance.rawValue
            units = app.speedUnit.rawValue
            battery = app.batteryAction.rawValue
            lowPower = app.lowPowerAction.rawValue
            menuBehavior = app.menuBarBehavior.rawValue
            background = app.runInBackground
            idlePrevention = app.preventIdleSleep
            notificationTag = app.notificationTag
            notifications = app.completionNotifications
            network = speed.networkMode
            download = speed.downloadLimit
            upload = speed.uploadLimit
            altDownload = speed.alternativeDownloadLimit
            altUpload = speed.alternativeUploadLimit
            schedule = speed.schedule
        }
        @MainActor func apply(to model: ListViewModel) {
            let app = AppSettings.shared, speed = SpeedSettings.shared
            if let value = Appearance(rawValue: appearance) { app.appearance = value }
            if let value = SpeedUnit(rawValue: units) { app.speedUnit = value }
            if let value = PowerSavingAction(rawValue: battery) { app.batteryAction = value }
            if let value = PowerSavingAction(rawValue: lowPower) { app.lowPowerAction = value }
            if let menuBehavior, let behavior = MenuBarBehavior(rawValue:menuBehavior) { app.menuBarBehavior = behavior }
            if let background { app.runInBackground = background }
            if let idlePrevention { app.preventIdleSleep = idlePrevention }
            app.notificationTag = notificationTag ?? ""
            app.completionNotifications = notifications
            speed.networkMode = network
            speed.downloadLimit = download
            speed.uploadLimit = upload
            speed.alternativeDownloadLimit = altDownload
            speed.alternativeUploadLimit = altUpload
            speed.saveSchedule(schedule)
            speed.evaluateSchedule()
            model.saveSpeedLimits()
        }
    }

    func validate() throws {
        guard version == 1, items.count <= 50000, folders.count <= 5000,
              Set(items.map(\.id)).count == items.count, Set(folders.map(\.id)).count == folders.count,
              folders.allSatisfy({ $0.valid }), schedules.values.allSatisfy({
                  (0..<1440).contains($0.startMinutes) && (0...1440).contains($0.durationMinutes)
                  && [1,2,4,6,12,24].contains($0.intervalHours) && $0.weekdays.isSubset(of: 1...7)
              }) else { throw VaultError.invalid }
        for item in items {
            guard [40,64].contains(item.id.count), item.id.allSatisfy(\.isHexDigit),
                  item.path.hasPrefix("/"), !item.path.utf8.contains(0),
                  (item.torrent != nil) != (item.magnet != nil),
                  item.magnet?.hasPrefix("magnet:?") ?? true,
                  item.priorities.allSatisfy({ (0...7).contains($0) }),
                  (-525600...100000).contains(item.seedPolicy),
                  [item.download,item.upload].allSatisfy({ (-1...Int(Int32.max)).contains($0) })
            else { throw VaultError.invalid }
        }
        if let s = settings {
            guard [s.download,s.upload,s.altDownload,s.altUpload].allSatisfy({ (0...2097151).contains($0) }),
                  (0..<1440).contains(s.schedule.startMinutes), (0...1440).contains(s.schedule.endMinutes)
            else { throw VaultError.invalid }
        }
    }
}

enum VaultError: LocalizedError {
    case invalid, large, password, missing, missingKey
    var errorDescription: String? {
        switch self {
        case .invalid: "Check the password and backup file. Drift couldn’t validate this archive."
        case .large: "The archive exceeds 128 MiB. Export a smaller selection."
        case .password: "Use a password with at least 12 characters."
        case .missingKey: "The local recovery key is missing. Restore device.key from the original Recovery folder before saving or opening snapshots."
        case .missing: "Some downloads changed or are unavailable. Refresh and try again."
        }
    }
}

enum ArchiveCipher {
    static let magic = Data("DRIFT001".utf8)
    static let cap = 128 * 1024 * 1024
    static func key(_ password: String, salt: Data) throws -> SymmetricKey {
        guard password.count >= 12 else { throw VaultError.password }
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = password.withCString { secret in
            salt.withUnsafeBytes { raw in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, password.utf8.count,
                    raw.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600000, &bytes, 32)
            }
        }
        guard result == kCCSuccess else { throw VaultError.invalid }
        return SymmetricKey(data: bytes)
    }
    static func seal(_ archive: LibraryArchive, password: String) throws -> Data {
        try archive.validate()
        let bytes = try JSONEncoder().encode(archive)
        guard bytes.count <= cap - 52 else { throw VaultError.large }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let header = magic + salt
        let box = try AES.GCM.seal(bytes, using: key(password, salt: salt), authenticating: header)
        guard let payload = box.combined else { throw VaultError.invalid }
        return header + payload
    }
    static func open(_ bytes: Data, password: String) throws -> LibraryArchive {
        guard bytes.count <= cap else { throw VaultError.large }
        guard bytes.count >= 52, bytes.starts(with: magic) else { throw VaultError.invalid }
        let header = bytes.prefix(24)
        let secret = try key(password, salt: header.suffix(16))
        do {
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(24))
            let archive = try JSONDecoder().decode(LibraryArchive.self, from: AES.GCM.open(box, using: secret, authenticating: header))
            try archive.validate()
            return archive
        } catch { throw VaultError.invalid }
    }
}

actor RecoveryVault {
    static let shared = RecoveryVault(root: URL.applicationSupportDirectory.appending(path: "Drift/Recovery"))
    let root: URL
    init(root: URL) { self.root = root }

    private func localPassword(create: Bool = false) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = root.appending(path: "device.key")
        if !fm.fileExists(atPath: file.path) {
            guard create, try snapshots().isEmpty else { throw VaultError.missingKey }
            let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try bytes.write(to: file, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let bytes = try Data(contentsOf: file)
        guard bytes.count == 32 else { throw VaultError.invalid }
        return bytes.base64EncodedString()
    }
    private static let kinds: Set<String> = ["Removed", "Preferences", "Snapshot"]

    private func snapshots() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        return try urls.filter { url in
            guard url.pathExtension == "driftbackup" else { return false }
            let name = url.deletingPathExtension().lastPathComponent
            let parts = name.split(separator: "-", maxSplits: 2)
            guard parts.count == 3, UInt64(parts[0]) != nil,
                  Self.kinds.contains(String(parts[1])),
                  UUID(uuidString: String(parts[2])) != nil else { return false }
            let values = try url.resourceValues(forKeys: keys)
            return values.isRegularFile == true && values.isSymbolicLink == false
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    func versions() -> [URL] {
        (try? snapshots()) ?? []
    }
    func save(_ archive: LibraryArchive, kind: String) throws {
        guard Self.kinds.contains(kind) else { throw VaultError.invalid }
        let password = try localPassword(create: true)
        let name = "\(Int(Date.now.timeIntervalSince1970 * 1000))-\(kind)-\(UUID().uuidString).driftbackup"
        try write(archive, to: root.appending(path: name), password: password)
        // Never recurse into a directory, even if a file was replaced after enumeration.
        for old in versions().dropFirst(25) {
            old.withUnsafeFileSystemRepresentation { path in
                if let path { _ = unlink(path) }
            }
        }
    }
    func write(_ archive: LibraryArchive, to url: URL, password: String) throws {
        let bytes = try ArchiveCipher.seal(archive, password: password)
        try bytes.write(to: url, options: .atomic)
    }
    func read(_ url: URL, password: String? = nil) throws -> LibraryArchive {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey,.fileSizeKey,.isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              size <= ArchiveCipher.cap else { throw VaultError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: ArchiveCipher.cap + 1) ?? Data()
        return try ArchiveCipher.open(data, password: password ?? localPassword())
    }
}

// The user chooses an iCloud Drive folder. Keep the password only for this session.
// A changed remote revision always wins a review, never a blind overwrite.
actor SettingsChannel {
    let url: URL
    private let password: String
    private var revision: Data?
    init(folder: URL, password: String) {
        url = folder.appending(path:"Drift Settings.driftbackup")
        self.password = password
    }

    func exchange(_ outgoing: LibraryArchive?) throws -> LibraryArchive? {
        let coordinator = NSFileCoordinator()
        var error: NSError?
        var result: Result<(Data,LibraryArchive?),Error>?
        coordinator.coordinate(writingItemAt:url,options:[],error:&error) { path in
            result = Result {
                let exists = FileManager.default.fileExists(atPath:path.path)
                if exists {
                    let values = try path.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true,
                          (values.fileSize ?? Int.max) <= 8*1024*1024,
                          NSFileVersion.unresolvedConflictVersionsOfItem(at:path)?.isEmpty != false
                    else { throw VaultError.invalid }
                    let data = try Data(contentsOf:path)
                    let digest = Data(SHA256.hash(data:data))
                    if digest != revision {
                        let incoming = try ArchiveCipher.open(data,password:password)
                        guard incoming.items.isEmpty, incoming.schedules.isEmpty, incoming.settings != nil else { throw VaultError.invalid }
                        return (digest,incoming)
                    }
                    if outgoing == nil { return (digest,nil) }
                }
                guard exists || revision == nil, let outgoing, outgoing.settings != nil,
                      outgoing.items.isEmpty, outgoing.schedules.isEmpty else { throw VaultError.missing }
                let bytes = try ArchiveCipher.seal(outgoing,password:password)
                guard bytes.count <= 8*1024*1024 else { throw VaultError.large }
                try bytes.write(to:path,options:exists ? .atomic : .withoutOverwriting)
                return (Data(SHA256.hash(data:bytes)),nil)
            }
        }
        if let error { throw error }
        guard let result else { throw VaultError.missing }
        let (digest,incoming) = try result.get()
        revision = digest
        return incoming
    }
}

@MainActor @Observable final class SettingsSync {
    static let shared = SettingsSync()
    private var worker: Task<Void,Never>?
    private(set) var pending: LibraryArchive?
    private(set) var status = ""
    var active: Bool { worker != nil }

    func stop() {
        worker?.cancel()
        worker = nil
        pending = nil
        status = ""
    }
    func reviewed() {
        pending = nil
        status = "Sharing settings and rules until Drift quits."
    }
    func connect(_ folder:URL,password:String) {
        stop()
        let channel = SettingsChannel(folder:folder,password:password)
        status = "Checking shared settings…"
        worker = Task {
            var previous: LibraryArchive?
            do {
                while !Task.isCancelled {
                    let local = LibraryArchive(folders:TransferLibrary.shared.folders,settings:.init())
                    let changed = local.settings != previous?.settings || local.folders != previous?.folders
                    let remote = try await channel.exchange(changed ? local : nil)
                    try Task.checkCancellation()
                    if let remote {
                        pending = remote
                        status = "Shared settings changed. Review before continuing."
                        while pending != nil { try await Task.sleep(for:.seconds(1)) }
                        previous = LibraryArchive(folders:TransferLibrary.shared.folders,settings:.init())
                        continue
                    }
                    previous = local
                    status = "Sharing settings and rules until Drift quits."
                    try await Task.sleep(for:.seconds(30))
                }
            } catch {
                if !Task.isCancelled { status = error.localizedDescription; worker = nil }
            }
        }
    }
}
