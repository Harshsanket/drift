// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network
import os

/// Embedded engine integration (EMBEDDED-ENGINE.md §4, E2).
///
/// Owns the `drift-engine` child process, the Unix-domain-socket connection
/// (length-prefixed JSON-lines, protocol v1), and a lock-protected snapshot of
/// the engine state that the synchronous `TorrentEngine` API can read.

enum EmbeddedEngineError: LocalizedError {
    case binaryMissing
    case launchFailed(String)
    case notRunning
    case timeout
    case protocolError(String)
    case commandRejected(String)
    case metadataTooLarge
    case protocolVersion(Int)
    case shortRead
    case connectionClosed

    var errorDescription: String? {
        switch self {
        case .binaryMissing:
            "The embedded engine binary is missing from the app bundle."
        case .launchFailed(let message):
            "Could not start the embedded engine: \(message)"
        case .notRunning:
            "The embedded engine is not running."
        case .timeout:
            "Timed out connecting to the embedded engine."
        case .protocolError(let message):
            "Embedded engine protocol error: \(message)"
        case .commandRejected(let message):
            message
        case .metadataTooLarge:
            "The torrent metadata exceeds the 20 MiB limit."
        case .protocolVersion(let version):
            "Drift and drift-engine versions do not match (engine protocol \(version)). Update the app."
        case .shortRead:
            "The embedded engine sent a truncated response."
        case .connectionClosed:
            "The embedded engine connection closed."
        }
    }
}

/// JSON payload wrapper: `[String: Any]` is not Sendable, but protocol
/// messages are immutable after decode and cross one actor boundary.
struct EngineMessage: @unchecked Sendable {
    let raw: [String: Any]
}

// MARK: - Snapshot store

/// Synchronous read side of the engine state. The network side merges events
/// here; `TorrentEngine.loadTorrents()` is called on the main actor and must
/// not hop threads.
final class EmbeddedStore: @unchecked Sendable {
    private let lock = NSLock()
    private var torrentMap: [String: TorrentSummary] = [:]
    // Speed-only deltas preserve the localized sort order.
    private var orderedIDs: [String]?
    private var orderLocale = ""
    private var detailMap: [String: TorrentDetails] = [:]
    private var categoryMap: [String: TorrentCategory] = [:]
    private var tagList: [String] = []
    private var statsValue: EngineStatistics?

    func replaceAll(
        _ raw: [String: Any],
        categories: [[String: Any]]? = nil,
        tags: [String]? = nil,
        stats: [String: Any]? = nil
    ) {
        var next: [String: TorrentSummary] = [:]
        next.reserveCapacity(raw.count)
        for (id, value) in raw {
            guard let object = value as? [String: Any] else { continue }
            next[id] = Self.summary(id: id, object)
        }
        var nextCategories: [String: TorrentCategory] = [:]
        for row in categories ?? [] {
            guard let name = row["name"] as? String else { continue }
            nextCategories[name] = TorrentCategory(
                name: name,
                savePath: row["savePath"] as? String ?? ""
            )
        }
        lock.lock()
        orderedIDs = nil
        detailMap = detailMap.filter { next[$0.key] != nil }
        torrentMap = next
        if categories != nil { categoryMap = nextCategories }
        if let tags { tagList = tags }
        if let stats { statsValue = Self.statistics(stats) }
        lock.unlock()
    }

    func apply(torrents raw: [String: Any], removed: [String], stats: [String: Any]? = nil) {
        lock.lock()
        for (id, value) in raw {
            guard let object = value as? [String: Any] else { continue }
            let row = Self.summary(id: id, object)
            if torrentMap[id]?.name != row.name { orderedIDs = nil }
            torrentMap[id] = row
        }
        for id in removed {
            if torrentMap.removeValue(forKey: id) != nil { orderedIDs = nil }
            detailMap.removeValue(forKey: id)
        }
        if let stats { statsValue = Self.statistics(stats) }
        lock.unlock()
    }

    func categories() -> [TorrentCategory] {
        lock.lock()
        defer { lock.unlock() }
        return categoryMap.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func tags() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return tagList.sorted()
    }

    func statistics() -> EngineStatistics? {
        lock.lock()
        defer { lock.unlock() }
        return statsValue
    }

    func updateStatistics(_ raw: [String: Any]) {
        let next = Self.statistics(raw)
        lock.lock()
        statsValue = next
        lock.unlock()
    }

