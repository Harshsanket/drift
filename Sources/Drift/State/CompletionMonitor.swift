// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import UserNotifications
import AppKit

/// A10 polish: dock badge with the active-download count and completion
/// notifications when a torrent flips into a done state while the app runs.
@MainActor
final class CompletionMonitor {
    static let shared = CompletionMonitor()

    private var lastStatuses: [String: TorrentStatus] = [:]
    private var lastBadge = -1

    func requestPermission() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]
        ) { granted, _ in
            Task { @MainActor in
                writeProbeLog("[polish] notification permission granted=\(granted)")
            }
        }
    }

    func observe(torrents: [TorrentSummary]) {
        updateBadge(torrents)
        notifyCompletions(torrents)
    }

    private func updateBadge(_ torrents: [TorrentSummary]) {
        let active = torrents.count { $0.status == .downloading }
        guard active != lastBadge else { return }
        lastBadge = active
        let app = NSApplication.shared
        guard let dockTile = app.dockTile as NSDockTile? else { return }
        dockTile.badgeLabel = active > 0 ? String(active) : nil
        writeProbeLog("[polish] dock badge -> \(active)")
    }

    private func notifyCompletions(_ torrents: [TorrentSummary]) {
        let notifyEnabled = AppSettings.shared.completionNotifications
        let scriptEnabled = AppSettings.shared.runExternalProgramEnabled
        let scriptCommand = AppSettings.shared.externalProgramCommand.trimmingCharacters(in: .whitespacesAndNewlines)

        for torrent in torrents {
            let previous = lastStatuses[torrent.id]
            lastStatuses[torrent.id] = torrent.status
            let wasIncomplete = previous.map { !$0.isDone } ?? false
            let nowComplete = torrent.status.isDone && torrent.progress >= 1
            guard wasIncomplete, nowComplete else { continue }
            if notifyEnabled {
                sendCompletion(torrent)
            }
            if scriptEnabled, !scriptCommand.isEmpty {
                Self.runExternalProgram(command: scriptCommand, torrent: torrent)
            }
        }
        // Drop entries for removed torrents.
        if lastStatuses.count > torrents.count + 32 {
            let ids = Set(torrents.map(\.id))
            lastStatuses = lastStatuses.filter { ids.contains($0.key) }
        }
    }

    static func expandCommand(_ template: String, torrent: TorrentSummary) -> String {
        let contentPath = (torrent.savePath as NSString).appendingPathComponent(torrent.name)
        let shellEscape: (String) -> String = { raw in
            "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return template
            .replacingOccurrences(of: "%N", with: shellEscape(torrent.name))
            .replacingOccurrences(of: "%F", with: shellEscape(contentPath))
            .replacingOccurrences(of: "%R", with: shellEscape(torrent.savePath))
            .replacingOccurrences(of: "%D", with: shellEscape(torrent.savePath))
            .replacingOccurrences(of: "%L", with: shellEscape(torrent.category ?? ""))
            .replacingOccurrences(of: "%G", with: shellEscape(torrent.tags.joined(separator: ",")))
            .replacingOccurrences(of: "%I", with: shellEscape(torrent.id))
            .replacingOccurrences(of: "%Z", with: String(torrent.size))
    }

    private static func runExternalProgram(command: String, torrent: TorrentSummary) {
        let expanded = expandCommand(command, torrent: torrent)
        writeProbeLog("[polish] running completion program for \(torrent.name)")
        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", expanded]
            try? proc.run()
        }
    }

    private func sendCompletion(_ torrent: TorrentSummary) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = "Download complete"
        content.body = torrent.name
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "drift.completion.\(torrent.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                writeProbeLog("[polish] notification failed \(error.localizedDescription)")
            }
        }
        writeProbeLog("[polish] completion notify \(torrent.name)")
    }
}
