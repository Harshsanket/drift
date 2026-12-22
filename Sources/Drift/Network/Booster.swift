// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import os

/// Plexo-style download accelerator for Drift's own (direct) downloads:
/// one logical file fetched through a pool of parallel ranged HTTP(S)
/// requests, each pool member picking the next unfinished chunk — faster
/// connections can finish more requests. Persisted byte offsets support resume.
/// Selected interfaces are used only outside Drift's configured tunnel.
/// The torrent engine handles BitTorrent peer connections separately.
@MainActor
@Observable
final class DownloadCenter {
    static let shared = DownloadCenter()
    var torrentCount: () -> Int = { 0 }
    var admissionLimit = UserDefaults.standard.integer(forKey: "directAdmissionLimit") {
        didSet {
            UserDefaults.standard.set(admissionLimit, forKey: "directAdmissionLimit")
            coordinate()
        }
    }
    private var waiting: [DirectDownload] = []
    private var pump: Task<Void,Never>?
    private var revision = 0
    private(set) var queueError: String?

    func enqueueIfNeeded(_ file: DirectDownload) -> Bool {
        guard admissionLimit > 0, downloads.contains(where: { $0 === file }) else { return false }
        if !waiting.contains(where: { $0 === file }) { waiting.append(file) }
        coordinate()
        return true
    }

    func coordinate() {
        revision &+= 1
        guard pump == nil else { return }
        pump = Task { [weak self] in await self?.reconcile() }
    }

