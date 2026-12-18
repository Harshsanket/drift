import Testing
import SwiftUI
@testable import Drift

@Test func vault331() async throws {
    let root = URL.temporaryDirectory.appending(path:UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let vault = RecoveryVault(root:root)
    let archive = LibraryArchive(folders:[SmartFolder(name:"Ocean",contains:"wave")])
    try await vault.save(archive,kind:"Snapshot")
    let file = try #require(await vault.versions().first)
    #expect(try await RecoveryVault(root:root).read(file).folders == archive.folders)
    let password = UUID().uuidString
    var data = try ArchiveCipher.seal(archive,password:password)
    #expect(data.range(of:Data("Ocean".utf8)) == nil)
    #expect(throws: (any Error).self) { try ArchiveCipher.open(data,password:UUID().uuidString) }
    data[data.count-1] ^= 1
    #expect(throws: (any Error).self) { try ArchiveCipher.open(data,password:password) }
}

@MainActor @Test func recovery331() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor:nil)
    let host = NSHostingView(rootView:LibraryTools(model:model,tool:.recovery).background(Color(nsColor:.windowBackgroundColor)))
    let window = NSWindow(contentRect:CGRect(origin:.zero,size:host.fittingSize),styleMask:[.borderless],backing:.buffered,defer:false)
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()
    #expect(host.bounds.width == 590)
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
    host.cacheDisplay(in:host.bounds,to:rep)
    if let dir = ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"] {
        try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:dir).appending(path:"vault.png"))
    }
}

@MainActor @Test func sync331() async throws {
    let root = URL.temporaryDirectory.appending(path:UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let password = UUID().uuidString
    let a = SettingsChannel(folder:root,password:password)
    let b = SettingsChannel(folder:root,password:password)
    var archive = LibraryArchive(folders:[SmartFolder(name:"First",contains:"wave")],settings:.init())
    #expect(try await a.exchange(archive) == nil)
    let incoming = try await b.exchange(nil)
    #expect(incoming?.folders == archive.folders)
    archive.folders[0].name = "Updated"
    #expect(try await a.exchange(archive) == nil)
    let conflict = try await b.exchange(incoming)
    #expect(conflict?.folders == archive.folders)
    #expect(try await a.exchange(nil) == nil)
}

@MainActor @Test func history331() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:name))
    defer { defaults.removePersistentDomain(forName:name) }
    let history = ObservationHistory(defaults:defaults)
    let tracker = TrackerRow(url:"https://example.invalid/private",status:"Working",peers:1,seeds:1,leeches:0,downloaded:0)
    #expect(history.trackers("one",rows:[tracker])[tracker.url]?.score == 100)
    let restarted = ObservationHistory(defaults:defaults)
    #expect(restarted.trackers("one",rows:[tracker])[tracker.url]?.samples == [true])
    #expect(defaults.data(forKey:"insights.samples")?.range(of:Data("private".utf8)) == nil)
    let log = TransferLibrary(defaults:defaults)
    for i in 0...100 { log.log(String(i)) }
    #expect(TransferLibrary(defaults:defaults).events.count == 100)
    let speed = SpeedSettings(defaults:defaults)
    speed.migrate(standard:.init(download:1024,upload:1024))
    speed.saveSchedule(.init(condition:"Metered",enabled:true,startMinutes:0,endMinutes:0))
    _ = speed.updateNetwork(expensive:true,constrained:false)
    #expect(speed.alternativeEnabled)
    _ = speed.updateNetwork(expensive:false,constrained:false)
    #expect(!speed.alternativeEnabled)
}

@MainActor @Test func selection331() {
    let row = TorrentSummary(id:"x",name:"ocean",status:.stalled,progress:0.1,size:1024,downloadSpeed:0,uploadSpeed:0,eta:nil,tags:[])
    var folder = SmartFolder(name:"Films",contains:"ocean",requiredTag:"missing")
    #expect(!folder.matches(row))
    folder.filters.anyCondition = true
    #expect(folder.matches(row))
    #expect(row.outlook.contains("trackers"))
    let files = ["10.mp4","2.mov","3.mkv","1.mp4"].enumerated().map {
        FileRow(name:$1,size:1,progress:1,priority:$0 == 3 ? .ignored : .normal)
    }
    #expect(MediaPlayer.playlist(files) == [1,0])
    #expect(MediaPlayer.bookmark("one",0) != MediaPlayer.bookmark("one",1))
}

@MainActor @Test func bookmarks331() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:name))
    defer { defaults.removePersistentDomain(forName:name) }
    let store = PlaybackPositions(defaults:defaults)
    store.save("abc",seconds:42)
    #expect(PlaybackPositions(defaults:defaults).read("abc") == 42)
    store.save("abc",seconds:0)
    #expect(PlaybackPositions(defaults:defaults).read("abc") == 0)
}
