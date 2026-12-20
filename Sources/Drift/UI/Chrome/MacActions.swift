// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

extension DriftAppDelegate {
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let model else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ selector: Selector, _ enabled: Bool = true) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
            return item
        }
        _ = add("Add Download…", #selector(dockAdd))
        _ = add("Download from Clipboard", #selector(dockClipboard))
        _ = add("Open Downloads Folder", #selector(dockFolder))
        menu.addItem(.separator())
        let files = DownloadCenter.shared.downloads
        let active = files.filter { $0.status == .running || $0.status == .probing }
        let count = active.count + model.torrents.count { $0.status == .downloading }
        let rate = model.globalDownloadSpeed + Int64(active.reduce(0.0) { $0 + $1.liveSpeedBps })
        menu.addItem(withTitle: "\(count) active · ↓ \(DesignSystem.Format.speed(rate))  ↑ \(DesignSystem.Format.speed(model.globalUploadSpeed))", action: nil, keyEquivalent: "").isEnabled = false
        _ = add("Pause All", #selector(dockPause), model.canPauseAll || !active.isEmpty)
        _ = add("Resume All", #selector(dockResume), !PowerManagementManager.shared.isPowerPaused && (model.canResumeAll || files.contains { $0.status == .paused }))
        add("Alternative Speed Limits", #selector(dockAlt), SpeedSettings.shared.loaded).state = SpeedSettings.shared.alternativeEnabled ? .on : .off
        return menu
    }
    @objc private func dockAdd() { NSApp.activate(ignoringOtherApps: true); WindowOpener.openQuickAdd?() }
    @objc private func dockFolder() {
        let folder = MacIntegration.destination
        guard FileGateway.canOpenDirectory(forDisplay: folder) else {
            WindowOpener.openMain?()
            model?.commandError = "The download folder is unavailable."
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: folder))
    }
    @objc private func dockAlt() { model?.toggleAlternativeSpeed() }
    @objc private func dockClipboard() { runDock(.download(nil)) }
    @objc private func dockPause() { runDock(.pause) }
    @objc private func dockResume() { runDock(.resume) }
    private func runDock(_ command: DriftCommand) {
        Task {
            do { _ = try await command.run() }
            catch { WindowOpener.openMain?(); model?.commandError = error.localizedDescription }
        }
    }
}

enum FinderOutput {
    static func available(_ url: URL) -> Bool {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey,.isRegularFileKey,.isDirectoryKey]) else { return false }
        return values.isSymbolicLink == false && (values.isRegularFile == true || values.isDirectory == true)
    }
    static func merge(_ tags: [String], at file: URL) throws {
        guard !tags.isEmpty, available(file) else { return }
        let current = try file.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        let additions = Set(tags.filter { !$0.isEmpty && !$0.contains("\n") }).subtracting(current)
        guard !additions.isEmpty else { return }
        var url = file
        var changes = URLResourceValues()
        changes.tagNames = current + additions.sorted()
        try url.setResourceValues(changes)
    }
}

extension View {
    @ViewBuilder func exportCompleted(_ url: URL?) -> some View {
        if let url {
            onDrag {
                guard FinderOutput.available(url) else { return NSItemProvider() }
                return NSItemProvider(object: url as NSURL)
            }
        } else { self }
    }
}

extension MacAlerts {
    static var categories: Set<UNNotificationCategory> {
        func category(_ id: String, _ choices: [(String,String)]) -> UNNotificationCategory {
            UNNotificationCategory(identifier: "drift." + id, actions: choices.map {
                UNNotificationAction(identifier: "drift." + $0.0, title: $0.1, options: [.foreground])
            }, intentIdentifiers: [])
        }
        return [
            category("done",[("reveal","Show in Finder"),("open","Open")]),
            category("failed",[("retry","Retry"),("view","View Details")]),
            category("space",[("stop","Pause"),("location","Change Destination…")]),
            category("directSpace",[("destination","Change Destination…"),("view","View Downloads")]),
            category("drive",[("relink","Relink Folder…"),("view","View Details")]),
            category("schedule",[("stop","Skip This Start"),("start","Start Now")]),
            category("duplicate",[("view","Show Existing")]),
            category("added",[("view","Show Downloads")])
        ]
    }

    static func respond(_ action: String, id: String?, category: String, start: Date?) async {
        guard action != UNNotificationDismissActionIdentifier, let model = MacIntegration.shared.model else { return }
        for _ in 0..<80 where !model.isConnected { try? await Task.sleep(for: .milliseconds(100)) }
        if category == "drift.done" && action != "drift.open" {
            CompletionMonitor.shared.showCompletion(id: id)
            return
        }
        guard let id, !id.isEmpty else { WindowOpener.openMain?(); return }
        let file = DownloadCenter.shared.downloads.first { "direct:" + $0.id == id }
        let row = model.torrents.first { $0.id == id }
        guard file != nil || row != nil else { WindowOpener.openMain?(); return }
        if category == "drift.schedule", action == "drift.stop" || action == "drift.start" {
            guard let start, action == "drift.stop" || !PowerManagementManager.shared.isPowerPaused,
                  TorrentScheduleStore.shared.consumeReminder(id: id, start: start) else { return }
            if action == "drift.stop" { return }
        }
        switch action {
        case "drift.open":
            let url = file.flatMap { $0.status == .done ? URL(fileURLWithPath: $0.destination).appendingPathComponent($0.fileName) : nil } ?? row.flatMap(MacInput.target)
            if let url, FinderOutput.available(url), let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
               [.image,.movie,.audio,.pdf,.plainText].contains(where: { type.conforms(to: $0) }) {
                NSWorkspace.shared.open(url)
            } else { CompletionMonitor.shared.showCompletion(id: id) }
        case "drift.stop":
            if let file {
                if file.status == .running || file.status == .probing { file.pause() }
            } else { model.stopTorrents([id]) }
        case "drift.retry", "drift.start":
            guard !PowerManagementManager.shared.isPowerPaused else { return }
            if let file { file.start() } else { model.startTorrents([id]) }
        case "drift.destination":
            guard let file, file.status == .paused || file.status == .failed else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "Restart Here"
            panel.message = "Start a new download in another folder. The previous partial file stays paused."
            if panel.runModal() == .OK, let folder = panel.url, folder.path != file.destination {
                DownloadCenter.shared.startDirectDownload(url: file.url, destinationFolder: folder.path)
                WindowOpener.openDownloads?()
            }
        case "drift.location":
            model.selectedIDs = [id]
            WindowOpener.openMain?()
            model.requestSetLocation([id])
        case "drift.relink":
            if let row, row.driveMissing { model.relink(row) }
        default:
            if file != nil { WindowOpener.openDownloads?() }
            else { model.showTransfer(id) }
        }
    }
}

extension ListViewModel {
    func showTransfer(_ id: String) {
        clearTorrentFilters()
        showStatsPane = false
        showRSSPane = false
        showSearchPane = false
        selectedIDs = [id]
        WindowOpener.openMain?()
    }
}
