// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SwiftUI
import Testing
@testable import Drift

@MainActor @Test func watchedFileReplacement332() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("test.torrent")
    try Data("first".utf8).write(to: file)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let monitor = WatchedFolderMonitor(defaults: defaults)
    defer { monitor.stop() }
    var responses: [@MainActor (Bool) -> Void] = []
    monitor.start { _, _, finish in responses.append(finish) }
    let rule = WatchedFolderRule(folderPath: root.path, deleteAfterAdd: true)
    monitor.addRule(rule)
    monitor.scanNow()
    #expect(responses.count == 1 && monitor.importedCount == 0)
    #expect(FileManager.default.fileExists(atPath: file.path))
    responses.removeFirst()(false)
    monitor.scanNow(automatic: true)
    #expect(responses.isEmpty && monitor.importedCount == 0)
    monitor.scanNow()
    let replacement = Data("other".utf8)
    try replacement.write(to: file, options: .atomic)
    responses.removeFirst()(true)
    #expect(try Data(contentsOf: file) == replacement)
    monitor.scanNow()
    monitor.removeRule(id: rule.id)
    responses.removeFirst()(true)
    #expect(try Data(contentsOf: file) == replacement)
}

@MainActor @Test func watchedEngineAcknowledgement332() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("incoming")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = folder.appendingPathComponent("fixture.torrent")
    try Data("partial".utf8).write(to: file)
    let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("engine/build/drift-engine")
    let engine = EmbeddedEngine(stateDir: root, socketPath: "/tmp/\(UUID()).sock", binaryURL: binary)
    _ = try await engine.start()
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let monitor = WatchedFolderMonitor(defaults: defaults)
    defer { monitor.stop() }
    var completed = 0
    monitor.start { source, options, finish in
        Task {
            do { try await engine.addConfirmed(source: source, options: options); finish(true) }
            catch { finish(false) }
            completed += 1
        }
    }
    monitor.addRule(WatchedFolderRule(folderPath: folder.path, savePath: root.path,
                                      startAutomatically: false, deleteAfterAdd: true))
    for _ in 0..<200 where completed == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(completed == 1 && monitor.importedCount == 0)
    #expect(FileManager.default.fileExists(atPath: file.path))
    let metadata = "d4:infod6:lengthi4e4:name7:fixture12:piece lengthi16384e6:pieces20:123456789012345678907:privatei1eee"
    try Data(metadata.utf8).write(to: file, options: .atomic)
    monitor.scanNow(automatic: true)
    for _ in 0..<200 where completed < 2 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(completed == 2 && monitor.importedCount == 1)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(engine.loadTorrents().contains { $0.name == "fixture" })
    _ = await engine.stop()
}

@MainActor @Test func rssPendingImport332() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: state) }
    let mgr = RSSManager(defaults: defaults, stateURL: state)
    var completions: [@MainActor (Bool) -> Void] = []
    mgr.start { _, _, done in completions.append(done) }
    defer { mgr.stop() }
    let article = FeedEntry(id: "one", title: "test S01E02", link: "", torrentURL: "https://example.invalid/file.torrent",
                            publishedAt: nil, sizeBytes: nil, summary: "")
    var duplicate = article
    duplicate.id = "two"
    let feed = FeedSubscription(name: "test", url: "https://example.invalid", articles: [article, duplicate])
    mgr.feeds = [feed]
    mgr.addRule(RSSAutoRule(name: "one", smartFilter: true, affectedFeedIDs: [feed.id]))
    mgr.evaluateRules(for: feed)
    #expect(completions.count == 1 && mgr.downloadedArticleIDs.isEmpty)
    completions.removeFirst()(false)
    #expect(mgr.failedImports.contains(article.id) && !mgr.isImporting(article.id))
    #expect(mgr.totalUnreadCount == 2 && mgr.rules[0].lastMatchedAt == nil)
    mgr.evaluateRules(for: feed)
    completions.removeFirst()(true)
    mgr.evaluateRules(for: feed)
    #expect(mgr.failedImports.isEmpty && !mgr.isImporting(article.id))
    #expect(completions.isEmpty && mgr.totalUnreadCount == 1)
    #expect(mgr.rules[0].matchedEpisodes == ["S01E02"])
    #expect(RSSManager(defaults: defaults, stateURL: state).downloadedArticleIDs == ["one"])
    mgr.removeFeed(id: feed.id)
    #expect(!mgr.rules[0].enabled)
}

