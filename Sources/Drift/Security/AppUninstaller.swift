// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import ServiceManagement

/// Completely removes Drift's local app data, preferences, caches, logs, login
/// item registration, and trashes the `.app` bundle on user confirmation.
@MainActor
enum AppUninstaller {
    static func performCompleteWipe() {
        try? SMAppService.mainApp.unregister()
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