    private func reconcile() async {
        defer { pump = nil }
        while true {
            let version = revision
            waiting.removeAll { $0.status != .idle }
            let limit = max(0, admissionLimit)
            let active = downloads.filter { $0.status == .running || $0.status == .probing }
            if limit > 0 && active.count > limit {
                for file in active.prefix(active.count - limit) {
                    file.pause()
                    waiting.append(file)
                    file.markQueued()
                }
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            var running = torrentCount()
            // Leave a fair share for queued torrents, without preempting
            // already admitted files when a torrent arrives.
            let share = min(limit / 2, running)
            let slots = min(max(active.count, limit - share), active.count + waiting.count, limit)
            if let engine = EngineHolder.shared.current as? EmbeddedEngine {
                do {
                    running = try await engine.reserveQueue(limit: limit, files: slots)
                    queueError = nil
                } catch {
                    queueError = "Waiting for the torrent engine to synchronize the queue."
                    if !engine.isConnected { return }
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
            }
            guard version == revision else { continue }
            let available = limit == 0 ? waiting.count : max(0, min(slots, limit - running) - active.count)
            for _ in 0..<min(available, waiting.count) {
                let file = waiting.removeFirst()
                if file.status == .idle { file.startAdmitted() }
            }
            if waiting.isEmpty && version == revision { return }
            try? await Task.sleep(for: .milliseconds(350))
        }
    }

    static func httpURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http","https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private(set) var downloads: [DirectDownload] = []
    /// Live torrent piece-boost tasks (Connection Booster's torrent mode).
    private(set) var boosts: [TorrentBoostTask] = []
    /// Eligibility of known downloading torrents, keyed by hash:
    /// count of HTTP web seeds the server reports.
    var boostable: [String: BoostEligibility] = [:]
    private var autoBoostedHashes: Set<String> = []

    private init() {
        for record in DownloadSidecar.storedRecords() {
            downloads.append(DirectDownload(sidecar: record))
        }
    }

    /// Starts a piece boost for a torrent. Returns the task even when
    /// planning fails (it carries the error row).
    @MainActor
    @discardableResult
    func startBoost(
        id: String, name: String, extraMirror: String? = nil
    ) -> TorrentBoostTask? {
        guard BoosterSettings.shared.enabled else {
            writeProbeLog("[booster] boost ignored: booster disabled")
            return nil
        }
        guard let real = EngineHolder.shared.current else {
            writeProbeLog("[booster] boost needs a connected engine")
            return nil
        }
        guard real.loadTorrents().contains(where: { $0.id == id && $0.status != .stopped }) else { return nil }
        let existing = boosts.first { $0.hash == id && $0.status != .failed && $0.status != .done }
        if let existing { return existing }
        let task = TorrentBoostTask(
            engine: real, hash: id, torrentName: name,
            extraMirror: extraMirror
        )
        boosts.append(task)
        task.start()
        writeProbeLog("[booster] boost queued id=\(id) name=\(name.prefix(60))")
        return task
    }

    func allowAutoBoostOnResume(_ ids: [String]) {
        autoBoostedHashes.subtract(ids)
    }

    func cancelBoost(_ task: TorrentBoostTask) {
        task.cancel()
    }

    /// ListViewModel feeds downloading torrents here every refresh tick so
    /// the UI (row badge + context menu) can show which torrents are
    /// boostable. The map mirrors the active download set: entries are
    /// pruned when a torrent stops, and cleared while the booster is off.
    func noteDownloadingTorrents(_ torrents: [(hash: String, name: String, savePath: String)]) async {
        guard BoosterSettings.shared.enabled else {
            boostable = [:]
            return
        }
        let seen = Set(torrents.map(\.hash))
        boostable = boostable.filter { seen.contains($0.key) }
        guard !torrents.isEmpty else { return }
        guard let real = EngineHolder.shared.current else { return }
        for torrent in torrents {
            let current = boostable[torrent.hash]
            let usable: [String]
            if let current, Date().timeIntervalSince(current.fresh) < 3600 {
                usable = current.seeds
            } else {
                let seeds = await real.webSeedURLs(id: torrent.hash)
                usable = seeds.filter { TorrentBoostSource.url($0) != nil }
                boostable[torrent.hash] = BoostEligibility(
                    webSeedCount: usable.count, seeds: Array(usable.prefix(6)), fresh: Date()
                )
            }
            if BoosterSettings.shared.autoBoostWebSeeds,
               !usable.isEmpty,
               !autoBoostedHashes.contains(torrent.hash) {
                autoBoostedHashes.insert(torrent.hash)
                startBoost(id: torrent.hash, name: torrent.name)
            }
        }
    }

    func eligibility(for hash: String) -> BoostEligibility? {
        boostable[hash]
    }

    func remove(_ download: DirectDownload) {
        TorrentScheduleStore.shared.setSchedule(.init(), for: "direct:" + download.id)
        if download.status == .done {
            DownloadSidecar.forget(id: download.id)
        } else {
            download.deleteEverything()
        }
        downloads.removeAll { $0 === download }
        writeProbeLog("[booster] removed id=\(download.id)")
    }

    @discardableResult
    func startDirectDownload(url: URL, destinationFolder: String, startImmediately: Bool = true) -> DirectDownload {
        if let existing = existing(url: url, folder: destinationFolder) { return existing }
        let settings = BoosterSettings.shared
        let folder = URL(fileURLWithPath: destinationFolder, isDirectory: true)
        let component = url.lastPathComponent
        let name = ["", "/", ".", ".."].contains(component) || component.contains("/") ? "download" : component
        var dest = folder.appendingPathComponent(name)
        var suffix = 1
        while FileManager.default.fileExists(atPath: dest.path) || downloads.contains(where: { $0.destination == folder.path && $0.fileName == dest.lastPathComponent }) {
            dest = folder.appendingPathComponent("\(suffix)-\(name)")
            suffix += 1
        }
        let dl = DirectDownload(
            url: url,
            destination: folder.path,
            fileName: dest.lastPathComponent,
            streams: settings.enabled ? settings.streamCount : 1,
            allowCellular: settings.allowCellular,
            slowModeMbps: settings.slowModeMbps > 0 ? settings.slowModeMbps : nil
        )
        downloads.insert(dl, at: 0)
        if startImmediately { dl.start() } else { dl.pause() }
        return dl
    }

    /// UI escape hatch for "Open Destination Folder": verdict gate only —
    /// the UI never decides by itself whether an arbitrary path may be
    /// fed into an NSWorkspace open call.
    func openDestinationFolder(_ expanded: String) -> Bool {
        FileGateway.canOpenDirectory(forDisplay: expanded)
    }
}

/// Elongated web-seed availability snapshot for one torrent.
struct BoostEligibility {
    var webSeedCount: Int
    var seeds: [String]
    var fresh: Date

    var boostable: Bool { webSeedCount > 0 }
}

/// Shared access to the connected engine for booster-adjacent surfaces
/// (lives alongside ListViewModel, which owns the engine lifecycle).
@MainActor
final class EngineHolder {
    static let shared = EngineHolder()
    var current: (any TorrentEngine)?
}

/// Booster settings for the Connection Booster (Drift-direct downloads).
@MainActor
@Observable
final class BoosterSettings {
    static let shared = BoosterSettings()

    private static let storageKey = "drift.boosterConfig"

    enum StreamMode: String, CaseIterable, Identifiable, Codable {
        case auto
        case fixed

        var id: String { rawValue }

        var label: String {
            switch self {
            case .auto: "Auto"
            case .fixed: "Fixed"
            }
        }
    }

    var mode: StreamMode
    var fixedStreams: Int
    /// 0 = no cap.
    var slowModeMbps: Double
    var allowCellular: Bool
    /// Master switch for the Connection Booster (piece boosting + direct
    /// downloads); disabled inbound torrents are never touched.
    var enabled: Bool
    var autoBoostWebSeeds: Bool
    /// Optional cellular/metered interface cap in Mbps (0 = unlimited).
    var cellularCapMbps: Double
    /// Optional daily metered data budget in MB (0 = unlimited).
    var dailyBudgetMB: Int

    var streamCount: Int {
        mode == .auto ? 6 : max(1, min(16, fixedStreams))
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(Backup.self, from: data) {
            mode = decoded.mode
            fixedStreams = decoded.fixedStreams
            slowModeMbps = 0
            allowCellular = decoded.allowCellular
            enabled = decoded.enabled
            autoBoostWebSeeds = decoded.autoBoostWebSeeds ?? true
            cellularCapMbps = decoded.cellularCapMbps ?? 0
            dailyBudgetMB = decoded.dailyBudgetMB ?? 0
        } else {
            mode = .auto
            fixedStreams = 6
            slowModeMbps = 0
            allowCellular = false
            enabled = true
            autoBoostWebSeeds = true
            cellularCapMbps = 0
            dailyBudgetMB = 0
        }
    }

    func save() {
        let backup = Backup(
            mode: mode,
            fixedStreams: fixedStreams,
            slowModeMbps: slowModeMbps,
            allowCellular: allowCellular,
            enabled: enabled,
            autoBoostWebSeeds: autoBoostWebSeeds,
            cellularCapMbps: cellularCapMbps,
            dailyBudgetMB: dailyBudgetMB
        )
        if let data = try? JSONEncoder().encode(backup) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
        writeProbeLog(
            "[booster] settings saved mode=\(mode.rawValue)"
                + " streams=\(streamCount) slow=\(slowModeMbps) enabled=\(enabled)"
        )
    }

    private struct Backup: Codable {
        var mode: StreamMode
        var fixedStreams: Int
        var slowModeMbps: Double
        var allowCellular: Bool
        var enabled: Bool
        var autoBoostWebSeeds: Bool?
        var cellularCapMbps: Double?
        var dailyBudgetMB: Int?
    }
}

/// Chunk state persisted per download so pause + relaunch resume where the
/// file left off. Encoded/decoded as one JSON blob in UserDefaults.
struct DownloadSidecar: Codable {
    struct FileIdentity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    var fileIdentity: FileIdentity? = nil

    struct Chunk: Codable {
        var index: Int
        var offset: Int64
        var length: Int64
        var written: Int64
    }

    static func storedRecords() -> [DownloadSidecar] {
        let defaults = UserDefaults.standard
        let ids = defaults.stringArray(forKey: "drift.download.ids") ?? []
        var records: [DownloadSidecar] = []
        for id in ids {
            if let data = defaults.data(forKey: "drift.download.\(id)"),
               let record = try? JSONDecoder().decode(DownloadSidecar.self, from: data) {
                records.append(record)
            }
        }
        return records
    }

    static func persist(_ record: DownloadSidecar) {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: "drift.download.\(record.id)")
            var ids = defaults.stringArray(forKey: "drift.download.ids") ?? []
            if !ids.contains(record.id) { ids.append(record.id) }
            defaults.set(ids, forKey: "drift.download.ids")
        }
    }

