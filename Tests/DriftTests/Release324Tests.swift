import AppKit
import SwiftUI
import Testing
@testable import Drift

private func transfer324(_ id: Int = 1) -> TorrentSummary {
    TorrentSummary(id: String(id), name: "File \(id)", status: .downloading, progress: 0.4,
                   size: 10000, downloadSpeed: 100, uploadSpeed: 30, eta: 60, tags: [], remainingBytes: 6000)
}

@MainActor @Test func menu324() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    model.torrents = (1...1000).map(transfer324)
    let controller = StatusItemController()
    let start = ContinuousClock.now
    controller.bindModel(model)
    for _ in 0..<10 { controller.bindModel(model) }
    print("11 menu builds with 1000 torrents", ContinuousClock.now - start)
    let menu = controller.menu
    #expect(menu.items.filter { $0.title.hasPrefix("File ") }.count == 8)
    let graph = try #require(menu.items.compactMap(\.view).first)
    #expect(graph.frame.height == 48)
    let timer = try #require(menu.items.first { $0.title.contains("Alt Speed") }?.submenu)
    #expect(timer.items.map(\.tag) == [15,30,60,0])
    #expect(menu.items.contains { $0.title.contains("schedule") || $0.title.contains("Next start") })
}

@MainActor @Test func health324() {
    var row = transfer324()
    #expect(row.swarmHealth == .searching)
    row.peers = 5
    #expect(row.swarmHealth == .unknown)
    row.availability = 0.8
    #expect(row.swarmHealth == .partial)
    row.seeds = 1
    #expect(row.swarmHealth == .limited)
    row.availability = 2
    #expect(row.swarmHealth == .healthy)
    row.status = .stalled
    #expect(row.swarmExplanation(globalLimit: 500).contains("limit"))
    row.status = .stopped
    #expect(row.swarmHealth == nil)
    let rows = (0..<10000).map(transfer324)
    let start = ContinuousClock.now
    let count = rows.count { $0.swarmHealth == .searching }
    print("10k health evaluations", ContinuousClock.now - start)
    #expect(count == 10000)
}

@Test func eta324() {
    var estimator = RollingETA()
    var rows = (0..<1000).map(transfer324)
    let start = ContinuousClock.now
    estimator.update(&rows, now: 0)
    rows[0].downloadSpeed = 1000
    estimator.update(&rows, now: 1)
    #expect(rows[0].eta == 35)
    #expect(rows[1].eta == 60)
    rows[0].status = .stopped
    estimator.update(&rows, now: 2)
    #expect(rows[0].eta == nil)
    rows[0].status = .downloading
    estimator.update(&rows, now: 3)
    #expect(rows[0].eta == 6)
    rows[0].downloadSpeed = 50
    estimator.update(&rows, now: 60)
    #expect(rows[0].eta == 120)
    print("5k ETA updates", ContinuousClock.now - start)
}

@MainActor @Test func spotlight324() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("test.txt")
    try Data([1]).write(to: file)
    try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("alias"), withDestinationURL: file)
    var ids = Set<String>()
    var fail = false
    let library = SpotlightLibrary(defaults: defaults) { change in
        if fail { throw CocoaError(.fileWriteUnknown) }
        switch change {
        case .add(let entry): ids.insert(entry.id)
        case .remove(let removed): ids.subtract(removed.map(\.id))
        }
    }
    let start = ContinuousClock.now
    await library.toggle(root: dir.path, name: "test.txt", size: 1)
    #expect(ids.isEmpty)
    await library.setEnabled(true)
    for name in ["alias", "../test.txt", "/test.txt"] {
        await library.toggle(root: dir.path, name: name, size: 1)
        #expect(ids.isEmpty)
    }
    await library.toggle(root: dir.path, name: "test.txt", size: 2)
    #expect(ids.isEmpty)
    await library.toggle(root: dir.path, name: "test.txt", size: 1)
    #expect(ids.count == 1)
    #expect(SpotlightLibrary(defaults: defaults).entries == library.entries)
    try Data([2]).write(to: file, options: .atomic)
    await library.prune()
    #expect(ids.isEmpty)
    await library.toggle(root: dir.path, name: "test.txt", size: 1)
    fail = true
    await library.setEnabled(false)
    #expect(library.message != nil && !library.enabled)
    fail = false
    await library.setEnabled(true)
    #expect(ids.isEmpty)
    print("Spotlight lifecycle with simulated index", ContinuousClock.now - start)
}

