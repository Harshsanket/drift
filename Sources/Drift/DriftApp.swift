// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

@main
struct DriftApp: App {
    @State private var model: ListViewModel

    init() {
        Self.cleanupLegacyServerMode()
        let model = ListViewModel()
        _model = State(initialValue: model)
        StatusItemController.shared.install(model: model)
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
        // GitHub launch check, gated by the About-card toggle: prompts are
        // always user-decided (Download and Update / Later), never silent.
        Task { @MainActor in
            await UpdateChecker.shared.checkOnLaunch()
        }
    }

    var body: some Scene {
        Window("Drift", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 1100, height: 700)
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.presented)

        Window("Settings", id: "settings") {
            SettingsView(model: model)
        }
        .defaultSize(width: 520, height: 460)
        .windowResizability(.contentSize)

        Window("Downloads", id: "downloads") {
            DownloadCenterView()
        }
        .windowResizability(.contentSize)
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