    static func forget(id: String) {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "drift.download.\(id)")
        var ids = defaults.stringArray(forKey: "drift.download.ids") ?? []
        ids.removeAll { $0 == id }
        defaults.set(ids, forKey: "drift.download.ids")
    }

    var id: String
    var url: URL
    var destination: String
    var fileName: String
    var etag: String?
    var total: Int64
    var chunks: [Chunk]
    var streams: Int
    var allowCellular: Bool
    var slowModeMbps: Double

    var writtenTotal: Int64 { chunks.reduce(0) { $0 + $1.written } }

    var isComplete: Bool {
        !chunks.isEmpty && !chunks.contains { $0.written < $0.length }
    }
}

enum DownloadError: Error, LocalizedError {
    case rangeRejected, budgetReached, routeUnavailable, diskFull, sourceChanged, destinationChanged

    var errorDescription: String? {
        switch self {
        case .rangeRejected:
            "The server returned an invalid byte range or an unknown file size."
        case .budgetReached: "Daily network budget reached. Increase the budget or resume after midnight."
        case .routeUnavailable: "Selected network unavailable or blocked by routing settings. Check Speed and Connection, then resume."
        case .diskFull: "Low disk space. Free space on the destination volume, then resume."
        case .destinationChanged: "Another file occupies this download location. Move it aside before resuming."
        case .sourceChanged: "The remote file changed. Choose a new location to restart safely."
        }
    }
}

/// One direct download: planning, parallel ranged agents, progress, resume.
@MainActor
@Observable
final class DirectDownload {
    enum Status: String, Sendable {
        case idle
        case probing
        case running
        case paused
        case done
        case failed
    }

    private struct State {
        var sidecar: DownloadSidecar
        var claimed: Set<Int> = []
        var runTask: Task<Void, Never>?
        var speedMarkDate = Date()
        var speedMarkBytes: Int64 = 0
    }

    let id: String
    private(set) var url: URL
    let destination: String
    let fileName: String
    let streams: Int
    let allowCellular: Bool

    private var initializationComplete = false
    private(set) var status: Status = .idle {
        didSet {
            // Restoring DownloadCenter.shared must not recursively access that
            // singleton through the power activity provider during its init.
            if initializationComplete {
                if status == .failed && oldValue != .failed && AppSettings.shared.completionNotifications {
                    MacAlerts.post("Download failed", category: "drift.failed", id: "direct:" + id)
                }
                PowerManagementManager.shared.synchronizeActivity()
                if DownloadCenter.shared.admissionLimit > 0 && [.done,.paused,.failed].contains(status) {
                    DownloadCenter.shared.coordinate()
                }
            }
        }
    }
    private(set) var phase: String = ""
    private(set) var writtenBytes: Int64 = 0
    private(set) var totalBytes: Int64 = 0
    private(set) var liveSpeedBps: Double = 0
    private var estimate = RateEstimate()
    private(set) var estimatedSeconds: TimeInterval?
    private(set) var errorMessage: String = ""
    /// Number of successful ranged agent pulls (parallelism evidence).
    private(set) var completedFetches = 0