    func hasActiveTransfers() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return torrentMap.values.contains {
            $0.downloadSpeed > 0 || $0.uploadSpeed > 0 || $0.status == .downloading
        }
    }

    func summaries() -> [TorrentSummary] {
        lock.lock()
        defer { lock.unlock() }
        let locale = Locale.current.identifier
        if let orderedIDs, orderLocale == locale { return orderedIDs.compactMap { torrentMap[$0] } }
        let rows = torrentMap.values.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        orderedIDs = rows.map(\.id)
        orderLocale = locale
        return rows
    }

    func summary(_ id: String) -> TorrentSummary? {
        lock.lock()
        defer { lock.unlock() }
        return torrentMap[id]
    }

    func remove(_ ids: [String]) {
        lock.lock()
        for id in ids {
            if torrentMap.removeValue(forKey: id) != nil { orderedIDs = nil }
            detailMap.removeValue(forKey: id)
        }
        lock.unlock()
    }

    func setDetails(_ details: TorrentDetails, for id: String) {
        lock.lock()
        // A large files/peers table can occupy multiple megabytes.
        if detailMap.count >= 12, detailMap[id] == nil, let victim = detailMap.keys.first {
            detailMap.removeValue(forKey: victim)
        }
        detailMap[id] = details
        lock.unlock()
    }

    func details(for id: String) -> TorrentDetails? {
        lock.lock()
        defer { lock.unlock() }
        return detailMap[id]
    }

    // MARK: JSON mapping

    private static func string(_ value: Any?) -> String? { value as? String }
    private static func int(_ value: Any?) -> Int64 {
        if let number = value as? NSNumber { return number.int64Value }
        return 0
    }
    private static func double(_ value: Any?) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        return 0
    }
    private static func bool(_ value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        return (value as? Bool) ?? false
    }

    static func statistics(_ json: [String: Any]) -> EngineStatistics {
        EngineStatistics(
            received: int(json["received"]),
            sent: int(json["sent"]),
            wasted: int(json["wasted"]),
            globalRatio: double(json["globalRatio"]),
            freeSpaceOnDisk: int(json["freeSpaceOnDisk"]),
            downloadSpeed: int(json["downloadSpeed"]),
            uploadSpeed: int(json["uploadSpeed"]),
            allTimeDownload: int(json["allTimeDownload"]),
            allTimeUpload: int(json["allTimeUpload"]),
            totalFailedBytes: int(json["totalFailedBytes"]),
            totalRedundantBytes: int(json["totalRedundantBytes"]),
            totalSeeds: int(json["totalSeeds"]),
            totalLeeches: int(json["totalLeeches"]),
            totalSize: int(json["totalSize"]),
            totalRemaining: int(json["totalRemaining"]),
            uptimeSeconds: int(json["uptimeSeconds"]),
            listenPort: Int(int(json["listenPort"])),
            payloadDownload: int(json["payloadDownload"]),
            payloadUpload: int(json["payloadUpload"]),
            protocolOverheadDown: int(json["protocolOverheadDown"]),
            protocolOverheadUp: int(json["protocolOverheadUp"]),
            trackerDownload: int(json["trackerDownload"]),
            trackerUpload: int(json["trackerUpload"]),
            hasIncomingConnections: bool(json["hasIncomingConnections"]),
            peersConnected: int(json["peersConnected"]),
            peersHalfOpen: int(json["peersHalfOpen"]),
            peersTCP: int(json["peersTCP"]),
            peersUTP: int(json["peersUTP"]),
            peersBanned: int(json["peersBanned"]),
            peersBannedHash: int(json["peersBannedHash"]),
            unchokeSlots: int(json["unchokeSlots"]),
            dhtNodes: int(json["dhtNodes"]),
            dhtTorrents: int(json["dhtTorrents"]),
            dhtBytesIn: int(json["dhtBytesIn"]),
            dhtBytesOut: int(json["dhtBytesOut"]),
            diskQueuedBytes: int(json["diskQueuedBytes"]),
            diskQueuedJobs: int(json["diskQueuedJobs"]),
            diskReadOps: int(json["diskReadOps"]),
            diskWriteOps: int(json["diskWriteOps"]),
            diskBlocksRead: int(json["diskBlocksRead"]),
            diskBlocksWritten: int(json["diskBlocksWritten"]),
            diskFilePoolHits: int(json["diskFilePoolHits"]),
            diskFilePoolMisses: int(json["diskFilePoolMisses"]),
            bindingBlocked: bool(json["bindingBlocked"]),
            vpnInterface: string(json["vpnInterface"]),
            dhtEnabled: json["dhtEnabled"] != nil ? bool(json["dhtEnabled"]) : true,
            lsdEnabled: json["lsdEnabled"] != nil ? bool(json["lsdEnabled"]) : true,
            pexEnabled: json["pexEnabled"] != nil ? bool(json["pexEnabled"]) : true,
            upnpEnabled: bool(json["upnpEnabled"]),
            natpmpEnabled: bool(json["natpmpEnabled"]),
            anonymousMode: bool(json["anonymousMode"]),
            encryptionMode: string(json["encryptionMode"]) ?? "prefer",
            proxyType: string(json["proxyType"]) ?? "none"
        )
    }

    static func summary(id: String, _ json: [String: Any]) -> TorrentSummary {
        let status = TorrentStatus(rawValue: string(json["status"]) ?? "") ?? .downloading
        return TorrentSummary(
            id: id,
            name: string(json["name"]) ?? "Untitled",
            status: status,
            progress: double(json["progress"]),
            size: int(json["size"]),
            downloadSpeed: status == .stopped ? 0 : int(json["downloadSpeed"]),
            uploadSpeed: status == .stopped ? 0 : int(json["uploadSpeed"]),
            eta: status == .downloading ? (json["eta"] as? NSNumber)?.doubleValue : nil,
            timeActive: double(json["timeActive"]),
            category: string(json["category"]),
            tags: (json["tags"] as? [String]) ?? [],
            ratio: double(json["ratio"]),
            seeds: Int(int(json["seeds"])),
            peers: Int(int(json["peers"])),
            availability: (json["availability"] as? NSNumber)?.doubleValue ?? -1,
            downloaded: int(json["downloaded"]),
            completedBytes: int(json["completedBytes"] ?? json["downloaded"]),
            remainingBytes: int(json["remainingBytes"]),
            uploaded: int(json["uploaded"]),
            savePath: string(json["savePath"]) ?? "",
            addedOn: double(json["addedOn"]),
            sequential: bool(json["sequential"]),
            firstLastPiecePriority: bool(json["firstLastPiecePriority"]),
            superSeeding: bool(json["superSeeding"]),
            autoManaged: bool(json["autoManaged"]),
            downloadLimit: Int(int(json["downloadLimit"])),
            uploadLimit: Int(int(json["uploadLimit"])),
            primaryExtension: string(json["primaryExtension"]) ?? "",
            trackerHost: string(json["trackerHost"]) ?? "",
            driveMissing: bool(json["driveMissing"]),
            seedPolicy: Int(int(json["seedPolicy"])),
            completedOn: double(json["completedOn"])
        )
    }

    static func details(_ raw: [String: Any], fallback: TorrentSummary?) -> TorrentDetails {
        let generalJSON = raw["general"] as? [String: Any] ?? [:]
        let completed = double(generalJSON["completedOn"])
        let created = double(generalJSON["createdOn"])
        let lastSeen = double(generalJSON["lastSeenComplete"])
        let general = GeneralInfo(
            hash: string(generalJSON["hash"]) ?? fallback?.id ?? "",
            savePath: string(generalJSON["savePath"]) ?? fallback?.savePath ?? "",
            addedOn: Date(timeIntervalSince1970: double(generalJSON["addedOn"])),
            completedOn: completed > 0 ? Date(timeIntervalSince1970: completed) : nil,
            comment: string(generalJSON["comment"]) ?? "",
            downloaded: int(generalJSON["downloaded"]),
            uploaded: int(generalJSON["uploaded"]),
            piecesTotal: Int(int(generalJSON["piecesTotal"])),
            piecesHave: Int(int(generalJSON["piecesHave"])),
            wasted: int(generalJSON["wasted"]),
            connections: Int(int(generalJSON["connections"])),
            createdBy: string(generalJSON["createdBy"]) ?? "",
            createdOn: created > 0 ? Date(timeIntervalSince1970: created) : nil,
            pieceLength: int(generalJSON["pieceLength"]),
            seedingTime: double(generalJSON["seedingTime"]),
            lastSeenComplete: lastSeen > 0 ? Date(timeIntervalSince1970: lastSeen) : nil,
            reannounceIn: double(generalJSON["reannounceIn"]),
            totalWanted: int(generalJSON["totalWanted"]),
            totalWantedDone: int(generalJSON["totalWantedDone"]),
            isPrivate: generalJSON["isPrivate"] as? Bool,
            pieceAvailability: generalJSON["pieceAvailability"] as? [Int] ?? [],
            hashV2: string(generalJSON["hashV2"]) ?? "",
            seedsConnected: Int(int(generalJSON["seedsConnected"])),
            seedsTotal: Int(int(generalJSON["seedsTotal"])),
            peersConnected: Int(int(generalJSON["peersConnected"])),
            peersTotal: Int(int(generalJSON["peersTotal"]))
        )

        let trackers = (raw["trackers"] as? [[String: Any]] ?? []).map { row in
            TrackerRow(
                url: string(row["url"]) ?? "",
                status: string(row["status"]) ?? "Unknown",
                peers: Int(int(row["peers"])),
                seeds: Int(int(row["seeds"])),
                leeches: Int(int(row["leeches"])),
                downloaded: int(row["downloaded"]),
                error: string(row["error"])
            )
        }
        let webSeeds = (raw["webSeeds"] as? [[String: Any]] ?? []).compactMap { row -> WebSeedRow? in
            guard let url = string(row["url"]), !url.isEmpty else { return nil }
            return WebSeedRow(url: url)
        }
        let files = (raw["files"] as? [[String: Any]] ?? []).map { row in
            FileRow(
                name: string(row["name"]) ?? "",
                size: int(row["size"]),
                progress: double(row["progress"]),
                priority: FilePriority(apiValue: Int(int(row["priority"])))
            )
        }
        return TorrentDetails(
            general: general,
            trackers: trackers,
            peers: peers(raw["peers"]),
            webSeeds: webSeeds,
            files: files
        )
    }

    static func peers(_ raw: Any?) -> [PeerRow] {
        (raw as? [[String: Any]] ?? []).map { row in
            PeerRow(
                ip: string(row["ip"]) ?? "?",
                port: Int(int(row["port"])),
                client: string(row["client"]) ?? "",
                flags: string(row["flags"]) ?? "",
                connection: string(row["connection"]) ?? "",
                progress: double(row["progress"]),
                downSpeed: int(row["downSpeed"]),
                upSpeed: int(row["upSpeed"]),
                country: string(row["country"]) ?? "",
                countryCode: string(row["countryCode"]) ?? "",
                downloaded: int(row["downloaded"]),
                uploaded: int(row["uploaded"]),
                localAddress: string(row["localAddress"])
            )
        }
    }
}

// MARK: - UDS connection

private final class ReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func wait(timeout: TimeInterval) async throws {
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0.1) * 1_000_000_000))
            self?.resolve(.failure(EmbeddedEngineError.timeout))
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func resolve(_ value: Result<Void, Error>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: value)
    }
}

