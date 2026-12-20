import Testing
import Foundation
import AppKit
@testable import Drift

@Test func macIntake332() {
    for invalid in ["file:///tmp/example", "javascript:alert(1)", "magnet:?xt=urn:btih:abc", "http://user:pass@domain/", "https://a\nhttps://b", "drift://add"] {
        #expect(MacInput.link(invalid) == nil)
    }
    #expect(MacInput.link("magnet:?xt=urn:btih:" + String(repeating:"a", count:40)) != nil)
    #expect(MacInput.link("https://example.org/movie.mp4") != nil)
    let start = ContinuousClock.now
    for _ in 0..<10000 { _ = MacInput.link("https://example.org/movie.mp4") }
    print("10k intake validations",ContinuousClock.now - start)
}

@MainActor @Test func macFocus332() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let speed = SpeedSettings(defaults: defaults)
    let limits = SpeedSettings.Limits(download: 100000, upload: 70000)
    speed.migrate(standard: limits)
    speed.focus = .alternative
    #expect(speed.activeLimits != limits)
    speed.focus = .full
    #expect(speed.activeLimits?.download == 0)
    speed.powerThrottled = true
    #expect(speed.activeLimits?.download != 0)
    speed.powerThrottled = false
    speed.focus = nil
    #expect(speed.activeLimits == limits)
    #expect(SpeedSettings(defaults: defaults).activeLimits == limits)
}

@Test func torrentPreview332() throws {
    let fixture = Data("d8:announce4:test4:infod6:lengthi2048e4:name8:clip.mov12:piece lengthi16384e7:privatei1eee".utf8)
    let preview = try TorrentPreview(fixture)
    #expect(preview.title == "clip.mov")
    #expect(preview.details.contains("Private"))
    #expect(preview.files.count == 1)
    #expect(throws: (any Error).self) { try TorrentPreview(fixture.dropLast()) }
    #expect(throws: (any Error).self) { try TorrentPreview(Data(repeating: 100, count: 1000)) }
    let start = ContinuousClock.now
    for _ in 0..<100 { _ = try TorrentPreview(fixture) }
    print("100 Quick Look summaries",ContinuousClock.now - start)
}

@Test func finderTags332() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("sample.txt")
    try Data("sample".utf8).write(to: url)
    try FinderOutput.merge(["Keep"], at: url)
    try FinderOutput.merge(["Drift", "Drift"], at: url)
    let tags = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
    #expect(Set(tags) == ["Keep","Drift"])
    let alias = folder.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
    #expect(!FinderOutput.available(alias))
}

@MainActor @Test func dockAndServices332() async throws {
    let app = NSApplication.shared
    let delegate = DriftAppDelegate()
    let model = ListViewModel(completionMonitor: nil)
    delegate.model = model
    let menu = try #require(delegate.applicationDockMenu(app))
    #expect(menu.items.contains { $0.title == "Download from Clipboard" })
    #expect(menu.items.contains { $0.title == "Alternative Speed Limits" })
    #expect(MacAlerts.categories.count == 8)
    let service = MacIntegration()
    service.model = model
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("https://example.org/a.zip", forType: .string)
    var error: NSString?
    service.download(board, userData: nil, error: &error)
    for _ in 0..<50 where !model.showAddSheet { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.showAddSheet)
    #expect(error == nil)
    board.clearContents()
    board.setString("file:///etc/hosts", forType: .string)
    service.download(board, userData: nil, error: &error)
    #expect(error != nil)
}

@MainActor @Test func scheduleFuture332() throws {
    let start = Calendar.current.dateInterval(of: .minute, for: Date.now.addingTimeInterval(30 * 86400))!.start
    let parts = Calendar.current.dateComponents([.hour,.minute], from: start)
    let rule = TorrentSchedule(enabled:true,startMinutes:parts.hour! * 60 + parts.minute!,durationMinutes:0,scheduledFrom:start)
    #expect(!rule.isActive(at: .now))
    #expect(rule.nextStart(after: .now) == start)
    #expect(rule.isActive(at: start))
}

@MainActor @Test func focusTransitions332() {
    let manager = PowerManagementManager()
    var paused = [String]()
    var resumed = [String]()
    manager.activeTorrentIDs = { ["manual", "auto"] }
    manager.pauseTorrents = { paused += $0 }
    manager.resumeTorrents = { resumed += $0 }
    manager.applyPowerAction(batteryMode: .off, lowPowerMode: .off, focusPause: true)
    manager.applyPowerAction(batteryMode: .off, lowPowerMode: .off, focusPause: true)
    #expect(paused.sorted() == ["auto","manual"])
    manager.cancelAutomaticResume(for: ["manual"])
    manager.applyPowerAction(batteryMode: .pause, lowPowerMode: .off, focusPause: false)
    #expect(resumed.isEmpty)
    manager.applyPowerAction(batteryMode: .off, lowPowerMode: .off, focusPause: false)
    #expect(resumed == ["auto"])
}