    private var writeHandle: FileHandle?
    private var supportsRanges = true
    private var budget = StreamBudget(maximum: 1, automatic: false)
    private var lastSpaceCheck = Date.distantPast
    private var lastCheckpoint = Date.distantPast

    private let state = OSAllocatedUnfairLock<State>(initialState: State(sidecar: DownloadSidecar(
        id: "", url: URL(string: "about:blank")!, destination: "", fileName: "",
        etag: nil, total: 0, chunks: [], streams: 1, allowCellular: false, slowModeMbps: 0
    )))

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(writtenBytes) / Double(totalBytes)
    }

    var completedChunkCount: Int {
        state.withLock { $0.sidecar.chunks.filter { $0.written >= $0.length }.count }
    }

    var chunkCount: Int {
        state.withLock { $0.sidecar.chunks.count }
    }

    var agentCount: Int { streams }

    // MARK: - Inits

    init(url: URL, destination: String, fileName: String? = nil, streams: Int, allowCellular: Bool, slowModeMbps: Double?) {
        self.id = UUID().uuidString
        self.url = url
        self.destination = destination
        self.fileName = fileName ?? (url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent)
        self.streams = max(1, min(16, streams))
        self.allowCellular = allowCellular
        state.withLock {
            $0.sidecar = DownloadSidecar(
                id: id, url: url, destination: destination,
                fileName: self.fileName, etag: nil, total: 0,
                chunks: [], streams: self.streams,
                allowCellular: allowCellular, slowModeMbps: slowModeMbps ?? 0
            )
        }
        initializationComplete = true
    }

    init(sidecar: DownloadSidecar) {
        id = sidecar.id
        url = sidecar.url
        destination = sidecar.destination
        fileName = sidecar.fileName
        streams = sidecar.streams
        allowCellular = sidecar.allowCellular
        totalBytes = sidecar.total
        writtenBytes = sidecar.writtenTotal
        state.withLock { $0.sidecar = sidecar }
        status = sidecar.isComplete ? .done : .paused
        phase = sidecar.isComplete ? "complete" : "resumable"
        initializationComplete = true
    }

    // MARK: - Sidecar

    private func persist() {
        let sidecar = state.withLock { $0.sidecar }
        DownloadSidecar.persist(sidecar)
    }

    // MARK: - Start/pause

    func start() {
        guard status != .running, status != .probing, status != .done else { return }
        if state.withLock({ $0.runTask != nil }) {
            // Resume can arrive while the previous run is draining cancelled requests.
            // Reserve the intent, then recheck queue and power policy after cleanup.
            if status == .paused {
                resumeWhenStopped = true
                status = .probing
                phase = "Resuming"
            }
            return
        }
        if DownloadCenter.shared.enqueueIfNeeded(self) {
            markQueued()
            return
        }
        startAdmitted()
    }

    func replaceLink(_ candidate: URL) -> Bool {
        guard status == .failed || status == .paused,
              DownloadCenter.httpURL(candidate.absoluteString) == candidate,
              state.withLock({ $0.runTask == nil }) else { return false }
        let old = state.withLock { $0.sidecar }
        guard old.writtenTotal == 0 || (candidate.host == url.host && candidate.scheme == url.scheme &&
            candidate.port == url.port && candidate.path == url.path &&
            old.etag?.hasPrefix("\"") == true && old.etag?.hasSuffix("\"") == true) else { return false }
        url = candidate
        state.withLock { $0.sidecar.url = candidate }
        persist()
        start()
        return true
    }

    fileprivate func markQueued() {
        status = .idle
        phase = "Queued"
        persist()
    }

    private var awaitingProtection = false

    func protectionChanged(blocked: Bool) {
        if blocked, status == .running || status == .probing {
            pause()
            awaitingProtection = true
            phase = "Waiting for VPN or allowance"
        } else if !blocked && awaitingProtection {
            awaitingProtection = false
            start()
        }
    }

    fileprivate func startAdmitted() {
        if TunnelProxy.isBlocked {
            awaitingProtection = true
            status = .paused
            phase = "Waiting for VPN or allowance"
            return
        }
        awaitingProtection = false
        guard state.withLock({ $0.runTask == nil }) else {
            resumeWhenStopped = true
            status = .paused
            return
        }
        if PowerManagementManager.shared.deferFile(id) {
            status = .paused
            phase = SpeedSettings.shared.focus == .pause ? "Paused by Focus" : "Paused for power saving"
            persist()
            return
        }
        errorMessage = ""
        status = .probing
        phase = "probing"
        let runTask = Task { await run() }
        state.withLock { $0.runTask = runTask }
    }

    private var resumeWhenStopped = false

    func resumeAfterPowerPause() {
        if state.withLock({ $0.runTask != nil }) { resumeWhenStopped = true }
        else { start() }
    }

    func pause(forPower: Bool = false) {
        awaitingProtection = false
        resumeWhenStopped = false
        if !forPower { PowerManagementManager.shared.cancelFile(id) }
        state.withLock { $0.runTask?.cancel() }
        try? writeHandle?.close()
        writeHandle = nil
        status = .paused
        phase = forPower ? (SpeedSettings.shared.focus == .pause ? "Paused by Focus" : "Paused for power saving") : "paused"
        persist()
    }

    /// UI cancel: removes the record wholly (partial file deleted too).
    func deleteEverything() {
        pause()
        forgetSidecar()
        deletePartialFile()
    }

    private func forgetSidecar() {
        let sidecar = state.withLock { state -> DownloadSidecar? in
            state.runTask = nil
            return state.sidecar
        }
        guard let sidecar else { return }
        DownloadSidecar.forget(id: sidecar.id)
    }

    private func deletePartialFile() {
        let url = partialFileURL()
        guard matchesPartialFile(url) else { return }
        // unlink cannot recursively remove a directory that replaced the download.
        _ = unlink(url.path)
    }

    private func partialFileURL() -> URL {
        URL(fileURLWithPath: destination)
            .appendingPathComponent(fileName)
    }

    private func matchesPartialFile(_ url: URL) -> Bool {
        guard let expected = state.withLock({ $0.sidecar.fileIdentity }) else { return false }
        var info = stat()
        return lstat(url.path, &info) == 0 && DownloadSidecar.FileIdentity(info) == expected
    }

    /// Reserve a new name atomically. Resume only the file owned by this transfer.
    func openPartialFile() throws -> FileHandle {
        guard !fileName.isEmpty, ![".", ".."].contains(fileName),
              !fileName.contains("/"), !fileName.utf8.contains(0) else { throw DownloadError.destinationChanged }
        let url = partialFileURL()
        let old = state.withLock { $0.sidecar }
        let flags = O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        var fd = open(url.path, flags | O_CREAT | O_EXCL, 0o600)
        let created = fd >= 0
        if !created && errno == EEXIST {
            // Pre-3.3.2 records have no identity. Only adopt a partial with saved progress.
            guard old.fileIdentity != nil || old.writtenTotal > 0 else { throw DownloadError.destinationChanged }
            fd = open(url.path, flags)
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, let identity = DownloadSidecar.FileIdentity(info),
              created || old.fileIdentity == nil || old.fileIdentity == identity else {
            try? handle.close()
            throw DownloadError.destinationChanged
        }
        let extent = old.chunks.filter { $0.written > 0 }.map { $0.offset + $0.written }.max() ?? 0
        guard created || (info.st_size >= extent && info.st_size <= old.total) else {
            try? handle.close()
            throw DownloadError.sourceChanged
        }
        state.withLock { state in
            state.sidecar.fileIdentity = identity
            if created {
                for index in state.sidecar.chunks.indices { state.sidecar.chunks[index].written = 0 }
                state.speedMarkBytes = 0
            }
        }
        writtenBytes = state.withLock { $0.sidecar.writtenTotal }
        persist()
        return handle
    }

    // MARK: - Coordination

    private func run() async {
        defer {
            state.withLock {
                $0.runTask = nil
                $0.claimed.removeAll()
            }
            if resumeWhenStopped {
                resumeWhenStopped = false
                if status == .probing { status = .paused }
                if status == .paused { start() }
            }
        }
        guard !Task.isCancelled else { return }
        let session: URLSession
        do {
            session = try Self.agentSession(allowCellular: allowCellular)
        } catch {
            errorMessage = error.localizedDescription
            status = .failed
            return
        }
        defer { session.finishTasksAndInvalidate() }
        do {
            totalBytes = try await probe(session: session)
            try Task.checkCancellation()
            try checkSpace()
        } catch {
            guard !Task.isCancelled else { return }
            fail(error)
            return
        }
        let handle: FileHandle
        do { handle = try openPartialFile() }
        catch { fail(error); return }
        writeHandle = handle
        // Exclude probing and time spent paused from the first rate sample.
        state.withLock {
            $0.speedMarkDate = Date()
            $0.speedMarkBytes = 0
        }
        status = .running
        budget = StreamBudget(maximum: supportsRanges ? streams : 1,
                              automatic: BoosterSettings.shared.mode == .auto)
        do {
            try await transfer(using: session)
            try handle.synchronize()
            guard matchesPartialFile(partialFileURL()) else { throw DownloadError.destinationChanged }
        } catch {
            if !Task.isCancelled { fail(error) }
        }
        try? handle.close()
        writeHandle = nil
        liveSpeedBps = 0
        estimate = RateEstimate()
        estimatedSeconds = nil
        if Task.isCancelled || status != .running {
            if status == .running { status = .paused }
            return
        }
        let complete = state.withLock { $0.sidecar.isComplete }
        if complete {
            status = .done
            TransferLibrary.shared.record(fileName)
            let key = "direct:" + id
            let schedule = TorrentScheduleStore.shared.schedule(for: key)
            if AppSettings.shared.completionNotifications || (schedule.enabled && schedule.notifyOnCompletion) {
                CompletionMonitor.shared.sendCompletion(id: key, name: fileName)
            }
            phase = "complete"
            let sidecar = state.withLock { $0.sidecar }
            DownloadSidecar.forget(id: sidecar.id)
            TorrentScheduleStore.shared.setSchedule(.init(), for: "direct:" + id)
            writeProbeLog("[booster] done id=\(id) bytes=\(totalBytes)")
        } else {
            errorMessage = errorMessage.isEmpty ? "chunk pool dropped out" : errorMessage
            status = .failed
        }
    }

    private func fail(_ error: Error) {
        if case DownloadError.diskFull = error, AppSettings.shared.completionNotifications {
            MacAlerts.post("Low disk space for download", category: "drift.directSpace", id: "direct:" + id)
        }
        errorMessage = error.localizedDescription
        phase = errorMessage
        status = error is DownloadError || error is TunnelProxy.RouteError ? .paused : .failed
        persist()
    }

    private func checkSpace() throws {
        let folder = URL(fileURLWithPath: destination, isDirectory: true)
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeIdentifierKey])
        guard let free = values.volumeAvailableCapacity else { return }
        let volume = values.volumeIdentifier as? NSObject
        var remaining = max(0, totalBytes - writtenBytes)
        for item in DownloadCenter.shared.downloads where item !== self && item.status == .running {
            let other = URL(fileURLWithPath: item.destination)
            if let volume, let id = try? other.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject,
               volume.isEqual(id) {
                remaining = remaining.addingReportingOverflow(max(0, item.totalBytes - item.writtenBytes)).overflow
                    ? .max : remaining + max(0, item.totalBytes - item.writtenBytes)
            }
        }
        guard DownloadCapacity.fits(free: Int64(free), requests: [remaining]) else { throw DownloadError.diskFull }
        lastSpaceCheck = .now
    }

    private struct Pull: Sendable {
        let index: Int
        let result: Result<Data, Error>
    }

    private func transfer(using session: URLSession) async throws {
        try await withThrowingTaskGroup(of: Pull.self) { group in
            var active = 0
            var retries: [Int:Int] = [:]
            while true {
                try Task.checkCancellation()
                phase = "Streams · \(budget.available)"
                while active < budget.available, let chunk = takeNext() {
                    active += 1
                    let index = chunk.index
                    group.addTask { [self] in
                        do { return Pull(index: index, result: .success(try await fetchRange(session: session, chunk: chunk))) }
                        catch { return Pull(index: index, result: .failure(error)) }
                    }
                }
                guard let pull = try await group.next() else { break }
                active -= 1
                try Task.checkCancellation()
                // Keep range metadata in the locked sidecar. Returning the
                // complete Chunk alongside Result through the task group lost
                // its length in the optimized executable on Swift 6.4.2.
                guard let chunk = state.withLock({ $0.sidecar.chunks.first { $0.index == pull.index } }),
                      chunk.length > 0 else { throw DownloadError.rangeRejected }
                switch pull.result {
                case .success(let data):
                    if Date().timeIntervalSince(lastSpaceCheck) >= 2 { try checkSpace() }
                    let before = ContinuousClock.now
                    try consumeWrite(chunk: chunk, data: data)
                    budget.update(backPressure: before.duration(to: .now) > .milliseconds(100))
                    retries[chunk.index] = nil
                case .failure(let error):
                    _ = state.withLock { $0.claimed.remove(chunk.index) }
                    budget.update(backPressure: true)
                    retries[chunk.index, default: 0] += 1
                    let attempt = retries[chunk.index, default: 1]
                    guard let delay = Self.retryDelay(error, attempt: attempt) else { throw error }
                    phase = "Retrying connection…"
                    try await Task.sleep(for: delay)
                }
            }
        }
    }

    nonisolated static func retryDelay(_ error: Error, attempt: Int) -> Duration? {
        guard attempt > 0, !(error is DownloadError), !(error is TunnelProxy.RouteError),
              !(error is CancellationError) else { return nil }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
                // Allow a route to settle. Keep retrying the same validated range.
                return attempt <= 5 ? .milliseconds(500 << (attempt - 1)) : nil
            case .cancelled, .serverCertificateUntrusted, .secureConnectionFailed: return nil
            default: break
            }
        }
        return attempt < 3 ? .milliseconds(500 * attempt) : nil
    }

    private func takeNext() -> DownloadSidecar.Chunk? {
        state.withLock { state -> DownloadSidecar.Chunk? in
            guard let chunk = state.sidecar.chunks.first(where: {
                $0.written < $0.length && !state.claimed.contains($0.index)
            })
            else { return nil }
            state.claimed.insert(chunk.index)
            return chunk
        }
    }

    private nonisolated static func agentSession(allowCellular: Bool) throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 86400
        configuration.allowsCellularAccess = allowCellular
        configuration.allowsExpensiveNetworkAccess = allowCellular || TunnelProxy.isRequired
        return try TunnelProxy.makeSession(configuration)
    }

    // URLSession.download(for:) can finish before its progress callbacks run.
    // Consume a bounded buffer at a time off the UI actor when pacing a stream.
    private nonisolated static func pacedStream(_ request: URLRequest, session: URLSession,
                                               length: Int64) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength == length else { throw DownloadError.rangeRejected }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var buffer = Data()
        buffer.reserveCapacity(65536)
        var received: Int64 = 0
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count == 65536 {
                received += Int64(buffer.count)
                guard received <= length else { throw DownloadError.rangeRejected }
                try await PowerManagementManager.shared.paceHTTP(bytes: Int64(buffer.count))
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        guard received + Int64(buffer.count) == length else { throw DownloadError.rangeRejected }
        if !buffer.isEmpty {
            try await PowerManagementManager.shared.paceHTTP(bytes: Int64(buffer.count))
            try handle.write(contentsOf: buffer)
        }
        return (try Data(contentsOf: file, options: .alwaysMapped), http)
    }

    private func fetchRange(
        session: URLSession, chunk: DownloadSidecar.Chunk
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let from = chunk.offset + chunk.written
        let power = PowerManagementManager.shared
        let block: Int64 = power.isPowerThrottled ? 128 * 1024 : 2 * 1024 * 1024
        let length = supportsRanges ? min(chunk.length - chunk.written, block) : totalBytes
        if supportsRanges { try await power.paceHTTP(bytes: length) }
        let end = from + length - 1
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let tag = state.withLock { $0.sidecar.etag }
        if supportsRanges {
            request.setValue("bytes=\(from)-\(end)", forHTTPHeaderField: "Range")
            if let tag, !tag.hasPrefix("W/") { request.setValue(tag, forHTTPHeaderField: "If-Range") }
        }
        let data: Data
        let http: HTTPURLResponse
        if let pinned = try await BoosterRoutes.shared.pinned(request, limit: Int(length), spool: !supportsRanges) {
            (data, http) = pinned
        } else if !supportsRanges && (power.isPowerThrottled || AppSettings.shared.batteryAction == .throttle
                    || AppSettings.shared.lowPowerAction == .throttle) {
            (data, http) = try await Self.pacedStream(request, session: session, length: length)
        } else if !supportsRanges {
            let (file, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: file) }
            guard let response = response as? HTTPURLResponse else { throw DownloadError.rangeRejected }
            http = response
            data = try Data(contentsOf: file, options: .alwaysMapped)
        } else {
            let result = try await session.data(for: request, delegate: RangeResponseGuard(limit: length))
            guard let response = result.1 as? HTTPURLResponse else { throw DownloadError.rangeRejected }
            http = response
            data = result.0
        }
        if [429, 503].contains(http.statusCode) { throw URLError(.resourceUnavailable) }
        if let tag, let received = http.value(forHTTPHeaderField: "ETag"), received != tag { throw DownloadError.sourceChanged }
        guard data.count == length else { throw DownloadError.rangeRejected }
        if supportsRanges {
            guard http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == "bytes \(from)-\(end)/\(totalBytes)" else {
                throw DownloadError.rangeRejected
            }
        } else if http.statusCode != 200 { throw DownloadError.rangeRejected }
        completedFetches += 1
        return data
    }

    private func consumeWrite(chunk: DownloadSidecar.Chunk, data: Data) throws {
        guard let handle = writeHandle else { throw CancellationError() }
        try handle.seek(toOffset: UInt64(chunk.offset + chunk.written))
        do { try handle.write(contentsOf: data) }
        catch {
            if (error as NSError).code == NSFileWriteOutOfSpaceError { throw DownloadError.diskFull }
            throw error
        }
        let landed = data.count
        let now = Date()
        let (total, speed) = state.withLock { state -> (Int64, Double) in
            guard let index = state.sidecar.chunks.firstIndex(where: { $0.index == chunk.index })
            else { return (state.sidecar.writtenTotal, 0) }
            state.sidecar.chunks[index].written = min(
                chunk.length,
                state.sidecar.chunks[index].written + Int64(landed)
            )
            state.claimed.remove(chunk.index)
            state.speedMarkBytes += Int64(landed)
            let interval = now.timeIntervalSince(state.speedMarkDate)
            let speed: Double
            if interval > 0.4 {
                speed = Double(state.speedMarkBytes) / interval
                state.speedMarkBytes = 0
                state.speedMarkDate = now
            } else {
                speed = 0
            }
            return (state.sidecar.writtenTotal, speed)
        }
        if ProcessInfo.processInfo.arguments.contains("--test-lid-download") {
            writeProbeLog("[lid-write] index=\(chunk.index) received=\(landed) retained=\(total)")
        }
        writtenBytes = total
        if speed > 0 {
            liveSpeedBps = speed
            estimatedSeconds = estimate.sample(rate: speed, remaining: totalBytes - total, size: totalBytes,
                                               now: ProcessInfo.processInfo.systemUptime)
        }
        if now.timeIntervalSince(lastCheckpoint) >= 1 {
            persist()
            lastCheckpoint = now
        }
    }

    // MARK: - Probe + plan

    private func probe(session: URLSession) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let head: HTTPURLResponse?
        if let pinned = try await BoosterRoutes.shared.pinned(request, limit: 0) {
            head = pinned.1
        } else {
            head = try await session.data(for: request).1 as? HTTPURLResponse
        }
        var size = head?.statusCode == 200 ? head?.expectedContentLength ?? -1 : -1
        var etag = head?.value(forHTTPHeaderField: "ETag")
        supportsRanges = head?.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
        if !supportsRanges || size <= 0 {
            request.httpMethod = "GET"
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let response: HTTPURLResponse?
            if let pinned = try await BoosterRoutes.shared.pinned(request, limit: 1, headersOnly: true) {
                response = pinned.1
            } else {
                let (bytes, reply) = try await session.bytes(for: request)
                bytes.task.cancel()
                response = reply as? HTTPURLResponse
            }
            supportsRanges = response?.statusCode == 206
            if supportsRanges, let field = response?.value(forHTTPHeaderField: "Content-Range"),
               let length = field.split(separator: "/").last { size = Int64(length) ?? -1 }
            else if response?.statusCode == 200 { size = response?.expectedContentLength ?? size }
            etag = response?.value(forHTTPHeaderField: "ETag") ?? etag
        }
        try Task.checkCancellation()
        guard size > 0 else { throw DownloadError.rangeRejected }
        let old = state.withLock { $0.sidecar }
        if old.writtenTotal > 0 && (old.total != size || old.etag != etag) { throw DownloadError.sourceChanged }
        let reuse = supportsRanges && old.total == size && etag != nil && etag?.hasPrefix("W/") == false
        let lanes = supportsRanges ? min(size, max(Int64(streams), min(256, size / 2097152))) : 1
        let chunks = reuse && !old.chunks.isEmpty ? old.chunks : Self.plan(total: size, streams: Int(lanes))
        let frozenTag = etag, frozenSize = size
        state.withLock {
            $0.sidecar.etag = frozenTag
            $0.sidecar.total = frozenSize
            $0.sidecar.chunks = chunks
        }
        writtenBytes = state.withLock { $0.sidecar.writtenTotal }
        persist()
        return size
    }

    /// Splits the file evenly across `streams` lanes.
    nonisolated static func plan(total: Int64, streams: Int) -> [DownloadSidecar.Chunk] {
        guard total > 0 else { return [] }
        let lanes = max(1, streams)
        let base = total / Int64(lanes)
        var chunks: [DownloadSidecar.Chunk] = []
        var offset: Int64 = 0
        for lane in 0..<lanes {
            let isLast = lane == lanes - 1
            let length = isLast ? total - offset : base
            chunks.append(
                .init(index: lane, offset: offset, length: length, written: 0)
            )
            offset += length
        }
        return chunks
    }

    // MARK: - Status helpers (UI)

    var speedLabel: String { DesignSystem.Format.speed(Int64(liveSpeedBps)) }
    var sizeLabel: String { DesignSystem.Format.size(totalBytes) }
}

