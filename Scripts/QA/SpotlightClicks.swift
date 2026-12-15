// SPDX-License-Identifier: GPL-3.0-only
// Run in an isolated AppKit event loop. See RELEASE-3.2.4-QA.md.
import SwiftUI
import AppKit

@main struct SpotlightClicks {
    @MainActor static func main() {
        let app = NSApplication.shared
        Task { @MainActor in
            do {
                try await run()
                print("Spotlight add and remove passed")
                app.stop(nil)
                app.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: true)
            } catch {
                print(error)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor static func run() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        defaults.set(true, forKey: "spotlight.enabled")
        let library = SpotlightLibrary(defaults: defaults) { _ in }
        let host = NSHostingView(rootView: SpotlightButton(root: file.deletingLastPathComponent().path,
            name: suite, size: 1, library: library).frame(width: 100, height: 50))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: 200))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        func click() throws {
            var events: [NSEvent] = []
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = (NSEvent.mouseEvent(with: type, location: NSPoint(x: 50, y: 25),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))!
                events.append(event)
            }
            NSApp.postEvent(events[1], atStart: true)
            window.sendEvent(events[0])
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) {
                window.sendEvent(up)
            }
        }
        for count in [1, 0] {
            try click()
            try await Task.sleep(for: .milliseconds(300))
            print("Spotlight after click", library.entries.count, library.message ?? "OK")
            precondition(library.entries.count == count)
        }
    }
}
