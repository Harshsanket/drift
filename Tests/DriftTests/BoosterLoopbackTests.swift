import AppKit
import Foundation
import CryptoKit
import Network
import Testing
@testable import Drift

@Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_QA_PORT"] != nil))
@MainActor func boosterLoopback() async throws {
    let port = try #require(UInt16(ProcessInfo.processInfo.environment["DRIFT_QA_PORT"] ?? ""))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let expected = SHA256.hash(data: Data((0..<33422).flatMap { _ in Array(UInt8(0)...250) }))
    let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
    monitor.start(queue: .global())
    defer { monitor.cancel() }
    for _ in 0..<100 where monitor.currentPath.availableInterfaces.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    let local = try #require(monitor.currentPath.availableInterfaces.first { $0.type == .loopback })
    let localURL = try #require(URL(string: "http://127.0.0.1:\(port)/bound?x=2"))
    var request = URLRequest(url: localURL)
    request.setValue("bytes=10-1023", forHTTPHeaderField: "Range")
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let meter = BoosterRoutes(defaults: defaults)
    let (bound, header) = try await PinnedHTTP.send(request, via: local, limit: 1014, metered: false, meter: meter)
    #expect(header.statusCode == 206)
    #expect(bound == Data((10...1023).map { UInt8($0 % 251) }))
    print("Bound interface verified", local.name)
    meter.caps[local.name] = 4
    meter.budgets[local.name] = 1
    let remaining = 1_000_000 - bound.count
    request.setValue("bytes=0-\(remaining - 1)", forHTTPHeaderField: "Range")
    let meterStart = ContinuousClock.now
    let (paced, _) = try await PinnedHTTP.send(request, via: local, limit: remaining, metered: false, meter: meter)
    #expect(meterStart.duration(to: .now) >= .milliseconds(1950))
    #expect(paced.count == remaining && meter.exhausted(local.name))
    meter.budgets[local.name] = nil
    meter.caps[local.name] = nil
    // Only exercise a disposable, deliberately constrained QA volume.
    if let path = ProcessInfo.processInfo.environment["DRIFT_QA_VOLUME"] {
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        let values = try mount.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        let capacity = try #require(values.volumeTotalCapacity)
        let free = try #require(values.volumeAvailableCapacity)
        try #require(capacity < 256 * 1024 * 1024 && free > 80 * 1024 * 1024)
        let filler = mount.appendingPathComponent(UUID().uuidString)
        let name = UUID().uuidString
        let result = mount.appendingPathComponent(name)
        defer {
            try? FileManager.default.removeItem(at: filler)
            try? FileManager.default.removeItem(at: result)
        }
        try Data(repeating: 7, count: free - 60 * 1024 * 1024).write(to: filler, options: .withoutOverwriting)
        let transfer = DirectDownload(url: localURL, destination: mount.path, fileName: name,
                                      streams: 2, allowCellular: false, slowModeMbps: nil)
        transfer.start()
        for _ in 0..<300 where transfer.status == .probing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(transfer.status == .paused)
        try #require(transfer.errorMessage == DownloadError.diskFull.localizedDescription)
        #expect(transfer.writtenBytes == 0)
        try FileManager.default.removeItem(at: filler)
        transfer.start()
        for _ in 0..<500 where transfer.status != .done { try await Task.sleep(for: .milliseconds(10)) }
        try #require(transfer.status == .done)
        let bytes = try Data(contentsOf: result)
        #expect(SHA256.hash(data: bytes) == expected)
        print("Low disk pause, resume and hash verified")
    }
    // Exercise actual downloads with simulated battery and Low Power inputs.
    let power = PowerManagementManager.shared
    let previousLimit = power.httpLimit
    let previousFiles = power.directDownloads
    defer {
        power.applyPowerAction(batteryMode: .off, lowPowerMode: .off)
        power.directDownloads = previousFiles
        power.httpLimit = previousLimit
    }
    power.httpLimit = { 4 * 1024 * 1024 }
    for mode in ["power", "single"] {
        let url = try #require(URL(string: "/\(mode)", relativeTo: localURL)?.absoluteURL)
        let transfer = DirectDownload(url: url, destination: directory.path, fileName: "paced-" + mode,
                                      streams: 4, allowCellular: false, slowModeMbps: nil)
        power.directDownloads = { [transfer] in [transfer] }
        power.applyPowerAction(batteryMode: .pause, lowPowerMode: .off)
        transfer.start()
        try #require(transfer.status == .paused)
        power.applyPowerAction(batteryMode: .throttle, lowPowerMode: .off)
        if mode == "power" {
            for _ in 0..<200 where transfer.writtenBytes == 0 { try await Task.sleep(for: .milliseconds(5)) }
            try #require(transfer.writtenBytes > 0)
            power.applyPowerAction(batteryMode: .throttle, lowPowerMode: .pause)
            try #require(transfer.status == .paused)
            power.applyPowerAction(batteryMode: .off, lowPowerMode: .throttle)
        }
        let began = ContinuousClock.now
        for _ in 0..<800 where transfer.status != .done && transfer.status != .failed {
            try await Task.sleep(for: .milliseconds(10))
        }
        let duration = began.duration(to: .now)
        print("Power test", mode, duration, transfer.status, transfer.errorMessage)
        try #require(transfer.status == .done)
        #expect(duration >= .seconds(1.5))
        let contents = try Data(contentsOf: directory.appendingPathComponent("paced-" + mode))
        #expect(SHA256.hash(data: contents) == expected)
        power.applyPowerAction(batteryMode: .off, lowPowerMode: .off)
    }
    power.directDownloads = previousFiles
    // Drive the real AppKit actions against the isolated HTTP fixture.
    _ = NSApplication.shared
    let menuCenter = DownloadCenter.shared
    let menuURL = localURL.deletingLastPathComponent().appendingPathComponent("menu-test")
    let menuFile = menuCenter.startDirectDownload(url: menuURL, destinationFolder: directory.path, startImmediately: false)
    let sibling = menuCenter.startDirectDownload(
        url: menuURL.appendingPathComponent("parallel"), destinationFolder: directory.path, startImmediately: false)
    let menuModel = ListViewModel(completionMonitor: nil)
    menuModel.setWindowVisible(false)
    let controller = StatusItemController()
    controller.bindModel(menuModel)
    let menu = controller.menu
    controller.menuWillOpen(menu)
    let actions = try #require(menu.items.first { $0.title.hasPrefix("menu-test") }?.submenu)
    #expect(actions.items.first?.title == "Resume")
    actions.performActionForItem(at: 0)
    let other = try #require(menu.items.first { $0.title.hasPrefix("parallel") }?.submenu)
    other.performActionForItem(at: 0)
    for _ in 0..<100 where menuFile.status == .probing || sibling.status == .probing { try await Task.sleep(for: .milliseconds(2)) }
    try #require(menuFile.status == .running && sibling.status == .running)
    NotificationCenter.default.post(name: .driftRefreshed, object: menuModel)
    try await Task.sleep(for: .milliseconds(40))
    #expect(actions.items.first?.title == "Pause")
    actions.performActionForItem(at: 0)
    try #require(menuFile.status == .paused && sibling.status == .running)
    try await Task.sleep(for: .milliseconds(300))
    actions.performActionForItem(at: 0)
    for _ in 0..<500 where menuFile.status != .done || sibling.status != .done { try await Task.sleep(for: .milliseconds(10)) }
    try #require(menuFile.status == .done && sibling.status == .done)
    let siblingData = try Data(contentsOf: directory.appendingPathComponent(sibling.fileName))
    #expect(SHA256.hash(data: siblingData) == expected)
    let menuData = try Data(contentsOf: directory.appendingPathComponent(menuFile.fileName))
    #expect(SHA256.hash(data: menuData) == expected)
    controller.menuDidClose(menu)
    menuCenter.remove(menuFile)
    menuCenter.remove(sibling)
    print("Menu pause, resume and hash verified with hidden window")

    let center = DownloadCenter.shared
    center.admissionLimit = 1
    center.torrentCount = { 1 }
    let source = try #require(DownloadCenter.httpURL("http://127.0.0.1:\(port)/queue"))
    let first = center.startDirectDownload(url: source, destinationFolder: directory.path)
    let second = center.startDirectDownload(url: source.appendingPathComponent("second"), destinationFolder: directory.path)
    #expect(first.status == .idle && second.status == .idle)
    #expect(center.startDirectDownload(url: source, destinationFolder: directory.path) === first)
    // A restored queued item must not start before a fresh admission.
    let stored = try #require(DownloadSidecar.storedRecords().first { $0.id == second.id })
    let restored = DirectDownload(sidecar: stored)
    #expect(restored.status == .paused && restored.writtenBytes == 0)
    second.pause()
    center.torrentCount = { 0 }
    for _ in 0..<500 where first.status != .done { try await Task.sleep(for: .milliseconds(10)) }
    try #require(first.status == .done && second.status == .paused)
    #expect(second.replaceLink(source.appendingPathComponent("replacement")))
    for _ in 0..<500 where second.status != .done { try await Task.sleep(for: .milliseconds(10)) }
    try #require(second.status == .done)
    for file in [first,second] {
        let bytes = try Data(contentsOf: directory.appendingPathComponent(file.fileName))
        #expect(SHA256.hash(data: bytes) == expected)
    }
    center.admissionLimit = 0
    let stale = DirectDownload(sidecar: .init(id: UUID().uuidString, url: source,
        destination: directory.path, fileName: "expired", etag: "\"old-version\"",
        total: 33422 * 251, chunks: [.init(index: 0, offset: 0, length: 33422 * 251, written: 256)],
        streams: 1, allowCellular: false, slowModeMbps: 0))
    let refreshed = source.appending(queryItems: [.init(name: "version", value: "2")])
    try #require(stale.replaceLink(refreshed))
    for _ in 0..<200 where stale.status == .probing { try await Task.sleep(for: .milliseconds(10)) }
    #expect(stale.status == .paused && stale.errorMessage == DownloadError.sourceChanged.localizedDescription)
    #expect(stale.writtenBytes == 256 && stale.completedFetches == 0)
    stale.deleteEverything()
    // Run both real engines. The direct file must reserve the only
    // slot before probing, and its completion must release the torrent.
    let binary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("engine/build/drift-engine")
    let engine = EmbeddedEngine(stateDir: directory.appendingPathComponent("engine"),
        socketPath: "/tmp/drift-mixed-\(UUID().uuidString.prefix(8)).sock", binaryURL: binary)
    _ = try await engine.start()
    EngineHolder.shared.current = engine
    let socket = try #require(engine.currentConnection())
    let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + "deadbeef"
    _ = try await socket.request(EngineMessage(raw: ["op":"set_session_settings",
        "settings":["enableDHT":false, "enableLSD":false, "enablePeX":false]]))
    _ = try await socket.request(EngineMessage(raw: ["op":"add", "magnet":"magnet:?xt=urn:btih:" + hash,
        "options":["stopped":false]]))
    func state() async throws -> String {
        let result = try await socket.request(EngineMessage(raw: ["op":"list"]))
        let rows = try #require(result.raw["torrents"] as? [String:[String:Any]])
        return try #require(rows[hash]?["status"] as? String)
    }
    let active = ["downloading", "stalled"]
    for _ in 0..<100 {
        if active.contains(try await state()) { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(active.contains(try await state()))
    center.admissionLimit = 1
    let mixed = center.startDirectDownload(url: source.deletingLastPathComponent().appendingPathComponent("pause"),
        destinationFolder: directory.path)
    var observed = false
    for _ in 0..<500 {
        if mixed.status == .running {
            let status = try await state()
            if mixed.status == .running {
                #expect(status == "queued")
                observed = true
            }
        }
        if mixed.status == .done { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(observed && mixed.status == .done)
    for _ in 0..<100 {
        if active.contains(try await state()) { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(active.contains(try await state()))
    center.admissionLimit = 0
    EngineHolder.shared.current = nil
    _ = await engine.stop()
    try FileManager.default.removeItem(at: directory.appendingPathComponent(mixed.fileName))
    let stress = ProcessInfo.processInfo.environment["DRIFT_STRESS"] == "1"
    let soakMinutes = max(0, Int(ProcessInfo.processInfo.environment["DRIFT_SOAK_MINUTES"] ?? "") ?? 0)
    let deadline = ContinuousClock.now.advanced(by: .seconds(soakMinutes * 60))
    var cycle = 0
    repeat {
        cycle += 1
        let retries = (0..<(stress ? 20 : 1)).map { "retry-\(cycle)-" + String($0) }
        for mode in ["1","2","4","8","single","invalid","pause"] + (cycle == 1 ? ["reconnect"] : []) + retries {
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/\(mode)"))
            let transfer = DirectDownload(url: url, destination: directory.path, streams: Int(mode) ?? 8, allowCellular: false, slowModeMbps: nil)
            defer { try? FileManager.default.removeItem(at: directory.appendingPathComponent(mode)) }
            let start = ContinuousClock.now
            if mode == "pause" {
                for attempt in 0..<(stress ? 100 : 2) {
                    transfer.start()
                    for _ in 0..<100 where transfer.status == .probing { try await Task.sleep(for: .milliseconds(2)) }
                    try #require(transfer.status == .running)
                    transfer.pause()
                    if !attempt.isMultiple(of: 2) { try await Task.sleep(for: .milliseconds(15)) }
                    try #require(transfer.status == .paused)
                }
            }
            transfer.start()
            for _ in 0..<1500 {
                if transfer.status == .done || transfer.status == .failed || transfer.status == .paused { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            print("mode=\(mode) elapsed=\(start.duration(to: .now)) GETs=\(transfer.completedFetches) \(transfer.errorMessage)")
            if mode == "invalid" {
                #expect(transfer.status != .done)
                #expect(transfer.writtenBytes == 0)
                continue
            }
            try #require(transfer.status == .done)
            let result = try Data(contentsOf: directory.appendingPathComponent(mode))
            #expect(SHA256.hash(data: result) == expected)
        }
        if soakMinutes > 0 {
            let stamp = "cycle=\(cycle) pid=\(ProcessInfo.processInfo.processIdentifier) time=\(Date())\n"
            FileHandle.standardError.write(Data(stamp.utf8))
            try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .seconds(12))), clock: .continuous)
        }
    } while ContinuousClock.now < deadline
}