@MainActor @Test func directFileOwnership332() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("scheduled.bin")
    let original = Data("user data".utf8)
    let url = try #require(URL(string: "https://example.invalid/scheduled.bin"))
    func task() -> DirectDownload {
        DirectDownload(url: url, destination: root.path, streams: 1, allowCellular: false, slowModeMbps: nil)
    }
    let scheduled = task()
    try original.write(to: file)
    #expect(throws: DownloadError.destinationChanged) { try scheduled.openPartialFile() }
    scheduled.deleteEverything()
    #expect(try Data(contentsOf: file) == original)
    try fm.removeItem(at: file)
    let partial = task()
    try partial.openPartialFile().close()
    let record = try #require(DownloadSidecar.storedRecords().first { $0.id == partial.id })
    let relaunched = DirectDownload(sidecar: record)
    try relaunched.openPartialFile().close()
    try original.write(to: file, options: .atomic)
    #expect(throws: DownloadError.destinationChanged) { try relaunched.openPartialFile() }
    relaunched.deleteEverything()
    #expect(try Data(contentsOf: file) == original)
    try fm.removeItem(at: file)
    let directory = task()
    try fm.createDirectory(at: file, withIntermediateDirectories: false)
    let nested = file.appendingPathComponent("keep")
    try original.write(to: nested)
    directory.deleteEverything()
    #expect(try Data(contentsOf: nested) == original)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_QA_PORT"] != nil))
func directCollisionRecovery332() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let port = try #require(ProcessInfo.processInfo.environment["DRIFT_QA_PORT"])
    let link = try #require(URL(string: "http://127.0.0.1:\(port)/collision"))
    let transfer = DirectDownload(url: link, destination: root.path, streams: 4, allowCellular: false, slowModeMbps: nil)
    let file = root.appendingPathComponent("collision")
    let original = Data("not a download".utf8)
    try original.write(to: file)
    transfer.start()
    for _ in 0..<300 where transfer.status != .paused { try await Task.sleep(for: .milliseconds(10)) }
    try #require(transfer.status == .paused && transfer.completedFetches == 0)
    #expect(try Data(contentsOf: file) == original)
    try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("keep"))
    transfer.start()
    for _ in 0..<500 where transfer.status != .done { try await Task.sleep(for: .milliseconds(10)) }
    try #require(transfer.status == .done)
    let expected = Data((0..<33422).flatMap { _ in Array(UInt8(0)...250) })
    #expect(try Data(contentsOf: file) == expected)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_QA_PORT"] != nil))