@MainActor @Test func scheduleReminder332() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TorrentScheduleStore(defaults: defaults)
    let now = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600 * 10)
    let start = now.addingTimeInterval(60)
    let parts = Calendar.current.dateComponents([.hour,.minute], from: start)
    let rule = TorrentSchedule(enabled:true,startMinutes:parts.hour! * 60 + parts.minute!,durationMinutes:60)
    store.setSchedule(rule, for: "a")
    #expect(!store.consumeReminder(id: "a", start: now, now: now))
    #expect(store.consumeReminder(id: "a", start: start, now: now))
    #expect(!store.consumeReminder(id: "a", start: start, now: now))
    let row = TorrentSummary(id:"a",name:"Example",status:.stopped,progress:0,size:100,downloadSpeed:0,uploadSpeed:0,tags:[])
    var starts = [String]()
    let restored = TorrentScheduleStore(defaults: defaults)
    restored.evaluate(torrents:[row], at:start, start:{ starts += $0 },stop:{_ in})
    #expect(starts.isEmpty)
    restored.evaluate(torrents:[row], at:Calendar.current.date(byAdding:.day,value:1,to:start)!, start:{ starts += $0 },stop:{_ in})
    #expect(starts == ["a"])
}

@MainActor @Test func nativeLauncher332() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
    let source = dir.appendingPathComponent("fixture")
    let installed = dir.appendingPathComponent("Drift Add.app")
    let prompt = URL(string: "drift-download://prompt")!
    let manager = FileManager.default
    try manager.createDirectory(at: source, withIntermediateDirectories: true)
    let library = SpotlightLibrary(defaults: defaults, directory: dir, launcherSource: source, applications: dir)
    #expect(!library.opensPrompt(prompt))
    library.setLauncher(true)
    #expect(library.opensPrompt(prompt))
    #expect(!library.enabled)
    for invalid in ["drift-download://prompt?url=https://example.org", "drift-download://pause", "file:///tmp/test"] {
        #expect(!library.opensPrompt(URL(string: invalid)!))
    }
    let restored = SpotlightLibrary(defaults: defaults, directory: dir, launcherSource: source, applications: dir)
    #expect(restored.opensPrompt(prompt))
    try manager.moveItem(at: installed, to: dir.appendingPathComponent("moved"))
    try manager.createDirectory(at: installed, withIntermediateDirectories: false)
    restored.setLauncher(false)
    #expect(manager.fileExists(atPath: installed.path))
    restored.setLauncher(true)
    #expect(!restored.launcherEnabled)
    try manager.removeItem(at: installed)
    try manager.createSymbolicLink(at: installed, withDestinationURL: source)
    restored.setLauncher(true)
    #expect(!restored.launcherEnabled)
    #expect(try manager.destinationOfSymbolicLink(atPath: installed.path) == source.path)
}

@MainActor @Test func optionalSmartFolders332() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = TransferLibrary(defaults: defaults)
    let rule = SmartFolder(name: "Images", contains: ".iso", requiredTag: "linux")
    library.folders = [rule]
    #expect(library.foldersEnabled)
    #expect(library.activeFolders.first?.id == rule.id)
    let saved = try #require(defaults.data(forKey: "library.folders"))
    for _ in 0..<100 {
        library.foldersEnabled = false
        #expect(library.activeFolders.isEmpty)
        library.foldersEnabled = true
        #expect(library.activeFolders.first?.id == rule.id)
    }
    library.foldersEnabled = false
    let restored = TransferLibrary(defaults: defaults)
    #expect(!restored.foldersEnabled)
    #expect(restored.activeFolders.isEmpty)
    #expect(restored.folders.first?.id == rule.id)
    #expect(defaults.data(forKey: "library.folders") == saved)
    restored.foldersEnabled = true
    #expect(TransferLibrary(defaults: defaults).activeFolders.first?.id == rule.id)
}

@MainActor @Test func uninstallIntegrationCleanup332() async throws {
    let fm = FileManager.default
    let id = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: id))
    let root = fm.temporaryDirectory.appendingPathComponent(id).resolvingSymlinksInPath()
    let source = root.appendingPathComponent("Source.app")
    let links = root.appendingPathComponent("Links")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    defer {
        defaults.removePersistentDomain(forName: id)
        try? fm.removeItem(at: root)
    }
    let file = root.appendingPathComponent("download.txt")
    try Data([7]).write(to: file)
    let library = SpotlightLibrary(defaults: defaults, directory: links, launcherSource: source, applications: root)
    library.setLauncher(true)
    try #require(library.launcherEnabled)
    await library.setEnabled(true)
    await library.toggle(root: root.path, name: file.lastPathComponent, size: 1)
    try #require(library.entries.count == 1)
    try Data([9]).write(to: links.appendingPathComponent("keep"))
    let success = await AppUninstaller.removeIntegrations(library)
    #expect(success)
    #expect(!fm.fileExists(atPath: root.appendingPathComponent("Drift Add.app").path))
    #expect(try fm.contentsOfDirectory(atPath: links.path) == ["keep"])
    #expect(try Data(contentsOf: file) == Data([7]))

    let failing = SpotlightLibrary(defaults: defaults, directory: links, applications: root,
                                   apply: { _ in throw CocoaError(.fileWriteNoPermission) })
    let shouldProceed = await AppUninstaller.removeIntegrations(failing)
    #expect(!shouldProceed)
    #expect(defaults.bool(forKey: "spotlight.pendingClear"))
}
