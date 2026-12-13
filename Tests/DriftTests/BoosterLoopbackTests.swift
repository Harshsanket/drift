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
    let (bound, header) = try await PinnedHTTP.send(request, via: local, limit: 1014, metered: false)
    #expect(header.statusCode == 206)
    #expect(bound == Data((10...1023).map { UInt8($0 % 251) }))
    print("Bound interface verified", local.name)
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
    let stress = ProcessInfo.processInfo.environment["DRIFT_STRESS"] == "1"
    let soakMinutes = max(0, Int(ProcessInfo.processInfo.environment["DRIFT_SOAK_MINUTES"] ?? "") ?? 0)
    let deadline = ContinuousClock.now.advanced(by: .seconds(soakMinutes * 60))
    var cycle = 0
    repeat {
        cycle += 1
        let retries = (0..<(stress ? 20 : 1)).map { "retry-\(cycle)-" + String($0) }
        for mode in ["1","2","4","8","single","invalid","pause"] + retries {
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/\(mode)"))
            let transfer = DirectDownload(url: url, destination: directory.path, streams: Int(mode) ?? 8, allowCellular: false, slowModeMbps: nil)
            defer { try? FileManager.default.removeItem(at: directory.appendingPathComponent(mode)) }
            let start = ContinuousClock.now
            if mode == "pause" {
                for _ in 0..<(stress ? 100 : 2) {
                    transfer.start()
                    for _ in 0..<100 where transfer.status == .probing { try await Task.sleep(for: .milliseconds(2)) }
                    try #require(transfer.status == .running)
                    transfer.pause()
                    try await Task.sleep(for: .milliseconds(15))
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
