// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Stashes SwiftUI `openWindow` actions for use from AppKit menu targets.
/// Both actions are captured as soon as their window's view mounts; the
/// windows are auto-presented/restored at launch, so the actions are set
/// before the menu is ever used.
@MainActor
enum WindowOpener {
    static var openMain: (() -> Void)?
    static var openSettings: (() -> Void)?
    static var openDownloads: (() -> Void)?
    static var openQuickAdd: (() -> Void)?
}

extension Notification.Name {
    /// Posted by `ListViewModel.refresh()` with the model as `object`.
    static let driftRefreshed = Notification.Name("drift.refreshed")
    /// Posted by `AppSettings.showMenuBarItem.didSet`.
    static let driftMenuBarSettingChanged = Notification.Name("drift.menuBarSettingChanged")
}

/// AppKit `NSStatusItem` replacement for `MenuBarExtra`.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    static let shared = StatusItemController()

    private var statusItem: NSStatusItem?
    private(set) var menu = NSMenu()
    private weak var model: ListViewModel?
    private var installed = false
    private var observingNotifications = false
    private var hiddenLogged = false
    private var isMenuOpen = false
    private var needsRebuildAfterClose = false
    private var statsItem: NSMenuItem?
    private var torrentItems: [String: (item: NSMenuItem, pause: NSMenuItem, stop: NSMenuItem, resume: NSMenuItem)] = [:]
    private var displayedTorrentIDs: [String] = []
    private var pauseAllItem: NSMenuItem?
    private var resumeAllItem: NSMenuItem?
    private var tunnelItem: NSMenuItem?

    /// Actual menu-bar visibility: app setting AND system toggle.
    var isItemVisible: Bool { statusItem?.isVisible ?? false }

    func install(model: ListViewModel) {
        guard !installed else { return }
        installed = true
        self.model = model

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Self.menuBarAppIcon()
            button.imagePosition = .imageOnly
            button.title = ""
            button.setAccessibilityLabel("Drift")

            let dropView = StatusBarDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onDrop = { [weak self] source in
                Task { @MainActor in
                    NSApp.activate(ignoringOtherApps: true)
                    self?.model?.handleOSHandoff(source)
                    if let openQuickAdd = WindowOpener.openQuickAdd {
                        openQuickAdd()
                    } else {
                        WindowOpener.openMain?()
                    }
                }
            }
            button.addSubview(dropView)
        }

        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item

        observeNotifications()
        applyVisibility()
        rebuildMenu()
    }

    func bindModel(_ model: ListViewModel) {
        self.model = model
        menu.autoenablesItems = false
        menu.delegate = self
        observeNotifications()
        rebuildMenu()
    }

    private func observeNotifications() {
        guard !observingNotifications else { return }
        observingNotifications = true
        NotificationCenter.default.addObserver(
            forName: .driftRefreshed, object: nil, queue: .main
        ) { [weak self] note in
            let refreshedModel = note.object as? ListViewModel
            Task { @MainActor in
                guard let self else { return }
                if self.model == nil, let refreshedModel {
                    self.model = refreshedModel
                }
                guard refreshedModel == nil || refreshedModel === self.model else { return }
                self.update()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .driftMenuBarSettingChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyVisibility() }
        }
        NotificationCenter.default.addObserver(
            forName: .driftShortcutsChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildMenuIfClosed() }
        }
        NotificationCenter.default.addObserver(
            forName: .driftTunnelStateChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
    }

    private static func menuBarAppIcon() -> NSImage? {
        if let template = Bundle.main.image(forResource: "MenuBarIcon") {
            template.size = NSSize(width: 28, height: 18)
            template.isTemplate = true
            return template
        }
        let base = SettingsView.appIcon ?? NSApp.applicationIconImage
        guard let copy = base?.copy() as? NSImage else {
            return NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Drift")
        }
        copy.size = NSSize(width: 18, height: 18)
        copy.isTemplate = false
        return copy
    }

    private func applyVisibility() {
        guard let statusItem else { return }
        let shouldShow: Bool
        switch AppSettings.shared.menuBarBehavior {
        case .always:
            shouldShow = true
        case .whenInBackground:
            shouldShow = AppSettings.shared.runInBackground && !(model?.windowVisible ?? true)
        case .never:
            shouldShow = false
        }
        guard statusItem.isVisible != shouldShow else { return }
        statusItem.isVisible = shouldShow
        if !hiddenLogged && !shouldShow {
            hiddenLogged = true
            writeProbeLog("[menubar] item hidden")
        } else if shouldShow {
            hiddenLogged = false
            writeProbeLog("[menubar] item shown")
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu, !isMenuOpen else { return }
        rebuildMenu()
        Task { @MainActor [weak self] in
            _ = await TunnelService.shared.checkPrerequisites()
            self?.update()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = false
        if needsRebuildAfterClose {
            needsRebuildAfterClose = false
            rebuildMenu()
        }
    }

    private func rebuildMenuIfClosed() {
        if isMenuOpen {
            needsRebuildAfterClose = true
        } else {
            rebuildMenu()
        }
    }

    private func update() {
        if let statusItem, let model {
            let down = DesignSystem.Format.speed(model.globalDownloadSpeed)
            let up = DesignSystem.Format.speed(model.globalUploadSpeed)
            statusItem.button?.setAccessibilityLabel("Drift. Download \(down). Upload \(up).")
        }
        if isMenuOpen {
            updateOpenMenuInPlace()
        } else {
            rebuildMenu()
        }
    }

    private func downloadingTorrents() -> [TorrentSummary] {
        (model?.torrents ?? [])
            .filter { $0.progress < 1.0 && $0.status != .completed && $0.status != .seeding }
            .sorted { lhs, rhs in
                if lhs.status == .downloading, rhs.status != .downloading { return true }
                if lhs.status != .downloading, rhs.status == .downloading { return false }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    private static func torrentTitle(_ torrent: TorrentSummary) -> String {
        let shortName = Self.shortName(torrent.name)
        let pct = Int((torrent.progress * 100).rounded())
        let suffix = torrent.status == .stopped ? "Paused · \(pct)%" : "\(pct)%"
        return "\(shortName) (\(suffix))"
    }

    static func tunnelMenuPresentation(
        isConfigured: Bool,
        phase: TunnelService.Phase,
        isStarting: Bool
    ) -> (title: String, state: NSControl.StateValue) {
        if !isConfigured && phase != .up {
            return ("Tunnel: Setup Required", .off)
        }
        switch phase {
        case .up:
            return ("Tunnel: On", .on)
        case .starting:
            return ("Tunnel: Starting…", .mixed)
        case .disabled, .needsElevation, .down:
            return isStarting ? ("Tunnel: Starting…", .mixed) : ("Tunnel: Off", .off)
        }
    }

    private func applyTunnelMenuState(to item: NSMenuItem) {
        let tunnel = TunnelService.shared
        let presentation = Self.tunnelMenuPresentation(
            isConfigured: tunnel.isConfigured,
            phase: tunnel.phase,
            isStarting: tunnel.isStarting
        )
        item.title = presentation.title
        item.state = presentation.state
    }

    private func updateOpenMenuInPlace() {
        let down = model.map { DesignSystem.Format.speed($0.globalDownloadSpeed) } ?? DesignSystem.Format.speed(0)
        let up = model.map { DesignSystem.Format.speed($0.globalUploadSpeed) } ?? DesignSystem.Format.speed(0)
        statsItem?.title = "↓ \(down)   ↑ \(up)"

        let downloading = downloadingTorrents()
        if downloading.map(\.id) != displayedTorrentIDs {
            needsRebuildAfterClose = true
        }
        for torrent in downloading {
            guard let entry = torrentItems[torrent.id] else { continue }
            entry.item.title = Self.torrentTitle(torrent)
            entry.pause.isEnabled = torrent.status != .stopped && torrent.status != .error
            entry.stop.isEnabled = torrent.status != .stopped
            entry.resume.isEnabled = torrent.status == .stopped || torrent.status == .error
        }

        pauseAllItem?.isEnabled = model?.canPauseAll ?? false
        resumeAllItem?.isEnabled = model?.canResumeAll ?? false
        if let tunnelItem {
            applyTunnelMenuState(to: tunnelItem)
        }
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        torrentItems.removeAll()
        needsRebuildAfterClose = false

        let down = model.map { DesignSystem.Format.speed($0.globalDownloadSpeed) } ?? DesignSystem.Format.speed(0)
        let up = model.map { DesignSystem.Format.speed($0.globalUploadSpeed) } ?? DesignSystem.Format.speed(0)
        let statsItem = NSMenuItem(title: "↓ \(down)   ↑ \(up)", action: nil, keyEquivalent: "")
        statsItem.isEnabled = false
        self.statsItem = statsItem
        menu.addItem(statsItem)
        menu.addItem(.separator())

        let downloading = downloadingTorrents()
        displayedTorrentIDs = downloading.map(\.id)

        if downloading.isEmpty {
            let emptyItem = NSMenuItem(title: "No downloading files", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for torrent in downloading {
                let fileItem = NSMenuItem(title: Self.torrentTitle(torrent), action: nil, keyEquivalent: "")

                let sub = NSMenu()
                sub.autoenablesItems = false

                let pause = NSMenuItem(title: "Pause", action: #selector(pauseTorrentAction(_:)), keyEquivalent: "")
                pause.target = self
                pause.representedObject = torrent.id
                pause.isEnabled = torrent.status != .stopped && torrent.status != .error

                let stop = NSMenuItem(title: "Stop", action: #selector(stopTorrentAction(_:)), keyEquivalent: "")
                stop.target = self
                stop.representedObject = torrent.id
                stop.isEnabled = torrent.status != .stopped

                let resume = NSMenuItem(title: "Resume", action: #selector(resumeTorrentAction(_:)), keyEquivalent: "")
                resume.target = self
                resume.representedObject = torrent.id
                resume.isEnabled = torrent.status == .stopped || torrent.status == .error

                sub.addItem(pause)
                sub.addItem(stop)
                sub.addItem(resume)
                fileItem.submenu = sub
                torrentItems[torrent.id] = (item: fileItem, pause: pause, stop: stop, resume: resume)
                menu.addItem(fileItem)
            }
        }

        menu.addItem(.separator())

        let pauseAll = makeActionItem("Pause All", action: #selector(pauseAllAction), shortcut: .pauseAll)
        pauseAll.isEnabled = model?.canPauseAll ?? false
        self.pauseAllItem = pauseAll
        menu.addItem(pauseAll)

        let resumeAll = makeActionItem("Resume All", action: #selector(resumeAllAction), shortcut: .resumeAll)
        resumeAll.isEnabled = model?.canResumeAll ?? false
        self.resumeAllItem = resumeAll
        menu.addItem(resumeAll)

        menu.addItem(.separator())

        menu.addItem(makeActionItem("Open Drift", action: #selector(openMainAction), shortcut: .openDrift))

        let tunnelItem = makeActionItem(
            "Tunnel: Off",
            action: #selector(toggleTunnelAction),
            shortcut: .toggleTunnel
        )
        applyTunnelMenuState(to: tunnelItem)
        self.tunnelItem = tunnelItem
        menu.addItem(tunnelItem)

        menu.addItem(makeActionItem("Settings…", action: #selector(openSettingsAction), shortcut: .openSettings))

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Drift", action: #selector(quitAction), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func makeActionItem(_ title: String, action: Selector, shortcut: ShortcutAction) -> NSMenuItem {
        let binding = ShortcutSettings.shared.binding(for: shortcut)
        let item = NSMenuItem(
            title: title,
            action: action,
            keyEquivalent: binding?.key ?? ""
        )
        if let binding {
            item.keyEquivalentModifierMask = binding.cocoaModifiers
        }
        item.target = self
        return item
    }

    private static func shortName(_ name: String, limit: Int = 26) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }

    @objc private func pauseTorrentAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model?.stopTorrents([id])
    }

    @objc private func stopTorrentAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model?.stopTorrents([id])
    }

    @objc private func resumeTorrentAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model?.startTorrents([id])
    }

    @objc private func openMainAction() {
        NSApp.activate(ignoringOtherApps: true)
        if let action = WindowOpener.openMain {
            action()
        } else {
            writeProbeLog("[menubar] main action unavailable")
        }
    }

    @objc private func toggleTunnelAction() {
        let tunnel = TunnelService.shared
        if !tunnel.isConfigured && tunnel.phase != .up {
            NSApp.activate(ignoringOtherApps: true)
            model?.tunnelSettingsRequest += 1
            WindowOpener.openSettings?()
            return
        }
        Task { @MainActor [weak self] in
            await tunnel.toggleFromUserAction {
                NSApp.activate(ignoringOtherApps: true)
                self?.model?.tunnelSettingsRequest += 1
                WindowOpener.openSettings?()
            }
            self?.update()
        }
    }

    @objc private func openSettingsAction() {
        NSApp.activate(ignoringOtherApps: true)
        if let action = WindowOpener.openSettings {
            action()
        } else if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            writeProbeLog("[menubar] settings action unavailable")
        }
    }

    @objc private func pauseAllAction() {
        model?.pauseAll()
    }

    @objc private func resumeAllAction() {
        model?.resumeAll()
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}

private final class StatusBarDropView: NSView {
    var onDrop: ((AddSource) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, .URL, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        (superview as? NSControl)?.mouseDown(with: event) ?? super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        (superview as? NSControl)?.rightMouseDown(with: event) ?? super.rightMouseDown(with: event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        extractSource(from: sender.draggingPasteboard) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let source = extractSource(from: sender.draggingPasteboard) else { return false }
        onDrop?(source)
        return true
    }

    private func extractSource(from pasteboard: NSPasteboard) -> AddSource? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] {
            for url in urls {
                if let handoff = ContentView.handoff(for: url) {
                    return handoff
                }
            }
        }
        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: text),
           let handoff = ContentView.handoff(for: url) {
            return handoff
        }
        return nil
    }
}