actor EmbeddedConnection {
    private let connection: NWConnection
    private var pending: CheckedContinuation<EngineMessage, Error>?
    private var pendingRequestID: Int64?
    private var nextRequestID: Int64 = 0
    private var requestTimeout: Task<Void, Never>?
    private var busy = false
    private var closed = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var eventHandler: (@Sendable (EngineMessage) -> Void)?
    private var receiveTask: Task<Void, Never>?
    private var lastInbound = SuspendingClock.now

    init(connection: NWConnection) {
        self.connection = connection
    }

    static func connect(path: String, timeout: TimeInterval = 10) async throws -> EmbeddedConnection {
        guard path.utf8.count < 100 else {
            throw EmbeddedEngineError.protocolError("socket path is too long")
        }
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
        let gate = ReadyGate()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                gate.resolve(.success(()))
            case .failed(let error):
                gate.resolve(.failure(error))
            case .cancelled:
                gate.resolve(.failure(EmbeddedEngineError.connectionClosed))
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "drift.embedded.socket"))
        do {
            try await gate.wait(timeout: timeout)
        } catch {
            connection.cancel()
            throw error
        }
        return EmbeddedConnection(connection: connection)
    }

    func start(eventHandler: @escaping @Sendable (EngineMessage) -> Void) {
        self.eventHandler = eventHandler
        receiveTask = Task { [weak self] in
            await self?.pump()
        }
    }

    func request(_ object: EngineMessage) async throws -> EngineMessage {
        while busy && !closed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard !closed else { throw EmbeddedEngineError.connectionClosed }
        busy = true
        defer { busy = false }
        nextRequestID += 1
        let requestID = nextRequestID
        var payload = object.raw
        payload["requestId"] = requestID
        let frame = try Self.makeFrame(payload)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EngineMessage, Error>) in
            pending = continuation
            pendingRequestID = requestID
            requestTimeout = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                } catch {
                    return // response arrived; do not fail the next request
                }
                await self?.failRequest(id: requestID, error: EmbeddedEngineError.timeout)
            }
            Task { [weak self] in
                do {
                    try await self?.sendFrame(frame)
                } catch {
                    await self?.failRequest(id: requestID, error: error)
                }
            }
        }
    }

    func heartbeat() async {
        guard !closed, !busy else { return }
        guard let frame = try? Self.makeFrame(["op": "ping"]) else { return }
        do {
            try await sendFrame(frame)
        } catch {
            close(error: error)
        }
    }

    func waitForClose() async {
        if closed { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            closeWaiters.append(continuation)
        }
    }

    func close() {
        close(error: nil)
    }

    func closeWithError(_ error: Error) {
        close(error: error)
    }

    func heartbeatExpired() -> Bool {
        // Sleep and wall-clock corrections must not expire a local socket.
        lastInbound.duration(to: .now) > .seconds(20)
    }

    private func close(error: Error?) {
        guard !closed else { return }
        closed = true
        requestTimeout?.cancel()
        requestTimeout = nil
        pendingRequestID = nil
        connection.cancel()
        if let pending {
            self.pending = nil
            pending.resume(throwing: error ?? EmbeddedEngineError.connectionClosed)
        }
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func failRequest(id: Int64, error: Error) {
        guard pendingRequestID == id else { return }
        close(error: error)
    }

    private func pump() async {
        do {
            while !closed {
                let header = try await receiveExactly(4)
                let bytes = [UInt8](header)
                let length = Int(bytes[0])
                    | (Int(bytes[1]) << 8)
                    | (Int(bytes[2]) << 16)
                    | (Int(bytes[3]) << 24)
                guard length > 0, length <= 32 * 1024 * 1024 else {
                    throw EmbeddedEngineError.protocolError("invalid frame length \(length)")
                }
                let payload = try await receiveExactly(length)
                lastInbound = SuspendingClock.now
                guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                    throw EmbeddedEngineError.protocolError("frame is not a JSON object")
                }
                handle(EngineMessage(raw: object))
            }
        } catch {
            close(error: error)
        }
    }

    private func handle(_ message: EngineMessage) {
        let op = message.raw["op"] as? String ?? ""
        if op == "state" || op == "diagnostic" || op == "alert" || op == "log" || op == "pong" {
            eventHandler?(message)
            return
        }
        guard let pending else { return }
        guard let requestID = message.raw["requestId"] as? Int64, requestID == pendingRequestID else {
            close(error: EmbeddedEngineError.protocolError("reply did not match the pending request"))
            return
        }
        requestTimeout?.cancel()
        requestTimeout = nil
        pendingRequestID = nil
        self.pending = nil
        if message.raw["ok"] as? Bool == false {
            let reason = message.raw["message"] as? String ?? "The embedded engine rejected the command."
            pending.resume(throwing: EmbeddedEngineError.commandRejected(reason))
        } else {
            pending.resume(returning: message)
        }
    }

    private func receiveExactly(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                if let data, data.count == count {
                    continuation.resume(returning: data)
                    return
                }
                if isComplete {
                    continuation.resume(throwing: EmbeddedEngineError.connectionClosed)
                    return
                }
                continuation.resume(throwing: EmbeddedEngineError.shortRead)
            }
        }
    }

    private func sendFrame(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func makeFrame(_ object: [String: Any]) throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: object)
        var frame = Data(capacity: payload.count + 4)
        var length = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }
}

// MARK: - Engine

final class EmbeddedEngine: TorrentEngine, @unchecked Sendable {
    static let shared = EmbeddedEngine()

    var onUpdate: (@MainActor @Sendable () -> Void)?
    var onCommandError: (@MainActor @Sendable (String) -> Void)?
    var onTorrentAdded: (@MainActor @Sendable (_ pendingID: String, _ id: String) -> Void)?
    var onConnectionLost: (@MainActor @Sendable (String) -> Void)?

    private let stateDir: URL
    private let socketPath: String
    private let binaryURL: URL?
    private let searchConfigurationOverride: ExternalSearchConfiguration?
    private let urlSessionOverride: URLSession?
    private let store = EmbeddedStore()
    private let stateLock = NSLock()
    private let searchLock = NSLock()
    private var searchStates: [Int64: SearchSnapshot] = [:]
    private var searchTasks: [Int64: Task<Void, Never>] = [:]
    private var nextSearchID: Int64 = 1
    private let refreshLock = NSLock()
    private var updateScheduled = false
    private var refreshRunning = false
    private var refreshPending = false
    private var pendingAdds: [(String, String)] = []
    private var supervisorTask: Task<Void, Never>?
    private var connection: EmbeddedConnection?
    private var process: Process?
    private var stopping = false
    private var disconnectedAt: ContinuousClock.Instant?
    private var connected = false
    private var version = "embedded"
    private var reportedEngineVersion = "0.2.0"
    private var reportedLibtorrentVersion = "unknown"
    private var reportedListenPort = 0
    private var readyWaiters: [CheckedContinuation<String, Error>] = []
    private var startError: Error?
    private static let maxTorrentMetadataBytes = 20 * 1024 * 1024