@MainActor @Test func views324() async throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = SpotlightLibrary(defaults: defaults) { _ in }
    await library.setEnabled(true)
    var samples: [SpeedSample] = []
    for i in 0..<60 {
        let at = Date().addingTimeInterval(Double(i - 60))
        samples.append(SpeedSample(at: at, down: Int64(i % 14 + 6), up: Int64(i % 6)))
    }
    let info = GeneralInfo(hash: "", savePath: "/tmp", addedOn: Date(), comment: "",
                           downloaded: 4000, uploaded: 0, piecesTotal: 10, piecesHave: 4)
    var row = transfer324()
    row.peers = 3
    row.availability = 0.5
    let start = ContinuousClock.now
    let host = NSHostingView(rootView: VStack {
        MenuRateGraph(samples: samples).frame(width: 272, height: 48)
        Form { SpotlightSection(library: library) }.formStyle(.grouped).frame(height: 165)
        SpotlightButton(root: "/tmp", name: "test.txt", size: 1, library: library)
        GeneralTabView(torrent: row, general: info)
    }.frame(width: 580, height: 490).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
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
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(style.rawValue + ".png"))
        }
    }
    print("Both appearance renders", ContinuousClock.now - start)
}

// Run separately so event dispatch stays in the synthetic window.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_UI_INTERACTION"] == "1"))
func controls324() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    let controller = StatusItemController()
    controller.bindModel(model)
    let original = WindowOpener.openDownloads
    defer { WindowOpener.openDownloads = original }
    var opened = false
    WindowOpener.openDownloads = { opened = true }
    let index = try #require(controller.menu.items.firstIndex { $0.title == "Open Downloads…" })
    controller.menu.performActionForItem(at: index)
    #expect(opened)
}

@MainActor @Test func spotlightHandoff324() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try Data([42]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let folder = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = SpotlightLibrary(defaults: defaults, directory: folder)
    await library.setEnabled(true)
    await library.toggle(root: file.deletingLastPathComponent().path, name: suite, size: 1)
    let entry = try #require(library.entries.values.first)
    let activity = SpotlightLibrary.shortcut(entry, in: folder)
    #expect(try Data(contentsOf: activity) == Data(entry.id.utf8))
    let copied = file.deletingLastPathComponent().appendingPathComponent(activity.lastPathComponent)
    #expect(!library.reveal(copied))
    var result: [URL] = []
    let accepted = library.reveal(activity) { result.append($0) }
    #expect(accepted)
    for _ in 0..<100 where result.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(result.map(\.path) == [file.path])
    try Data([1]).write(to: file, options: .atomic)
    library.reveal(activity) { result.append($0) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(result.count == 1)
    await library.setEnabled(false)
    #expect(!FileManager.default.fileExists(atPath: activity.path))
    let rejected = library.reveal(activity) { result.append($0) }
    #expect(!rejected)
}

@MainActor @Test func menuRefresh324() async throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    model.setWindowVisible(false)
    model.torrents = (1...1000).map(transfer324)
    let controller = StatusItemController()
    controller.bindModel(model)
    let menu = controller.menu
    let graph = try #require(menu.items.compactMap(\.view).first)
    let first = try #require(menu.items.first { $0.title.hasPrefix("File 1 (") })
    controller.menuWillOpen(menu)
    model.torrents[0].progress = 0.78
    try await Task.sleep(for: .milliseconds(1400))
    #expect(first.title.contains("78%"))
    #expect(menu.items.compactMap(\.view).first === graph)
    model.torrents.removeFirst()
    NotificationCenter.default.post(name: .driftRefreshed, object: model)
    try await Task.sleep(for: .milliseconds(100))
    #expect(!first.isEnabled)
    controller.menuDidClose(menu)
    #expect(!menu.items.contains { $0 === first })
    var timings: [Double] = []
    for _ in 0..<100 {
        let start = ProcessInfo.processInfo.systemUptime
        controller.bindModel(model)
        controller.menuWillOpen(menu)
        controller.menuDidClose(menu)
        timings.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
    print("100 menu cycles, 1000 rows, p95 milliseconds", timings.sorted()[94])
    #expect(menu.items.compactMap(\.view).first === graph)
}
