// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import Observation
@preconcurrency import UserNotifications

/// A10 polish: dock badge with the active-download count and completion
/// notifications when a torrent flips into a done state while the app runs.
@MainActor
@Observable
final class CompletionMonitor: NSObject, UNUserNotificationCenterDelegate {
    static let shared = CompletionMonitor()

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var lastAuthorizationError: String?

    private var lastStatuses: [String: TorrentStatus] = [:]
    private var notifiedIDs: Set<String> = []
    private var lastBadge = -1
    private var lastDockProgressBucket = -1
    private var lastDownloadingCount = 0
    private var installed = false
    private var missing = Set<String>()

    private static var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    func install() {
        guard Self.isAppBundle, !installed else { return }
        installed = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(MacAlerts.categories)
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        guard Self.isAppBundle else { return }
        Task { @MainActor [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            self?.authorizationStatus = settings.authorizationStatus
        }
    }

    func requestPermission() {
        guard Self.isAppBundle else { return }
        install()
        Task { @MainActor [weak self] in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                    options: [.alert, .sound]
                )
                self?.lastAuthorizationError = nil
                self?.refreshAuthorizationStatus()
                writeProbeLog("[polish] notification permission granted=\(granted)")
            } catch {
                self?.lastAuthorizationError = error.localizedDescription
                self?.refreshAuthorizationStatus()
                writeProbeLog("[polish] notification permission err=\(error.localizedDescription)")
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

    static func isTransitionToComplete(previous: TorrentStatus?, current: TorrentSummary) -> Bool {
        let wasIncomplete = previous.map { !$0.isDone } ?? false
        let nowComplete = (current.status == .seeding || current.status == .completed)
            || (current.status.isDone && current.progress >= 1)
        return wasIncomplete && nowComplete
    }

    private func notifyCompletions(_ torrents: [TorrentSummary]) {
        let notifyEnabled = AppSettings.shared.completionNotifications
        let scriptEnabled = AppSettings.shared.runExternalProgramEnabled
        let scriptCommand = AppSettings.shared.externalProgramCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        var anyCompletedThisTick = false

        for torrent in torrents {
            let previous = lastStatuses[torrent.id]
            lastStatuses[torrent.id] = torrent.status
            if torrent.driveMissing {
                if missing.insert(torrent.id).inserted && notifyEnabled {
                    MacAlerts.post("Download drive disconnected", category: "drift.drive", id: torrent.id)
                }
            } else {
                missing.remove(torrent.id)
                if notifyEnabled && torrent.status == .error && previous != nil && previous != .error {
                    MacAlerts.post("Torrent needs attention", category: "drift.failed", id: torrent.id)
                }
            }
            if torrent.progress < 1 && !torrent.status.isDone {
                notifiedIDs.remove(torrent.id)
            }
            guard Self.isTransitionToComplete(previous: previous, current: torrent),
                  !notifiedIDs.contains(torrent.id) else { continue }
            notifiedIDs.insert(torrent.id)
            TransferLibrary.shared.record(torrent.name)
            if UserDefaults.standard.bool(forKey: "mac.finderTags"), let target = MacInput.target(torrent) {
                let tags = torrent.tags + [torrent.category].compactMap { $0 }
                Task.detached(priority: .utility) {
                    do { try FinderOutput.merge(tags, at: target) }
                    catch { await MainActor.run { MacIntegration.shared.model?.commandError = "Couldn’t apply Finder tags." } }
                }
            }
            anyCompletedThisTick = true
            let sched = TorrentScheduleStore.shared.schedule(for: torrent.id)
            let tag = AppSettings.shared.notificationTag.trimmingCharacters(in:.whitespacesAndNewlines)
            if (notifyEnabled && (tag.isEmpty || torrent.tags.contains(tag))) || (sched.enabled && sched.notifyOnCompletion) {
                sendCompletion(id: torrent.id, name: torrent.name)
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
            missing.formIntersection(ids)
            notifiedIDs = notifiedIDs.intersection(ids)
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

    func sendCompletion(id torrentID: String, name torrentName: String) {
        guard SpeedSettings.shared.focus != .quiet else { return }
        guard Self.isAppBundle else { return }
        install()
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            self?.authorizationStatus = settings.authorizationStatus
            switch settings.authorizationStatus {
            case .notDetermined:
                do {
                    let granted = try await center.requestAuthorization(options: [.alert, .sound])
                    self?.lastAuthorizationError = nil
                    self?.refreshAuthorizationStatus()
                    if granted {
                        await Self.enqueueCompletionNotification(id: torrentID, name: torrentName)
                    } else {
                        writeProbeLog("[polish] notification auth declined")
                    }
                } catch {
                    self?.lastAuthorizationError = error.localizedDescription
                    self?.refreshAuthorizationStatus()
                    writeProbeLog("[polish] notification auth failed \(error.localizedDescription)")
                }
            case .authorized, .provisional, .ephemeral:
                await Self.enqueueCompletionNotification(id: torrentID, name: torrentName)
            case .denied:
                writeProbeLog("[polish] notification skipped (denied in macOS Settings)")
            @unknown default:
                break
            }
        }
        writeProbeLog("[polish] completion notify \(torrentName)")
    }

    private nonisolated static func enqueueCompletionNotification(id: String, name: String) async {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = "drift.done"
        content.userInfo = ["torrent": id]
        content.title = "Download complete"
        content.body = name
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "drift.completion.\(id).\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            await MainActor.run { writeProbeLog("[polish] completion notification accepted") }
        } catch {
            await MainActor.run {
                writeProbeLog("[polish] notification failed \(error.localizedDescription)")
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let notification = response.notification.request
        let action = response.actionIdentifier
        let id = notification.content.userInfo["torrent"] as? String
        let start = (notification.content.userInfo["start"] as? Double).map(Date.init(timeIntervalSince1970:))
        await MacAlerts.respond(action, id: id, category: notification.content.categoryIdentifier, start: start)
    }

    func showCompletion(id: String?) {
        writeProbeLog("[polish] completion action received")
        if let id, let file = DownloadCenter.shared.downloads.first(where: { "direct:" + $0.id == id }) {
            LibraryActions.reveal(file)
            writeProbeLog("[polish] direct download Finder action")
            return
        }
        if let id, let row = EngineHolder.shared.current?.loadTorrents().first(where: { $0.id == id }) {
            LibraryActions.reveal(row)
            writeProbeLog("[polish] torrent Finder action")
            return
        }
        writeProbeLog("[polish] completion target unavailable")
        NSApp.activate(ignoringOtherApps: true)
        WindowOpener.openMain?()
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