    init(
        stateDir: URL? = nil,
        socketPath: String? = nil,
        binaryURL: URL? = nil,
        searchConfiguration: ExternalSearchConfiguration? = nil,
        urlSession: URLSession? = nil
    ) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let defaultDir = support.appendingPathComponent("Drift/engine", isDirectory: true)
        self.stateDir = stateDir ?? defaultDir
        // The previous engine can still be tearing down after an app relaunch.
        // Give each app process its own socket so teardown cannot unlink the new listener.
        self.socketPath = socketPath ?? self.stateDir.appendingPathComponent("e-\(getpid()).sock").path
        self.binaryURL = binaryURL
        self.searchConfigurationOverride = searchConfiguration
        self.urlSessionOverride = urlSession
    }

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connected
    }

    func currentConnection() -> EmbeddedConnection? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connection
    }

    // MARK: Lifecycle

    func start() async throws -> String {
        let current: (connected: Bool, version: String) = stateLock.withLock {
            (connected, version)
        }
        if current.connected { return current.version }
        _ = ensureSupervisor()

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let outcome: (version: String?, error: Error?) = stateLock.withLock {
                if connected { return (version, nil) }
                if let startError { return (nil, startError) }
                readyWaiters.append(continuation)
                return (nil, nil)
            }
            if let version = outcome.version {
                continuation.resume(returning: version)
            } else if let error = outcome.error {
                continuation.resume(throwing: error)
            }
        }
    }

    func checkpointBeforeQuit() async throws {
        guard let connection = currentConnection() else { return }
        _ = try await connection.request(EngineMessage(raw: ["op": "checkpoint"]))
    }

    @discardableResult
    func stop() async -> Bool {
        let current = stateLock.withLock {
            stopping = true
            disconnectedAt = nil
            let snapshot = (task: supervisorTask, connection: self.connection, process: self.process)
            supervisorTask = nil
            self.connection = nil
            connected = false
            startError = nil
            self.process = nil
            return snapshot
        }

        current.task?.cancel()
        if let connection = current.connection { await connection.close() }
        if let process = current.process, process.isRunning {
            process.terminate()
            // Allow the 5 s checkpoint deadline, watchdog join and teardown.
            // Cancellation of the caller must not shorten the grace period.
            await Task.detached {
                let deadline = ContinuousClock.now + .seconds(10)
                while process.isRunning && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }.value
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                return false
            }
            return process.terminationReason == .exit && process.terminationStatus == 0
        }
        return true
    }

    /// Process-exit path: terminate without awaiting (the engine's own
    /// watchdog also reaps it if the app dies before this runs).
    func terminateNow() {
        stateLock.lock()
        stopping = true
        let task = supervisorTask
        let connection = connection
        let process = process
        supervisorTask = nil
        self.connection = nil
        connected = false
        self.process = nil
        stateLock.unlock()
        task?.cancel()
        if let connection { Task { await connection.close() } }
        process?.terminate()
    }

    private func ensureSupervisor() -> Task<Void, Never> {
        stateLock.lock()
        defer { stateLock.unlock() }
        // A fresh start attempt must not inherit the previous failure's error:
        // the supervisor may still be retrying in the background.
        startError = nil
        if let supervisorTask { return supervisorTask }
        stopping = false
        let task = Task { [weak self] in
            guard let self else { return }
            await self.supervise()
        }
        supervisorTask = task
        return task
    }

    private func isStopping() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopping
    }

    private func supervise() async {
        var backoff: UInt64 = 1
        while !isStopping() {
            do {
                try ensureProcess()
                let connection = try await connectWithRetry()
                await connection.start { [weak self] event in
                    self?.handle(event)
                }
                let hello = try await connection.request(EngineMessage(raw: ["op": "hello", "v": 1]))
                let protocolVersion = hello.raw["v"] as? Int ?? 0
                guard protocolVersion == 1 else {
                    throw EmbeddedEngineError.protocolVersion(protocolVersion)
                }
                let libtorrent = hello.raw["libtorrent"] as? String ?? "unknown"
                let engineVer = hello.raw["engineVersion"] as? String ?? "0.2.0"
                let listenPort = (hello.raw["listenPort"] as? NSNumber)?.intValue ?? 0
                // Publish readiness only once restored rows are available.
                do {
                    try await refresh(using: connection)
                    try Task.checkCancellation()
                } catch {
                    await connection.close()
                    throw error
                }
                backoff = 1
                markConnected(
                    connection,
                    engineVersion: engineVer,
                    libtorrent: libtorrent,
                    listenPort: listenPort
                )

                let heartbeat = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(5), clock: .suspending) } catch { return }
                        guard let self, self.currentConnection() === connection else { return }
                        await connection.heartbeat()
                        if await connection.heartbeatExpired() {
                            await connection.closeWithError(EmbeddedEngineError.timeout)
                            return
                        }
                    }
                }
                await connection.waitForClose()
                heartbeat.cancel()
                markDisconnected(nil)
            } catch {
                markDisconnected(error)
                if isStopping() { break }
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                backoff = min(backoff * 2, 30)
            }
        }
        stateLock.withLock {
            supervisorTask = nil
        }
    }

    private func markConnected(
        _ connection: EmbeddedConnection,
        engineVersion: String,
        libtorrent: String,
        listenPort: Int
    ) {
        stateLock.lock()
        self.connection = connection
        connected = true
        reportedEngineVersion = engineVersion
        reportedLibtorrentVersion = libtorrent
        reportedListenPort = listenPort
        startError = nil
        let recoveryStart = disconnectedAt
        disconnectedAt = nil
        let waiters = readyWaiters
        readyWaiters.removeAll()
        stateLock.unlock()
        writeProbeLog("[embedded] connected engine=\(engineVersion) libtorrent=\(libtorrent) port=\(listenPort)")
        Task { @MainActor in
            DriftTelemetry.shared.stage("engine_ready")
            if let recoveryStart {
                let duration = recoveryStart.duration(to: .now).components
                DriftTelemetry.shared.timing("engine_recovery_seconds",
                    seconds: Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
                DriftTelemetry.shared.diagnostic("engine_recovered", failure: false)
            }
        }
        for waiter in waiters { waiter.resume(returning: version) }
        notifyUpdate()
    }

    func engineVersionInfo() -> (engine: String, version: String, libtorrent: String, listenPort: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ("drift-engine", reportedEngineVersion, reportedLibtorrentVersion, reportedListenPort)
    }

    private func markDisconnected(_ error: Error?) {
        stateLock.lock()
        let wasConnected = connected
        connection = nil
        connected = false
        let waiters = readyWaiters
        readyWaiters.removeAll()
        if wasConnected && !stopping { disconnectedAt = .now }
        if !wasConnected, let error {
            startError = error
        }
        stateLock.unlock()
        if !wasConnected {
            if let error {
                for waiter in waiters { waiter.resume(throwing: error) }
            }
        } else if !isStopping() {
            let message = error?.localizedDescription ?? "The torrent service stopped responding."
            writeProbeLog("[embedded] disconnected: \(message)")
            notifyConnectionLost(message)
            Task { @MainActor in DriftTelemetry.shared.diagnostic("engine_ipc_disconnected") }
        }
    }

    private func notifyUpdate() {
        guard let onUpdate else { return }
        // Store every delta immediately but only redraw once per frame.
        let scheduled = refreshLock.withLock {
            if updateScheduled { return false }
            updateScheduled = true
            return true
        }
        guard scheduled else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard let self else { return }
            self.refreshLock.withLock { self.updateScheduled = false }
            onUpdate()
        }
    }

    private static let allowedEngineDiagnostics: Set<String> = [
        "config_write_failed",
        "resume_write_failed",
        "resume_save_failed",
        "torrent_error",
        "metadata_failed",
        "file_error",
        "file_rename_failed",
        "storage_move_failed",
        "listen_failed",
        "engine_ipc_exception",
        "engine_unknown_op",
    ]

    private func notifyCommandError(_ error: Error) {
        let message = error.localizedDescription
        writeProbeLog("[embedded] command failed: \(message)")
        let code: String = switch error as? EmbeddedEngineError {
        case .commandRejected: "engine_command_rejected"
        case .timeout: "engine_command_timeout"
        case .notRunning: "engine_not_running"
        case .protocolError: "engine_protocol_error"
        case .metadataTooLarge: "engine_metadata_too_large"
        case .shortRead: "engine_short_read"
        case .connectionClosed: "engine_connection_closed"
        case .binaryMissing, .launchFailed, .protocolVersion: "engine_protocol_error"
        case .none: "metadata_download_failed"
        }
        Task { @MainActor in DriftTelemetry.shared.diagnostic(code) }
        guard let onCommandError else { return }
        Task { @MainActor in onCommandError(message) }
    }

    private func notifyConnectionLost(_ message: String) {
        guard let onConnectionLost else { return }
        Task { @MainActor in onConnectionLost(message) }
    }

    private func handle(_ event: EngineMessage) {
        let event = event.raw
        guard let op = event["op"] as? String else { return }
        switch op {
        case "state":
            let torrents = event["torrents"] as? [String: Any] ?? [:]
            let removed = event["torrents_removed"] as? [String] ?? []
            store.apply(
                torrents: torrents,
                removed: removed,
                stats: event["stats"] as? [String: Any]
            )
            notifyUpdate()
        case "alert":
            if (event["level"] as? String) == "error", let message = event["message"] as? String {
                writeProbeLog("[embedded] alert \(message)")
            }
        case "diagnostic":
            if let code = event["code"] as? String, Self.allowedEngineDiagnostics.contains(code) {
                Task { @MainActor in DriftTelemetry.shared.diagnostic(code) }
                if code == "resume_write_failed" || code == "config_write_failed",
                   let onCommandError {
                    Task { @MainActor in
                        onCommandError("Drift couldn’t save changes. Check free space and folder permissions. Retry the operation after correcting the problem.")
                    }
                }
            }
        case "log":
            if let message = event["message"] as? String {
                writeProbeLog("[engine] \(message)")
            }
        default:
            break
        }
    }

    private func refresh(using connection: EmbeddedConnection) async throws {
        let response = try await connection.request(EngineMessage(raw: ["op": "list"]))
        guard let torrents = response.raw["torrents"] as? [String: Any] else { return }
        store.replaceAll(
            torrents,
            categories: response.raw["categories"] as? [[String: Any]],
            tags: response.raw["tags"] as? [String],
            stats: response.raw["stats"] as? [String: Any]
        )
        notifyUpdate()
    }

    /// Fire-and-forget list refresh after a mutation whose visible result is
    /// engine-owned (categories, tags, names, locations). Refreshes are
    /// serialized and coalesced so an older list response can never overwrite
    /// a newer organizer snapshot.
    private func refreshSoon(added: (String, String)? = nil) {
        refreshLock.lock()
        if let added { pendingAdds.append(added) }
        if refreshRunning {
            refreshPending = true
            refreshLock.unlock()
            return
        }
        refreshRunning = true
        refreshLock.unlock()
        Task { [weak self] in
            guard let self else { return }
            while true {
                // Collect a burst of adds, then select only after their list arrived.
                if self.refreshLock.withLock({ !self.pendingAdds.isEmpty }) {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                let adds = self.refreshLock.withLock {
                    self.refreshPending = false
                    let batch = self.pendingAdds
                    self.pendingAdds.removeAll()
                    return batch
                }
                if let connection = self.currentConnection() {
                    do {
                        try await self.refresh(using: connection)
                        if let callback = self.onTorrentAdded {
                            for (placeholder, id) in adds where self.store.summary(id) != nil {
                                await callback(placeholder, id)
                            }
                        }
                    } catch {
                        if !adds.isEmpty { self.notifyCommandError(error) }
                    }
                }
                let again: Bool = self.refreshLock.withLock {
                    let pending = self.refreshPending
                    if !pending { self.refreshRunning = false }
                    return pending
                }
                if !again { break }
            }
        }
    }

    private func request(_ message: EngineMessage) async throws -> [String: Any] {
        guard let connection = currentConnection() else {
            throw EmbeddedEngineError.notRunning
        }
        return try await connection.request(message).raw
    }

    private func request(_ object: [String: Any]) async throws -> [String: Any] {
        try await request(EngineMessage(raw: object))
    }

    // MARK: Process + socket

    private func connectWithRetry() async throws -> EmbeddedConnection {
        var lastError: Error = EmbeddedEngineError.timeout
        // Avoid starting a socket connection before the child has bound
        // its path. NWConnection may otherwise wait a full second.
        for _ in 0..<20 {
            if FileManager.default.fileExists(atPath: socketPath) { break }
            if isStopping() { throw EmbeddedEngineError.notRunning }
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<30 {
            if isStopping() { throw EmbeddedEngineError.notRunning }
            do {
                return try await EmbeddedConnection.connect(path: socketPath, timeout: 1)
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        throw lastError
    }

    private func ensureProcess() throws {
        stateLock.lock()
        let existing = process
        let isStopping = stopping
        stateLock.unlock()
        if let existing, existing.isRunning { return }
        if isStopping { throw EmbeddedEngineError.notRunning }

        guard let binary = binaryURL ?? Self.locateBinary() else {
            throw EmbeddedEngineError.binaryMissing
        }
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw EmbeddedEngineError.binaryMissing
        }
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let child = Process()
        child.executableURL = binary
        var env = ProcessInfo.processInfo.environment
        env["DRIFT_PROTECTION"] = VPNMode.saved.rawValue
        env["DRIFT_VPN_HOLD"] = UserDefaults.standard.bool(forKey: "vpn.hold") ? "1" : nil
        child.environment = env
        child.arguments = ["--state-dir", stateDir.path, "--socket", socketPath]
        child.currentDirectoryURL = stateDir
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] process in
            guard self?.isStopping() == false else { return }
            let code = process.terminationReason == .uncaughtSignal ? "engine_terminated_by_signal" : "engine_unexpected_exit"
            let status = process.terminationStatus
            Task { @MainActor in DriftTelemetry.shared.diagnostic(code, exitStatus: status) }
        }

        try stateLock.withLock {
            guard !stopping else { throw EmbeddedEngineError.notRunning }
            do {
                try child.run()
                process = child
            } catch {
                throw EmbeddedEngineError.launchFailed(error.localizedDescription)
            }
        }
        writeProbeLog("[embedded] engine pid=\(child.processIdentifier) path=\(binary.path)")
    }

    private static func locateBinary() -> URL? {
        let manager = FileManager.default
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["DRIFT_ENGINE_BINARY"] {
            candidates.append(URL(fileURLWithPath: override))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/drift-engine"))
        if let executable = Bundle.main.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("drift-engine"))
        }
        let cwd = URL(fileURLWithPath: manager.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("engine/build/drift-engine"))
        candidates.append(cwd.appendingPathComponent(".build/Drift.app/Contents/MacOS/drift-engine"))
        return candidates.first { manager.isExecutableFile(atPath: $0.path) }
    }

    // MARK: TorrentEngine — reads

    func loadTorrents() -> [TorrentSummary] {
        store.summaries()
    }

    func loadDetails(for id: String) -> TorrentDetails {
        store.details(for: id) ?? placeholderDetails(for: id)
    }

    func torrentExportData(id: String) async throws -> Data {
        let response = try await request(["op": "export_torrent", "id": id])
        if response["encoding"] as? String == "base64",
           let string = response["data"] as? String,
           let data = Data(base64Encoded: string) {
            return data
        }
        guard let hex = response["data"] as? String, hex.count % 2 == 0 else {
            throw EmbeddedEngineError.protocolError("engine did not return torrent metadata")
        }
        var data = Data()
        data.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else {
                throw EmbeddedEngineError.protocolError("invalid torrent metadata encoding")
            }
            data.append(byte)
            index = next
        }
        return data
    }

    func webSeedURLs(id: String) async -> [String] {
        guard let response = try? await request(["op": "details", "id": id]),
              let details = response["torrent"] as? [String: Any],
              let seeds = details["webSeeds"] as? [[String: Any]] else { return [] }
        return seeds.compactMap { seed in
            seed["seedType"] as? String == "url" ? seed["url"] as? String : nil
        }
    }

    func mediaRange(id: String, index: Int, token: String, offset: Int64, next: Int = -1) async throws -> MediaRange {
        let result = try await request(["op": "playback", "next": next, "id": id, "index": index, "token": token, "offset": offset])
        guard let root = result["root"] as? String, let path = result["path"] as? String,
              let count = result["bytes"] as? Int, let size = result["size"] as? Int64 else {
            throw EmbeddedEngineError.protocolError("Media unavailable")
        }
        return MediaRange(root: root, path: path, available: count, size: size, wait: result["wait"] as? Int ?? 0)
    }

    func endPlayback(_ token: String) async {
        _ = try? await request(["op": "playback", "token": token, "stop": true])
    }

    func pieceStates(id: String) async throws -> [Int] {
        let response = try await request(["op": "piece_states", "id": id])
        guard let states = response["states"] as? [Int] else {
            throw EmbeddedEngineError.protocolError("engine did not return piece states")
        }
        return states
    }

    func submitBoostPiece(id: String, piece: Int, data: Data) async throws -> Bool {
        let response = try await request([
            "op": "boost_piece", "id": id, "piece": piece, "data": data.base64EncodedString(),
        ])
        guard let accepted = response["accepted"] as? Bool else {
            throw BoostError.torrentState(response["message"] as? String ?? "The engine did not accept the piece")
        }
        return accepted
    }

    func hasBoostPiece(id: String, piece: Int) async throws -> Bool {
        let response = try await request(["op": "boost_piece_status", "id": id, "piece": piece])
        guard let havePiece = response["havePiece"] as? Bool else {
            throw BoostError.torrentState(response["message"] as? String ?? "The engine did not report the piece status")
        }
        return havePiece
    }

    func fetchDetails(for id: String) async -> TorrentDetails {
        guard let connection = currentConnection() else { return loadDetails(for: id) }
        do {
            let response = try await connection.request(EngineMessage(raw: ["op": "details", "id": id]))
            guard let raw = response.raw["torrent"] as? [String: Any] else {
                return loadDetails(for: id)
            }
            let details = EmbeddedStore.details(raw, fallback: store.summary(id))
            store.setDetails(details, for: id)
            return details
        } catch {
            writeProbeLog("[embedded] details failed: \(error.localizedDescription)")
            return loadDetails(for: id)
        }
    }

    func fetchPeers(for id: String) async throws -> [PeerRow] {
        let response = try await request(["op": "peers", "id": id])
        return EmbeddedStore.peers(response["peers"])
    }

    func transferActivity() -> Bool {
        store.hasActiveTransfers()
    }

    func engineStatistics() -> EngineStatistics? {
        store.statistics()
    }

    func categories() -> [TorrentCategory] {
        store.categories()
    }

    func tags() -> [String] {
        store.tags()
    }

    private func placeholderDetails(for id: String) -> TorrentDetails {
        let summary = store.summary(id)
        let general = GeneralInfo(
            hash: id,
            savePath: summary?.savePath ?? "",
            addedOn: Date(timeIntervalSince1970: summary?.addedOn ?? 0),
            completedOn: nil,
            comment: "",
            downloaded: summary?.downloaded ?? 0,
            uploaded: summary?.uploaded ?? 0,
            piecesTotal: 0,
            piecesHave: 0
        )
        let files = summary.map {
            [FileRow(name: $0.name, size: $0.size, progress: $0.progress, priority: .normal)]
        } ?? []
        return TorrentDetails(
            general: general,
            trackers: [],
            peers: [],
            webSeeds: [],
            files: files
        )
    }

    // MARK: TorrentEngine — mutations

    func addTorrent(source: AddSource, options: AddOptions) -> TorrentSummary {
        let placeholder = Self.placeholder(for: source)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.addConfirmed(source: source, options: options, pendingID: placeholder.id)
            } catch {
                self.notifyCommandError(error)
            }
        }
        return placeholder
    }

    /// Automated imports must keep their source until the engine accepts the request.
    func addConfirmed(source: AddSource, options: AddOptions, pendingID: String = UUID().uuidString) async throws {
        var message: [String: Any] = ["op": "add", "options": Self.optionsDictionary(options)]
        switch source {
        case .magnetOrURL(let text):
            let lower = text.lowercased()
            if lower.hasPrefix("magnet:") || lower.contains("xt=urn:btih") {
                message["magnet"] = text
            } else if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" {
                message["torrent"] = try await downloadTorrentMetadata(from: url).base64EncodedString()
            } else {
                throw EmbeddedEngineError.commandRejected("Enter a magnet link or an HTTP(S) torrent URL.")
            }
        case .torrentFile(let url):
            message["torrent"] = try Self.readTorrentMetadata(from: url).base64EncodedString()
        }
        let response = try await request(EngineMessage(raw: message))
        guard response["ok"] as? Bool == true, let id = response["id"] as? String, !id.isEmpty else {
            throw EmbeddedEngineError.commandRejected("The engine did not confirm the torrent import.")
        }
        refreshSoon(added: (pendingID, id))
    }

    private static func readTorrentMetadata(from url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw EmbeddedEngineError.commandRejected("Choose a regular .torrent file.")
        }
        if let fileSize = values.fileSize, fileSize > maxTorrentMetadataBytes {
            throw EmbeddedEngineError.metadataTooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxTorrentMetadataBytes + 1) ?? Data()
        guard data.count <= maxTorrentMetadataBytes else {
            throw EmbeddedEngineError.metadataTooLarge
        }
        return data
    }

    private func downloadTorrentMetadata(from url: URL) async throws -> Data {
        let session = try urlSessionOverride ?? TunnelProxy.makeSession()
        defer { if urlSessionOverride == nil { session.finishTasksAndInvalidate() } }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            bytes.task.cancel()
            throw EmbeddedEngineError.commandRejected("The torrent URL did not return a torrent file.")
        }
        let limit = Self.maxTorrentMetadataBytes
        guard response.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            throw EmbeddedEngineError.metadataTooLarge
        }
        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(Int(response.expectedContentLength))
        }
        for try await byte in bytes {
            guard data.count < limit else {
                bytes.task.cancel()
                throw EmbeddedEngineError.metadataTooLarge
            }
            data.append(byte)
        }
        return data
    }

    func start(ids: [String]) {
        guard !ids.isEmpty else { return }
        mutate(["op": "start", "ids": ids])
    }

    func stop(ids: [String]) {
        guard !ids.isEmpty else { return }
        mutate(["op": "stop", "ids": ids])
    }

    func undoRemoval(token: String) {
        mutate(["op": "undo_remove", "undoToken": token], refresh: true)
    }

    func remove(ids: [String], deleteFiles: Bool, onUndo: @escaping @MainActor @Sendable (String) -> Void = { _ in }) {
        guard !ids.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                var command: [String: Any] = ["op": "remove", "ids": ids, "deleteFiles": deleteFiles]
                if !deleteFiles {
                    let wanted = Set(ids)
                    let rows = self.store.summaries().filter { wanted.contains($0.id) }
                    if !rows.isEmpty {
                        let schedules = await MainActor.run {
                            TorrentScheduleStore.shared.allSchedules.filter { wanted.contains($0.key) }
                        }
                        let items = try await self.snapshot(rows)
                        try await self.vault.save(LibraryArchive(items: items, schedules: schedules), kind: "Removed")
                    }
                    command["undoToken"] = UUID().uuidString
                }
                let response = try await self.request(command)
                let removed = response["removed"] as? [String] ?? []
                self.store.remove(removed)
                if self === Self.shared {
                    await MainActor.run {
                        for id in removed { TorrentScheduleStore.shared.setSchedule(.init(), for: id) }
                    }
                }
                if let token = response["undoToken"] as? String { await onUndo(token) }
                self.notifyUpdate()
            } catch {
                // A batch may have succeeded for only a subset of the IDs.
                self.refreshSoon()
                self.notifyCommandError(error)
            }
        }
    }

    private func mutate(_ request: [String: Any], refresh: Bool = false) {
        let message = EngineMessage(raw: request)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.request(message)
                if refresh { self.refreshSoon() }
            } catch {
                self.notifyCommandError(error)
            }
        }
    }

    // MARK: E3 parity wave

    func forceStart(ids: [String]) {
        guard !ids.isEmpty else { return }
        mutate(["op": "force_start", "ids": ids])
    }

    func recheck(ids: [String]) {
        guard !ids.isEmpty else { return }
        mutate(["op": "recheck", "ids": ids])
    }

    func queue(ids: [String], move: QueueMove) {
        guard !ids.isEmpty else { return }
        mutate(["op": "queue", "ids": ids, "move": move.rawValue])
    }

    func relink(id: String, location: String) {
        mutate(["op": "relink", "ids": [id], "location": location], refresh: true)
    }

    func setLocation(ids: [String], location: String) {
        guard !ids.isEmpty else { return }
        mutate(["op": "set_location", "ids": ids, "location": location])
    }

    func rename(id: String, name: String) {
        mutate(["op": "rename", "id": id, "name": name], refresh: true)
    }

    func toggleSequentialDownload(ids: [String]) {
        guard let first = ids.first, let summary = store.summary(first) else { return }
        mutate(["op": "set_flags", "ids": ids, "sequential": !summary.sequential])
    }

    func toggleFirstLastPiecePriority(ids: [String]) {
        guard let first = ids.first, let summary = store.summary(first) else { return }
        mutate([
            "op": "set_flags",
            "ids": ids,
            "firstLastPiecePriority": !summary.firstLastPiecePriority,
        ])
    }

    func customSeedPolicy(_ policy:Int, ids:[String]) {
        guard !ids.isEmpty, (-525600 ... -2).contains(policy) || (1...100000).contains(policy) else { return }
        mutate(["op":"set_flags","ids":ids,"seedPolicy":policy],refresh:true)
    }

    func setSeedPolicy(_ policy: SeedPolicy, ids: [String]) {
        guard !ids.isEmpty else { return }
        mutate(["op": "set_flags", "ids": ids, "seedPolicy": policy.rawValue])
    }

    func moveOnFinish(id: String, destination: String) {
        mutate(["op": "set_flags", "ids": [id], "folderOnFinish": destination])
    }

    func setSuperSeeding(ids: [String], enabled: Bool) {
        guard !ids.isEmpty else { return }
        mutate(["op": "set_flags", "ids": ids, "superSeeding": enabled])
    }

    func setTorrentLimits(ids: [String], downloadBytesPerSec: Int, uploadBytesPerSec: Int) {
        guard !ids.isEmpty else { return }
        mutate([
            "op": "set_torrent_limits",
            "ids": ids,
            "downloadLimit": downloadBytesPerSec,
            "uploadLimit": uploadBytesPerSec,
        ], refresh: true)
    }

    func setAutoManagement(ids: [String], enabled: Bool) {
        guard !ids.isEmpty else { return }
        mutate(["op": "set_flags", "ids": ids, "autoManaged": enabled])
    }

    func setFilePriority(id: String, fileIndex: Int, priority: FilePriority) {
        mutate([
            "op": "file_priority",
            "id": id,
            "fileIndex": fileIndex,
            "priority": priority.apiValue,
        ])
    }

    func createCategory(name: String, savePath: String?) {
        mutate([
            "op": "create_category",
            "name": name,
            "savePath": savePath ?? "",
        ], refresh: true)
    }

    func editCategory(name: String, savePath: String?) {
        mutate([
            "op": "edit_category",
            "name": name,
            "savePath": savePath ?? "",
        ], refresh: true)
    }

    func removeCategories(names: [String]) {
        guard !names.isEmpty else { return }
        mutate(["op": "remove_categories", "names": names], refresh: true)
    }

    func setCategory(ids: [String], category: String?) {
        guard !ids.isEmpty else { return }
        mutate([
            "op": "set_category",
            "ids": ids,
            "category": category ?? "",
        ], refresh: true)
    }

    func createTags(_ names: [String]) {
        guard !names.isEmpty else { return }
        mutate(["op": "create_tags", "names": names], refresh: true)
    }

    func deleteTags(_ names: [String]) {
        guard !names.isEmpty else { return }
        mutate(["op": "delete_tags", "names": names], refresh: true)
    }

    func addTags(ids: [String], tags: [String]) {
        guard !ids.isEmpty, !tags.isEmpty else { return }
        mutate(["op": "add_tags", "ids": ids, "tags": tags], refresh: true)
    }

    func removeTags(ids: [String], tags: [String]) {
        guard !ids.isEmpty, !tags.isEmpty else { return }
        mutate(["op": "remove_tags", "ids": ids, "tags": tags], refresh: true)
    }

    func addTrackers(id: String, urls: [String]) {
        guard !urls.isEmpty else { return }
        mutate(["op": "add_trackers", "id": id, "urls": urls])
    }

    func editTracker(id: String, oldURL: String, newURL: String) {
        mutate(["op": "edit_tracker", "id": id, "oldURL": oldURL, "newURL": newURL])
    }

    func removeTrackers(id: String, urls: [String]) {
        guard !urls.isEmpty else { return }
        mutate(["op": "remove_trackers", "id": id, "urls": urls])
    }

    func setProtection(_ policy: VPNProtection.Policy) async -> Bool {
        let message: [String:Any] = ["op": "protection", "mode": policy.mode.rawValue,
            "device": policy.name, "index": Int(policy.index), "dns": policy.dns, "hold": policy.hold]
        let response = try? await request(message)
        return response?["blocked"] as? Bool ?? true
    }

    func checkProtection(_ name: String) async -> Bool {
        let message: [String:Any] = ["op": "stats"]
        guard let stats = try? await request(message) else { return false }
        return stats["bindingBlocked"] as? Bool == false && stats["vpnInterface"] as? String == name
    }

    func networkChanged() async {
        guard isConnected else { return }
        // A reconnecting supervisor already starts fresh discovery.
        _ = try? await request(["op": "network_changed"])
    }

    func reannounceTrackers(id: String) {
        mutate(["op": "reannounce", "id": id])
    }

    func addWebSeeds(id: String, urls: [String]) {
        guard !urls.isEmpty else { return }
        mutate(["op": "add_web_seeds", "id": id, "urls": urls])
    }

    func editWebSeed(id: String, oldURL: String, newURL: String) {
        mutate(["op": "edit_web_seed", "id": id, "oldURL": oldURL, "newURL": newURL])
    }

    func removeWebSeeds(id: String, urls: [String]) {
        guard !urls.isEmpty else { return }
        mutate(["op": "remove_web_seeds", "id": id, "urls": urls])
    }

    func bannedIPs() async -> [String] {
        guard let response = try? await request(["op": "banned_ips"]) else { return [] }
        return (response["ips"] as? [String]) ?? []
    }

    func banIPs(_ ips: [String]) async {
        guard !ips.isEmpty else { return }
        _ = try? await request(["op": "ban_ips", "ips": ips])
    }

    func unbanIPs(_ ips: [String]) async {
        guard !ips.isEmpty else { return }
        _ = try? await request(["op": "unban_ips", "ips": ips])
    }

    func globalLimits() async throws -> SpeedSettings.Limits {
        let response = try await request(["op": "limits"])
        guard let download = (response["download"] as? NSNumber)?.int64Value,
              let upload = (response["upload"] as? NSNumber)?.int64Value else {
            throw EmbeddedEngineError.protocolError("Invalid transfer limits")
        }
        return SpeedSettings.Limits(download: download, upload: upload)
    }

    func reserveQueue(limit: Int, files: Int) async throws -> Int {
        let reply = try await request(["op": "shared_queue", "limit": limit, "files": files])
        guard reply["ok"] as? Bool == true, let count = reply["running"] as? Int, count >= 0 else {
            throw EmbeddedEngineError.protocolError("Could not coordinate download queue")
        }
        return count
    }

    func setGlobalLimits(_ limits: SpeedSettings.Limits) async throws {
        let response = try await request([
            "op": "set_limits",
            "download": limits.download,
            "upload": limits.upload,
        ])
        guard response["ok"] as? Bool == true else {
            throw EmbeddedEngineError.protocolError("Could not apply transfer limits")
        }
    }

    func sessionSettings() async throws -> SessionSettingsPayload {
        let response = try await request(["op": "get_session_settings"])
        guard let rawSettings = response["settings"] as? [String: Any] else {
            throw EmbeddedEngineError.protocolError("Invalid session settings payload")
        }
        let data = try JSONSerialization.data(withJSONObject: rawSettings)
        return try JSONDecoder().decode(SessionSettingsPayload.self, from: data)
    }

    func updateSessionSettings(_ settings: SessionSettingsPayload) async throws -> SessionSettingsPayload {
        let data = try JSONEncoder().encode(settings)
        let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let response = try await request([
            "op": "set_session_settings",
            "settings": dict,
        ])
        guard let rawSettings = response["settings"] as? [String: Any] else {
            throw EmbeddedEngineError.protocolError("Invalid session settings response")
        }
        let responseData = try JSONSerialization.data(withJSONObject: rawSettings)
        let updated = try JSONDecoder().decode(SessionSettingsPayload.self, from: responseData)
        if let statsRaw = response["stats"] as? [String: Any] {
            store.updateStatistics(statsRaw)
        }
        stateLock.withLock {
            reportedListenPort = updated.listenPort
        }
        notifyUpdate()
        return updated
    }

    func createTorrent(_ req: CreateTorrentRequest) async throws -> CreateTorrentResult {
        let response = try await request([
            "op": "create_torrent",
            "sourcePath": req.sourcePath,
            "outputPath": req.outputPath,
            "pieceSize": req.pieceSize,
            "isPrivate": req.isPrivate,
            "startSeeding": req.startSeeding,
            "comment": req.comment,
            "trackers": req.trackers,
            "webSeeds": req.webSeeds,
        ])
        guard response["ok"] as? Bool == true else {
            throw EmbeddedEngineError.commandRejected(response["message"] as? String ?? "Could not create torrent")
        }
        refreshSoon()
        return CreateTorrentResult(
            outputPath: response["outputPath"] as? String ?? req.outputPath,
            torrentID: response["id"] as? String
        )
    }

    struct ImportResult: Sendable {
        var imported: Int
        var skipped: Int
        var errors: [String]
    }

    func importQbittorrent(
        backupPath: String,
        savePath: String?,
        start: Bool = true
    ) async -> ImportResult {
        do {
            let response = try await request([
                "op": "import_qb",
                "path": backupPath,
                "savePath": savePath ?? "",
                "start": start,
            ])
            refreshSoon()
            return ImportResult(
                imported: (response["imported"] as? NSNumber)?.intValue ?? 0,
                skipped: (response["skipped"] as? NSNumber)?.intValue ?? 0,
                errors: (response["errors"] as? [String]) ?? []
            )
        } catch {
            return ImportResult(imported: 0, skipped: 0, errors: [error.localizedDescription])
        }
    }

    // MARK: Unified search (Built-in + Python plugins + Jackett/Prowlarr)

    private struct ActiveSearchSources: Sendable {
        var useBuiltIn: Bool
        var pythonPlugins: [(id: String, name: String, scriptURL: URL)]
        var externalConfig: ExternalSearchConfiguration?

        var isEmpty: Bool {
            !useBuiltIn && pythonPlugins.isEmpty && externalConfig == nil
        }
    }

    func startSearch(pattern: String, category: String) async -> Int64? {
        let sources: ActiveSearchSources
        if let override = searchConfigurationOverride {
            guard override.isConfigured else { return nil }
            sources = ActiveSearchSources(useBuiltIn: false, pythonPlugins: [], externalConfig: override)
        } else {
            sources = await MainActor.run {
                let manager = PluginsManager.shared
                let external = (manager.isExternalSearchEnabled && ExternalSearchSettings.shared.isConfigured)
                    ? ExternalSearchSettings.shared.configuration
                    : nil
                return ActiveSearchSources(
                    useBuiltIn: manager.isBuiltInSearchEnabled,
                    pythonPlugins: manager.enabledPythonPlugins,
                    externalConfig: external
                )
            }
        }
        guard !sources.isEmpty else { return nil }

        return searchLock.withLock {
            let value = nextSearchID
            nextSearchID += 1
            searchStates[value] = SearchSnapshot()
            searchTasks[value] = Task { [weak self] in
                await self?.runSearch(id: value, sources: sources, pattern: pattern, category: category)
            }
            return value
        }
    }

    private func runSearch(
        id: Int64, sources: ActiveSearchSources, pattern: String, category: String
    ) async {
        enum SourceResult: Sendable {
            case rows([SearchResult])
            case failed(Error)
        }

        let sessionOverride = self.urlSessionOverride
        var tasks: [@Sendable () async -> SourceResult] = []

        if sources.useBuiltIn {
            tasks.append {
                do {
                    if let sessionOverride {
                        return .rows(try await BuiltInSearchClient(session: sessionOverride).search(query: pattern, category: category))
                    }
                    return .rows(try await BuiltInSearchClient.search(query: pattern, category: category))
                } catch {
                    return .failed(error)
                }
            }
        }

        for plugin in sources.pythonPlugins {
            tasks.append {
                do {
                    return .rows(try await PythonSearchRunner.run(
                        scriptURL: plugin.scriptURL,
                        pluginName: plugin.name,
                        query: pattern,
                        category: category
                    ))
                } catch {
                    return .failed(error)
                }
            }
        }

        if let externalConfig = sources.externalConfig {
            tasks.append {
                do {
                    let session = try sessionOverride ?? TunnelProxy.makeSession()
                    defer { if sessionOverride == nil { session.finishTasksAndInvalidate() } }
                    return .rows(try await ExternalSearchClient(session: session).search(
                        configuration: externalConfig, query: pattern, category: category
                    ))
                } catch {
                    return .failed(error)
                }
            }
        }

        var merged: [SearchResult] = []
        var errors: [Error] = []

        await withTaskGroup(of: SourceResult.self) { group in
            for task in tasks {
                group.addTask { await task() }
            }
            for await item in group {
                switch item {
                case .rows(let rows):
                    merged.append(contentsOf: rows)
                case .failed(let error):
                    errors.append(error)
                }
            }
        }

        if Task.isCancelled { return }

        if merged.isEmpty, let firstError = errors.first {
            var metrics: [String: Double] = [:]
            if case ExternalSearchError.badStatus(let status) = firstError {
                metrics["http_status"] = Double(status)
            } else {
                metrics["error_code"] = Double((firstError as NSError).code)
            }
            Task { @MainActor in
                DriftTelemetry.shared.diagnostic("search_failed", metrics: metrics)
            }
            finishSearch(id, with: SearchSnapshot(status: "Stopped", errorMessage: firstError.localizedDescription))
            return
        }

        let sorted = merged.sorted { lhs, rhs in
            lhs.seeders == rhs.seeders
                ? lhs.fileName.localizedCaseInsensitiveCompare(rhs.fileName) == .orderedAscending
                : lhs.seeders > rhs.seeders
        }
        finishSearch(id, with: SearchSnapshot(status: "Stopped", results: sorted))
    }

    func searchResults(id: Int64) async -> SearchSnapshot? {
        searchLock.withLock {
            searchStates[id]
        }
    }

    func stopSearch(id: Int64) {
        searchLock.lock()
        let task = searchTasks[id]
        if var state = searchStates[id] {
            state.status = "Stopped"
            searchStates[id] = state
        }
        searchLock.unlock()
        task?.cancel()
        writeProbeLog("[search] external stopped id=\(id)")
    }

    func deleteSearch(id: Int64) {
        searchLock.lock()
        let task = searchTasks.removeValue(forKey: id)
        searchStates.removeValue(forKey: id)
        searchLock.unlock()
        task?.cancel()
    }

    private func finishSearch(_ id: Int64, with snapshot: SearchSnapshot) {
        searchLock.withLock {
            searchTasks[id] = nil
            guard searchStates[id]?.status == "Running" else { return }
            searchStates[id] = snapshot
        }
    }

    // MARK: Placeholders

    private static func optionsDictionary(_ options: AddOptions) -> [String: Any] {
        var values: [String: Any] = [
            "savePath": options.savePath,
            "stopped": !options.startAutomatically,
            "sequential": options.sequentialDownload,
            "firstLastPiecePriority": options.firstLastPiecePriority,
            "autoManaged": options.autoManaged,
            "contentLayout": options.contentLayout.rawValue,
        ]
        if let category = options.category, !category.isEmpty {
            values["category"] = category
        }
        if !options.tags.isEmpty {
            values["tags"] = options.tags
        }
        return values
    }

    private static func placeholder(for source: AddSource) -> TorrentSummary {
        switch source {
        case .magnetOrURL(let text):
            let httpName = URL(string: text).flatMap { url -> String? in
                let scheme = url.scheme?.lowercased() ?? ""
                guard scheme == "http" || scheme == "https" else { return nil }
                let name = url.deletingPathExtension().lastPathComponent
                return name.isEmpty ? url.host : name
            }
            let hash = magnetHash(in: text) ?? "adding-" + String(UUID().uuidString.prefix(8))
            return TorrentSummary(
                id: hash,
                name: magnetName(in: text) ?? httpName ?? "Torrent link",
                status: .downloading,
                progress: 0,
                size: 0,
                downloadSpeed: 0,
                uploadSpeed: 0,
                eta: nil,
                tags: []
            )
        case .torrentFile(let url):
            return TorrentSummary(
                id: "adding-" + String(UUID().uuidString.prefix(8)),
                name: url.deletingPathExtension().lastPathComponent,
                status: .downloading,
                progress: 0,
                size: 0,
                downloadSpeed: 0,
                uploadSpeed: 0,
                eta: nil,
                tags: []
            )
        }
    }

    private static func magnetHash(in text: String) -> String? {
        guard let range = text.range(of: "urn:btih:") else { return nil }
        let tail = text[range.upperBound...]
        let hash = tail.prefix { $0 != "&" && $0 != "?" }
        let value = String(hash)
        return value.count == 40 ? value.lowercased() : nil
    }

    private static func magnetName(in text: String) -> String? {
        guard let range = text.range(of: "dn=") else { return nil }
        let tail = text[range.upperBound...]
        let value = String(tail.prefix { $0 != "&" })
        return value.removingPercentEncoding?.replacingOccurrences(of: "+", with: " ")
    }
}

