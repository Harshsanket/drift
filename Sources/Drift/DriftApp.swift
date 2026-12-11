// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

@main
struct DriftApp: App {
    @NSApplicationDelegateAdaptor(DriftAppDelegate.self) private var appDelegate
    @State private var model: ListViewModel

    init() {
        Self.cleanupLegacyServerMode()
        let model = ListViewModel()
        _model = State(initialValue: model)
        appDelegate.model = model
        StatusItemController.shared.install(model: model)
        Task { await model.connectEngine() }
        // The embedded engine is a child process; stop it explicitly on the
        // normal quit path (its own watchdog reaps it after a crash).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            EmbeddedEngine.shared.terminateNow()
        }
        // Supply-chain self-check: when a release manifest is embedded,
        // verify the bundle at launch. Dev builds (no manifest) report
        // `manifestMissing` without raising a fuss.
        let integrity = IntegrityChecker.verifyRunningBundle()
        switch integrity {
        case .verified:
            writeProbeLog("[integrity] bundle verified at launch")
        case .manifestMissing:
            writeProbeLog("[integrity] no release manifest (dev build)")
        case .signatureMissing:
            writeProbeLog("[integrity] manifest present but signature missing")
        case .tampered(let detail):
            writeProbeLog("[integrity] TAMPERED: \(detail)")
        case .unavailable(let reason):
            writeProbeLog("[integrity] verification unavailable: \(reason)")
        }
        TunnelService.shared.refresh()
        UpdateService.shared.start()
    }

    var body: some Scene {
        Window("Drift", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 1100, height: 700)
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.presented)
        .commands { DriftCommands(model: model) }

        Window("Settings", id: "settings") {
            SettingsView(model: model)
        }
        .defaultSize(width: 700, height: 700)
        .windowResizability(.contentMinSize)

        Window("Downloads", id: "downloads") {
            DownloadCenterView()
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 470, height: 400)
    }
    /// One-time removal of the deleted qBittorrent-server mode's stored
    /// credentials and defaults. Embedded search and tunnel secrets stay.
    private static func cleanupLegacyServerMode() {
        let defaults = UserDefaults.standard
        for key in [
            "connection.baseUrl", "connection.username", "connection.lastVersion",
            "engine.mode", "rss.sidebarEnabled"
        ] {
            defaults.removeObject(forKey: key)
        }
        // Delete the old qBittorrent password only once, off the launch path:
        // a legacy-keychain ACL prompt must never freeze the first window.
        let cleanupKey = "legacy.qbCredentialCleanupDone"
        if !defaults.bool(forKey: cleanupKey) {
            defaults.set(true, forKey: cleanupKey)
            Task.detached(priority: .utility) {
                Keychain.deletePassword(account: "password")
            }
        }
    }

}

private struct DriftCommands: Commands {
    let model: ListViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Add Torrent…") {
                openWindow(id: "main")
                model.showAddSheet = true
            }
            .keyboardShortcut("o")
            .disabled(!model.isConnected)

            Button("Create Torrent…") {
                openWindow(id: "main")
                model.showTorrentCreatorSheet = true
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(!model.isConnected)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: "settings") }
                .keyboardShortcut(",")
        }
        CommandGroup(after: .windowArrangement) {
            Button("Downloads…") { openWindow(id: "downloads") }
                .keyboardShortcut("d")
        }
    }
}

@MainActor
final class DriftAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: ListViewModel?

    private var shuttingDown = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !shuttingDown else { return .terminateLater }
        if AppSettings.shared.confirmExitWhenActive,
           let model,
           model.torrents.contains(where: { $0.status == .downloading || $0.status == .seeding }) {
            let alert = NSAlert()
            alert.messageText = "Quit Drift?"
            alert.informativeText = "Torrents are currently transferring. Quitting will pause active downloads and uploads."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        // Sparkle can launch the replacement as soon as this process exits.
        // Finish saving engine state before allowing macOS to quit the app.
        shuttingDown = true
        Task { @MainActor in
            await EmbeddedEngine.shared.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
