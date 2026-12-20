import Testing
import SwiftUI
import AppKit
@testable import Drift

@Test func libraryPerformance325() {
    let store = EmbeddedStore()
    let rows = Dictionary(uniqueKeysWithValues: (0..<1000).map { (String($0), ["name": "File \($0)"]) })
    let start = ContinuousClock.now
    store.replaceAll(rows)
    #expect(store.summaries().count == 1000)
    print("325 initial library", ContinuousClock.now - start)
    let before = ContinuousClock.now
    for i in 0..<100 {
        store.apply(torrents: ["1": ["name":"File 1", "downloadSpeed":i]], removed: [])
        #expect(store.summaries()[1].downloadSpeed == Int64(i))
    }
    print("325 hundred updates", ContinuousClock.now - before)
    store.apply(torrents: ["1":["name":"Apple"]], removed:["0"])
    #expect(store.summaries().first?.id == "1")
    store.remove(["1"])
    #expect(store.summaries().count == 998)
}

@MainActor @Test func routeRecovery325() async throws {
    var count = 0
    var online = false
    let recovery = TransferRecovery(delay: .milliseconds(10), changed: { online = $0 }, retry: { count += 1 })
    recovery.update(available: true)
    try await Task.sleep(for: .milliseconds(50))
    #expect(online && count == 0)
    recovery.wake()
    recovery.update(available: false)
    try await Task.sleep(for: .milliseconds(50))
    #expect(!online && count == 0)
    // The retry task starts on the main actor, which may still be rendering
    // other test windows when a fixed 50 ms sleep expires.
    func waitForRetry(_ expected: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while count < expected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    for _ in 0..<10 { recovery.update(available: true) }
    try await waitForRetry(1)
    #expect(online && count == 1)
    recovery.wake()
    try await waitForRetry(2)
    #expect(count == 2)
}

@Test func reconnectBudget325() {
    let lost = URLError(.networkConnectionLost)
    #expect(DirectDownload.retryDelay(lost, attempt: 5) == .seconds(8))
    #expect(DirectDownload.retryDelay(lost, attempt: 6) == nil)
    #expect(DirectDownload.retryDelay(DownloadError.sourceChanged, attempt: 1) == nil)
    #expect(DirectDownload.retryDelay(URLError(.serverCertificateUntrusted), attempt: 1) == nil)
    #expect(DirectDownload.retryDelay(URLError(.resourceUnavailable), attempt: 3) == nil)
}

private func row325(_ id: String) -> TorrentSummary {
    TorrentSummary(id: id, name: id, status: .downloading, progress: 0.1, size: 1200,
                   downloadSpeed: 10, uploadSpeed: 0, tags: [], remainingBytes: 1000, savePath: id)
}

@Test func forecast325() {
    var paused = row325("paused")
    paused.status = .stopped
    let rows = [row325("a"), row325("b"), row325("c"), paused]
    var calls = 0
    let report = DownloadCapacity.assess(rows, direct: ["d": 500]) { path in
        calls += 1
        return path == "c" ? ("other", .max) : ("same", DownloadCapacity.reserve + 2000)
    }
    #expect(calls == 4)
    #expect(report.shortfalls == ["a":500, "b":500])
    #expect(report.endangered.isEmpty)
    let low = DownloadCapacity.assess(rows, direct: [:]) { _ in ("same", DownloadCapacity.reserve + 149) }
    #expect(low.endangered == ["a","b","c"])
    let missing = DownloadCapacity.assess(rows, direct: [:]) { _ in nil }
    #expect(missing.endangered.isEmpty)
    let huge = DownloadCapacity.assess(rows, direct: ["a":.max]) { _ in ("same", 1) }
    #expect(huge.shortfalls["a"] == Int64.max - 1)
}

@Test func diagnostics325() {
    var row = row325("a")
    var stats = EngineStatistics(received: 0, sent: 0, wasted: 0, globalRatio: 0, freeSpaceOnDisk: 0)
    func detect(_ offline: Bool = false, _ shortage: Int64? = nil) -> TransferConstraint? {
        TransferConstraint.detect(row, stats: stats, globalLimit: 100, offline: offline, shortfall: shortage)
    }
    #expect(detect() == nil)
    stats.downloadSpeed = 95
    #expect(detect() == .globalLimit)
    row.downloadLimit = 10
    #expect(detect() == .torrentLimit)
    stats.diskQueuedJobs = 128
    #expect(detect() == .diskQueue)
    row.downloadSpeed = 0
    #expect(detect(true) == .offline)
    #expect(detect(true, 100) == .storage(100))
    stats.diskQueuedJobs = 0
    stats.downloadSpeed = 0
    #expect(detect() == .noPeers)
    row.peers = 2
    row.availability = 0.6
    #expect(detect() == .missingPieces)
    row.status = .stalled
    row.seeds = 1
    #expect(detect() == .waiting)
    row.status = .completed
    #expect(detect(true, 100) == nil)
}

@Test func boundedDetails325() {
    let store = EmbeddedStore()
    store.replaceAll(["1":["status":"stopped"]])
    #expect(!store.hasActiveTransfers())
    store.apply(torrents: ["1":["status":"downloading"]], removed: [])
    #expect(store.hasActiveTransfers())
    let details = EmbeddedStore.details([:], fallback: nil)
    for id in 1...1000 { store.setDetails(details, for: String(id)) }
    #expect((1...1000).count { store.details(for: String($0)) != nil } == 12)
    #expect(store.details(for: "1000") != nil)
    store.replaceAll([:])
    #expect(store.details(for: "1000") == nil)
}

@MainActor @Test func generalRendering325() throws {
    _ = NSApplication.shared
    let info = GeneralInfo(hash: "", savePath: "/tmp", addedOn: Date(), comment: "",
                           downloaded: 120, uploaded: 0, piecesTotal: 10, piecesHave: 1, connections: 3,
                           isPrivate: false, pieceAvailability: [1, 2, 2, 1], peersConnected: 3, peersTotal: 3)
    var row = row325("Sample")
    row.peers = 3
    row.availability = 1.5
    for width: CGFloat in [360, 740] {
        let host = NSHostingView(rootView: GeneralTabView(torrent: row, general: info, constraint: .storage(2000000000))
            .frame(width: width, height: 350).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        for style in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: style)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            #expect(data.count > 5000)
            if let dir = ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("General-\(Int(width))-\(style.rawValue).png"))
            }
        }
    }
}