extension DownloadCenter {
    func existing(url: URL, folder: String) -> DirectDownload? {
        let target = URL(fileURLWithPath: folder).standardizedFileURL.path
        return downloads.first {
            $0.url == url && URL(fileURLWithPath: $0.destination).standardizedFileURL.path == target
        }
    }

    func destinationExists(url: URL, folder: String) -> Bool {
        let name = url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: folder).appendingPathComponent(name).path)
    }

    static func remoteSize(_ url: URL) async throws -> Int64 {
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let session = try TunnelProxy.makeSession()
        defer { session.invalidateAndCancel() }
        let response: HTTPURLResponse?
        if let result = try await BoosterRoutes.shared.pinned(request, limit: 0) {
            response = result.1
        } else {
            response = try await session.data(for: request).1 as? HTTPURLResponse
        }
        guard let response, response.statusCode == 200, response.expectedContentLength > 0 else {
            throw DownloadError.rangeRejected
        }
        return response.expectedContentLength
    }

    @concurrent static func localMetadata(_ file: URL) async -> (hash: String?, name: String?, primary: String) {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024 * 1024,
              let data = try? Data(contentsOf: file) else { return (nil, nil, "") }
        let hash = try? Bencode.infoHash(data)
        guard let meta = try? TorrentMeta.decode(data) else { return (hash, nil, "") }
        let largest = meta.files.lazy.filter { !$0.isPadding }.max { $0.length < $1.length }
        let ext = largest.map { ($0.path as NSString).pathExtension.lowercased() } ?? ""
        return (hash, meta.name, ext)
    }
}