func directPowerResume332() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let port = try #require(ProcessInfo.processInfo.environment["DRIFT_QA_PORT"])
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/power"))
    let manager = PowerManagementManager.shared
    let oldFiles = manager.directDownloads
    let oldLimit = manager.httpLimit
    let center = DownloadCenter.shared
    let file = center.startDirectDownload(url: url, destinationFolder: root.path, startImmediately: false)
    manager.directDownloads = { [file] }
    manager.httpLimit = { 512 * 1024 }
    defer {
        manager.applyPowerAction(batteryMode: .off, lowPowerMode: .off)
        manager.httpLimit = oldLimit
        manager.directDownloads = oldFiles
        if center.downloads.contains(where: { $0 === file }) { center.remove(file) }
    }
    manager.applyPowerAction(batteryMode: .pause, lowPowerMode: .off)
    file.start()
    try await Task.sleep(for: .milliseconds(250))
    try #require(file.status == .paused && file.writtenBytes == 0)
    manager.applyPowerAction(batteryMode: .off, lowPowerMode: .throttle)
    try await Task.sleep(for: .milliseconds(1600))
    try #require(file.writtenBytes > 0 && file.writtenBytes <= 1024 * 1024)
    manager.applyPowerAction(batteryMode: .pause, lowPowerMode: .throttle)
    let paused = file.writtenBytes
    try await Task.sleep(for: .milliseconds(400))
    try #require(file.status == .paused && file.writtenBytes == paused)
    manager.applyPowerAction(batteryMode: .off, lowPowerMode: .off)
    for _ in 0..<400 where file.status != .done { try await Task.sleep(for: .milliseconds(10)) }
    try #require(file.status == .done)
    center.remove(file)
    #expect(center.existing(url: url, folder: root.path) == nil)
    let expected = Data((0..<33422).flatMap { _ in Array(UInt8(0)...250) })
    #expect(try Data(contentsOf: root.appendingPathComponent("power")) == expected)
}

@MainActor @Test func watchedBurst332() throws {
    let fm = FileManager.default
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let folder = fm.temporaryDirectory.appendingPathComponent(suite)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder); defaults.removePersistentDomain(forName: suite) }
    for i in 0..<25 { try Data([1]).write(to: folder.appendingPathComponent("\(i).torrent")) }
    let monitor = WatchedFolderMonitor(defaults: defaults)
    defer { monitor.stop() }
    var pending: [@MainActor (Bool) -> Void] = []
    monitor.start { _, _, finish in pending.append(finish) }
    monitor.addRule(WatchedFolderRule(folderPath: folder.path))
    for _ in 0..<7 {
        monitor.scanNow()
        #expect(pending.count <= 4)
        for finish in pending { finish(true) }
        pending.removeAll()
    }
    #expect(monitor.importedCount == 25)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_IMPORT_UI"] == "1"))
func importFeedbackUI332() throws {
    let defaults = UserDefaults.standard
    let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    var isolated = arguments
    isolated["drift.download.ids"] = [String]()
    defaults.setVolatileDomain(isolated, forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
    _ = NSApplication.shared
    let directory = try #require(ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"])
    let root = URL(fileURLWithPath: directory)
    let feed = RSSManager.shared
    let center = DownloadCenter.shared
    // Run only under an isolated testing helper.
    try #require(feed.feeds.isEmpty && center.downloads.isEmpty)
    let article = FeedEntry(id: "entry", title: "Linux image", link: "", torrentURL: "https://example.invalid/test.torrent",
                            publishedAt: nil, sizeBytes: 2048, summary: "")
    let fixture = FeedSubscription(name: "Test feed", url: "https://example.invalid", articles: [article])
    feed.feeds = [fixture]
    feed.start { _, _, finish in finish(false) }
    feed.downloadArticle(article, feedID: fixture.id)
    let file = center.startDirectDownload(url: URL(string: "https://example.invalid/file.bin")!,
                                          destinationFolder: directory, startImmediately: false)
    defer { feed.stop(); feed.feeds = []; center.remove(file) }
    let model = ListViewModel(completionMonitor: nil)
    let screens = [("rss", AnyView(RSSPaneView(model: model, dockClearance: 0)), CGFloat(800)),
                   ("downloads", AnyView(DownloadCenterView()), CGFloat(420))]
    for (name, screen, width) in screens {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let host = NSHostingView(rootView: screen.frame(width: width, height: 360).background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.appearance = NSAppearance(named: appearance)
            window.setFrameOrigin(NSPoint(x: -4000, y: 200))
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            RunLoop.current.run(until: Date().addingTimeInterval(0.18))
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            #expect(data.count > 5000)
            try data.write(to: root.appendingPathComponent(name + appearance.rawValue + ".png"))
        }
    }
}
