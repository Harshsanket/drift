import Foundation
import SwiftUI
import AppKit
import Testing
@testable import Drift

@Test func recoveryDigest() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("abc".utf8).write(to: file)
    #expect(try FileIntegrity.digest(file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    try Data(repeating: 0, count: 16_777_216).write(to: file)
    let start = ContinuousClock.now
    let hash = try FileIntegrity.digest(file)
    print("16 MiB hash", ContinuousClock.now - start)
    #expect(FileIntegrity.valid(hash))
    #expect(!FileIntegrity.valid(String(repeating: "z", count: 64)))
    try FileManager.default.removeItem(at: file)
    #expect(throws: Error.self) { try FileIntegrity.digest(file) }
}

@MainActor @Test func recoveryLibrary() throws {
    let key = UUID().uuidString
    let store = try #require(UserDefaults(suiteName: key))
    defer { store.removePersistentDomain(forName: key) }
    let library = TransferLibrary(defaults: store)
    library.record("ignored")
    #expect(library.history.isEmpty)
    library.days = 30
    library.record("expired", at: .now.addingTimeInterval(-9 * 86400))
    library.record("kept")
    library.days = 7
    #expect(TransferLibrary(defaults: store).history.map(\.name) == ["kept"])
    let kept = try #require(library.history.first)
    library.delete(kept.id)
    #expect(TransferLibrary(defaults: store).history.isEmpty)
    library.record("erase on disable")
    library.days = 0
    #expect(store.data(forKey: "library.history") == nil)
    let rule = SmartFolder(name: "Images", contains: ".iso", requiredTag: "linux", limit: 100)
    library.folders = [rule]
    #expect(TransferLibrary(defaults: store).folders == [rule])
    #expect(rule.conflicts(with: SmartFolder(name: "Second", contains: "iso", limit: 200)))
    let rows = (0..<10000).map { n in
        TorrentSummary(id: String(n), name: "test.ISO", status: .stopped, progress: 0, size: 1,
                       downloadSpeed: 0, uploadSpeed: 0, eta: nil, tags: n.isMultiple(of: 2) ? ["linux"] : [])
    }
    let start = ContinuousClock.now
    let result = rows.filter(rule.matches)
    print("10k filter", ContinuousClock.now - start)
    #expect(result.count == 5000)
}


@Test func recoveryPowerPresets() {
    for profile in PowerProfile.allCases {
        guard let actions = profile.actions else { continue }
        #expect(PowerProfile.current(actions.0, actions.1) == profile)
    }
    #expect(PowerProfile.current(.off, .pause) == .custom)
}

@MainActor @Test func recoveryViews() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    for tool in [LibraryTool.commands, .folders, .history, .verify] {
        let start = ContinuousClock.now
        let host = NSHostingView(rootView: LibraryTools(model: model, tool: tool).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.appearance = NSAppearance(named: tool == .folders || tool == .commands ? .darkAqua : .aqua)
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.width == 590)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        print(tool.rawValue, "first render", ContinuousClock.now - start)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        #expect(data.count > 5000)
        if let dir = ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(tool).png"))
        }
        window.contentView = nil
    }
}

// Sends window events. Run in a separate process so it cannot consume another UI test's click.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_UI_INTERACTION"] == "1"))
func recoveryPaletteInteraction() throws {
    _ = NSApplication.shared
    let model = ListViewModel(completionMonitor: nil)
    model.searchText = "filter"
    let host = NSHostingView(rootView: LibraryTools(model: model, tool: .commands))
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -4000, y: 200))
    window.orderFront(nil)
    defer { window.orderOut(nil); window.contentView = nil }
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    // Hit the fourth row through the AppKit window, without moving the system pointer.
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 96, y: host.bounds.height - 188),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        NSApp.postEvent(event, atStart: false)
    }
    while let event = NSApp.nextEvent(matching: [.leftMouseUp, .leftMouseDown], until: Date().addingTimeInterval(0.04), inMode: .default, dequeue: true) {
        NSApp.sendEvent(event)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    #expect(model.searchText.isEmpty)
}
