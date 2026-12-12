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
    private var lastDockProgressBucket = -1
    private var lastDownloadingCount = 0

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
        let activeTorrents = torrents.filter { $0.status == .downloading }
        let active = activeTorrents.count
        let totalSize = activeTorrents.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let progress: Double
        if active == 0 {
            progress = 0
        } else if totalSize > 0 {
            let done = activeTorrents.reduce(0.0) { $0 + Double(max(0, $1.size)) * min(1, max(0, $1.progress)) }
            progress = min(1, max(0, done / Double(totalSize)))
        } else {
            progress = min(1, max(0, activeTorrents.reduce(0.0) { $0 + $1.progress } / Double(active)))
        }
        let bucket = active > 0 ? Int((progress * 100).rounded()) : -1
        guard active != lastBadge || bucket != lastDockProgressBucket else { return }
        lastBadge = active
        lastDockProgressBucket = bucket
        let app = NSApplication.shared
        let dockTile = app.dockTile
        dockTile.badgeLabel = active > 0 ? String(active) : nil
        if active > 0 {
            dockTile.contentView = DockProgressIconView(progress: progress)
        } else {
            dockTile.contentView = nil
        }
        dockTile.display()
        writeProbeLog("[polish] dock badge -> \(active) progress=\(bucket)%")
    }

    private func notifyCompletions(_ torrents: [TorrentSummary]) {
        let notifyEnabled = AppSettings.shared.completionNotifications
        let scriptEnabled = AppSettings.shared.runExternalProgramEnabled
        let scriptCommand = AppSettings.shared.externalProgramCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        var anyCompletedThisTick = false

        for torrent in torrents {
            let previous = lastStatuses[torrent.id]
            lastStatuses[torrent.id] = torrent.status
            let wasIncomplete = previous.map { !$0.isDone } ?? false
            let nowComplete = torrent.status.isDone && torrent.progress >= 1
            guard wasIncomplete, nowComplete else { continue }
            anyCompletedThisTick = true
            if notifyEnabled {
                sendCompletion(torrent)
            }
            if scriptEnabled, !scriptCommand.isEmpty {
                Self.runExternalProgram(command: scriptCommand, torrent: torrent)
            }
        }
        let downloadingNow = torrents.count { $0.status == .downloading || $0.status == .queued }
        if anyCompletedThisTick, lastDownloadingCount > 0, downloadingNow == 0 {
            performAllDownloadsCompleteAction()
        }
        lastDownloadingCount = downloadingNow
        // Drop entries for removed torrents.
        if lastStatuses.count > torrents.count + 32 {
            let ids = Set(torrents.map(\.id))
            lastStatuses = lastStatuses.filter { ids.contains($0.key) }
        }
    }

    private func performAllDownloadsCompleteAction() {
        let action = AppSettings.shared.onAllDownloadsComplete
        guard action != .none else { return }
        AppSettings.shared.onAllDownloadsComplete = .none
        switch action {
        case .none:
            break
        case .sleepMac:
            writeProbeLog("[polish] all downloads complete -> sleep Mac")
            Task.detached(priority: .utility) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
                proc.arguments = ["sleepnow"]
                try? proc.run()
            }
        case .quitDrift:
            writeProbeLog("[polish] all downloads complete -> quit Drift")
            NSApp.terminate(nil)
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

private final class DockProgressIconView: NSView {
    private let progress: Double

    init(progress: Double) {
        self.progress = progress
        super.init(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        if let icon = NSApp.applicationIconImage {
            icon.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
        let barHeight: CGFloat = 14
        let insetX: CGFloat = 14
        let barRect = NSRect(x: insetX, y: 12, width: bounds.width - insetX * 2, height: barHeight)
        let trackPath = NSBezierPath(roundedRect: barRect, xRadius: barHeight / 2, yRadius: barHeight / 2)
        NSColor.black.withAlphaComponent(0.72).setFill()
        trackPath.fill()

        NSColor.white.withAlphaComponent(0.28).setStroke()
        trackPath.lineWidth = 1.5
        trackPath.stroke()

        let fillInset: CGFloat = 2.5
        let maxFillWidth = barRect.width - fillInset * 2
        let fillWidth = max(barHeight - fillInset * 2, maxFillWidth * CGFloat(min(1, max(0, progress))))
        let fillRect = NSRect(
            x: barRect.minX + fillInset,
            y: barRect.minY + fillInset,
            width: fillWidth,
            height: barRect.height - fillInset * 2
        )
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: fillRect.height / 2, yRadius: fillRect.height / 2)
        NSColor.systemBlue.setFill()
        fillPath.fill()
    }
}
