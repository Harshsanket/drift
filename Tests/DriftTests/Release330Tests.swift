import Foundation
import Testing
@testable import Drift

@Test func smartRules330() throws {
    var row = TorrentSummary(id: "1", name: "Ocean.Blue.mp4", status: .downloading, progress: 0.5,
        size: 1048576, downloadSpeed: 0, uploadSpeed: 0, eta: nil, tags: ["media"],
        addedOn: Date.now.timeIntervalSince1970, trackerHost: "test.invalid")
    var rule = SmartFolder(name: "Films", contains: "ocean,blue", requiredTag: "media")
    let legacy = try JSONDecoder().decode(SmartFolder.self, from: JSONEncoder().encode(rule))
    #expect(!legacy.matches(row))
    rule.filters = .init(type: "Video", status: "downloading", tracker: "TEST.invalid", minimum: 1, maximum: 1, days: 1)
    #expect(rule.valid && rule.matches(row))
    #expect(!rule.matches(name: row.name, tags: row.tags))
    row.size += 1
    #expect(!rule.matches(row))
    row.size -= 1
    rule.contains = "blue,red"
    #expect(!rule.matches(row))
    rule.filters.anyKeyword = true
    #expect(rule.matches(row))
    rule.filters.routing = "On add"
    #expect(!rule.valid)
    rule.filters.routing = "Manual"
    let start = ContinuousClock.now
    let count = (0..<10000).lazy.filter { _ in rule.matches(row) }.count
    #expect(count == 10000)
    print("10k folder matches", ContinuousClock.now - start)
}

@MainActor @Test func networkProfiles330() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let speed = SpeedSettings(defaults: defaults)
    speed.migrate(standard: .init(download: 100, upload: 100))
    speed.networkMode = "Either"
    #expect(speed.updateNetwork(expensive: true, constrained: false))
    #expect(speed.networkAlternative)
    #expect(!speed.updateNetwork(expensive: false, constrained: true))
    speed.powerThrottled = true
    #expect(!speed.updateNetwork(expensive: false, constrained: false))
    speed.powerThrottled = false
    #expect(speed.activeLimits?.download == 100)
    #expect(SpeedSettings(defaults: defaults).networkMode == "Either")
}

@Test func insights330() throws {
    var history = TrackerHistory()
    for _ in 0..<500 { history.record("Not working") }
    for _ in 0..<30 { history.record("Working") }
    history.record("Updating")
    #expect(history.score == 50 && history.samples.count == 60)
    let peer = PeerRow(ip: "127.0.0.1", port: 1, client: "Test", flags: "", connection: "TCP", progress: 1, downSpeed: 5, upSpeed: 0, country: "", countryCode: "", downloaded: 0, uploaded: 0)
    var idle = peer
    idle.downSpeed = 0
    let summary = PeerSummary([peer,peer,idle])
    #expect(summary.sources == 2 && summary.largestShare == 50 && summary.idle == 1)
    func key(_ name: String, hash: UInt8) throws -> ContentKey? {
        let info = Data("d4:infod6:lengthi100e4:name1:\(name)12:piece lengthi16384e6:pieces20:".utf8)
        return ContentKey(try TorrentMeta.decode(info + Data(repeating: hash, count: 20) + Data("ee".utf8)))
    }
    let first = try #require(try key("a",hash: 1))
    #expect(try first == key("b",hash: 1))
    #expect(try first != key("a",hash: 2))
}

@Test func cleanup330() {
    let now = Date.now
    var row = TorrentSummary(id: "a", name: "A", status: .stopped, progress: 1, size: 10, downloadSpeed: 0,
        uploadSpeed: 0, eta: nil, tags: ["Archive"], completedOn: now.timeIntervalSince1970 - 8 * 86400)
    var rule = SmartFolder(name: "Archive", requiredTag: "Archive")
    #expect(!rule.cleanupEligible(row, now: now))
    rule.filters.cleanupDays = 7
    #expect(rule.cleanupEligible(row, now: now))
    row.progress = 0.9
    #expect(!rule.cleanupEligible(row, now: now))
    row.progress = 1
    row.status = .seeding
    #expect(!rule.cleanupEligible(row, now: now))
    row.status = .stopped
    row.completedOn = 0
    #expect(!rule.cleanupEligible(row, now: now))
}

@Test func mediaSafety330() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data([1,2,3]).write(to: folder.appendingPathComponent("test"))
    try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "test")
    for path in ["../test", "link", "/test"] {
        let range = MediaRange(root: folder.path, path: path, available: 3, size: 3)
        await #expect(throws: Error.self) { try await range.read(at: 0, count: 3) }
    }
}

import SwiftUI
@MainActor @Test func views330() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    let file = FileRow(name: "Video.mp4", size: 1000, progress: 0.45, priority: .normal)
    let tracker = TrackerRow(url: "https://tracker.invalid/announce", status: "Working", peers: 3, seeds: 1, leeches: 2, downloaded: 0)
    let peer = PeerRow(ip: "127.0.0.1", port: 1, client: "Test", flags: "", connection: "TCP", progress: 1, downSpeed: 5, upSpeed: 0, country: "", countryCode: "", downloaded: 0, uploaded: 0)
    let views: [(String, AnyView)] = [
        ("actions",AnyView(FolderEditor(section: 1, model: model))),
        ("cleanup",AnyView(FolderEditor(section: 2, model: model))),
        ("files",AnyView(FilesTabView(rows: [file],torrentID:"sample"))),
        ("trackers",AnyView(TrackersTabView(model: model,torrentID:"sample",rows: [tracker]))),
        ("peers",AnyView(PeersTabView(rows: [peer]))),
        ("duplicates",AnyView(DuplicateReview(model: model)))
    ]
    for (name, view) in views {
        let start = ContinuousClock.now
        let width: CGFloat = ["actions","cleanup","duplicates"].contains(name) ? 546 : 900
        let host = NSHostingView(rootView: view.frame(width: width, height: 368).padding(20).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.appearance = NSAppearance(named: .aqua)
        window.setFrameOrigin(NSPoint(x: -4000, y: 200))
        window.orderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.10))
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        #expect(data.count > 5000)
        print(name, "render", ContinuousClock.now - start)
        if let dir = ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        window.orderOut(nil)
        window.contentView = nil
    }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_UI_INTERACTION"] == "1"))
func folderControls330() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    let host = NSHostingView(rootView: LibraryTools(model: model, tool: .folders).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -4000, y: 200))
    window.orderFront(nil)
    defer { window.orderOut(nil); window.contentView = nil }
    RunLoop.current.run(until: Date().addingTimeInterval(0.12))
    var renders = Set<Data>()
    for (x, name) in [(128,"actions"), (210,"cleanup"), (300,"activity"), (51,"rules")] {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: CGFloat(x), y: host.bounds.height - 108),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            NSApp.postEvent(event, atStart: false)
        }
        while let event = NSApp.nextEvent(matching: [.leftMouseUp, .leftMouseDown], until: Date().addingTimeInterval(0.04), inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        #expect(renders.insert(data).inserted)
        if let dir = ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("click-" + name + ".png"))
        }
    }
}