@MainActor @Test func wakeNotification325() async throws {
    var receivedPath = false
    var retries = 0
    let recovery = TransferRecovery(delay: .milliseconds(10), changed: { _ in receivedPath = true },
                                    retry: { retries += 1 })
    let monitor = Task { await recovery.monitor() }
    defer { monitor.cancel() }
    for _ in 0..<100 where !receivedPath { try await Task.sleep(for: .milliseconds(20)) }
    try #require(receivedPath)
    recovery.update(available: true)
    let center = NSWorkspace.shared.notificationCenter
    for _ in 0..<10 {
        let before = retries
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        for _ in 0..<100 where retries == before { try await Task.sleep(for: .milliseconds(10)) }
        try #require(retries > before)
    }
    monitor.cancel()
    await monitor.value
    let end = retries
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    try await Task.sleep(for: .milliseconds(50))
    #expect(retries == end)
}

@Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "engine/build/drift-engine")))
func engineStartup325() async throws {
    let binary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("engine/build/drift-engine")
    let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("drift-start-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var times = [Duration]()
    for _ in 0..<5 {
        let engine = EmbeddedEngine(stateDir: root, socketPath: root.appendingPathComponent("engine.sock").path,
                                    binaryURL: binary)
        let begin = ContinuousClock.now
        do {
            _ = try await engine.start()
            times.append(ContinuousClock.now - begin)
            #expect(engine.isConnected)
            #expect(engine.loadTorrents().isEmpty)
            #expect(engine.engineStatistics() != nil)
        } catch {
            _ = await engine.stop()
            throw error
        }
        let stopped = await engine.stop()
        try #require(stopped)
    }
    print("325 engine ready including list", times)
}

@MainActor @Test func recordedPathBurst325() async throws {
    let start = ContinuousClock.now
    var instant = start
    var calls = 0
    let recovery = TransferRecovery(delay: .milliseconds(1), now: { instant },
                                    changed: { _ in }, retry: { calls += 1 })
    func path(_ second: Int, _ available: Bool) async throws {
        instant = start + .seconds(second)
        recovery.update(available: available)
        try await Task.sleep(for: .milliseconds(30))
    }
    try await path(0, true)
    try await path(1, false)
    try await path(19, false)
    for t in [20, 24, 34] { try await path(t, true) }
    #expect(calls == 1)
    recovery.willSleep()
    for t in [39, 46] { try await path(t, true) }
    #expect(calls == 1)
    instant = start + .seconds(68)
    recovery.wake()
    try await Task.sleep(for: .milliseconds(30))
    for t in [74, 89] { try await path(t, true) }
    #expect(calls == 2)
    try await path(91, false)
    try await path(92, true)
    #expect(calls == 3)
    try await path(125, true)
    #expect(calls == 4)
}
