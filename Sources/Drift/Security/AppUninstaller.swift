// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import ServiceManagement

/// Completely removes Drift's local app data, preferences, caches, logs, login
/// item registration, and trashes the `.app` bundle on user confirmation.
@MainActor
enum AppUninstaller {
    static func removeIntegrations(_ library: SpotlightLibrary) async -> Bool {
        guard !library.busy else { return false }
        await library.setEnabled(false)
        guard library.message == nil, library.entries.isEmpty else { return false }
        library.setLauncher(false)
        return library.message == nil
    }

    static func performCompleteWipe() async {
        guard await removeIntegrations(.shared) else {
            let alert = NSAlert()
            alert.messageText = "Drift couldn’t finish Spotlight cleanup."
            alert.informativeText = "Uninstall stopped before clearing your data. Check Spotlight and Drift Add in Security settings, then try again."
            alert.runModal()
            return
        }
        try? await SMAppService.mainApp.unregister()
        DriftTelemetry.shared.setUsageEnabled(false)
        DriftTelemetry.shared.setDiagnosticsEnabled(false)
        TunnelService.shared.stopTunnel()
        EmbeddedEngine.shared.terminateNow()

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let bundleID = Bundle.main.bundleIdentifier ?? "com.harshsanket.drift"

        let wipeTargets: [URL] = [
            home.appendingPathComponent("Library/Application Support/Drift", isDirectory: true),
            home.appendingPathComponent("Library/Caches/Drift", isDirectory: true),
            home.appendingPathComponent("Library/Caches/\(bundleID)", isDirectory: true),
            home.appendingPathComponent("Library/Logs/Drift", isDirectory: true),
            home.appendingPathComponent("Library/Saved Application State/\(bundleID).savedState", isDirectory: true),
        ]
        for url in wipeTargets {
            try? fm.removeItem(at: url)
        }

        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        UserDefaults.standard.synchronize()

        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            try? fm.trashItem(at: bundleURL, resultingItemURL: nil)
        }

        exit(0)
    }
}