extension EmbeddedEngine {
    var vault: RecoveryVault {
        self === Self.shared ? .shared : RecoveryVault(root: stateDir.appending(path: "Recovery"))
    }

    func failedResumes() async throws -> Int {
        try await request(["op":"recovery_report"])["failed"] as? Int ?? 0
    }

    func snapshot(_ rows: [TorrentSummary]) async throws -> [SavedTorrent] {
        var items = [SavedTorrent]()
        var bytes = 0
        for row in rows {
            try Task.checkCancellation()
            let raw = try await request(["op":"backup_item", "id":row.id])
            let data = (raw["torrent"] as? String).flatMap { Data(base64Encoded: $0) }
            let magnet = raw["magnet"] as? String
            bytes += (data?.count ?? 0) + (magnet?.utf8.count ?? 0)
            guard bytes < ArchiveCipher.cap else { throw VaultError.large }
            items.append(SavedTorrent(id: row.id, name: row.name, path: row.savePath, torrent: data,
                magnet: magnet, tags: row.tags, category: row.category, download: row.downloadLimit,
                upload: row.uploadLimit, seedPolicy: row.seedPolicy, sequential: row.sequential,
                edges: row.firstLastPiecePriority, superSeed: row.superSeeding,
                priorities: raw["priorities"] as? [Int] ?? []))
        }
        return items
    }

    func restore(_ item: SavedTorrent, destination: String?) async throws {
        let options: [String:Any] = ["savePath":destination ?? item.path, "stopped":true,
            "sequential":item.sequential, "firstLastPiecePriority":item.edges, "autoManaged":false,
            "tags":item.tags, "category":item.category ?? ""]
        var command: [String:Any] = ["op":"add","restoreID":item.id,"options":options]
        if let data = item.torrent { command["torrent"] = data.base64EncodedString() }
        else { command["magnet"] = item.magnet }
        let result = try await request(command)
        defer { refreshSoon() }
        guard let id = result["id"] as? String else { throw VaultError.invalid }
        _ = try await request(["op":"set_flags","ids":[id],"seedPolicy":item.seedPolicy,"superSeeding":item.superSeed])
        _ = try await request(["op":"set_torrent_limits","ids":[id],"downloadLimit":max(0,item.download),
                               "uploadLimit":max(0,item.upload)])
        for (index, priority) in item.priorities.enumerated() where priority != 1 {
            _ = try await request(["op":"file_priority","id":id,"fileIndex":index,"priority":priority])
        }
    }
}
