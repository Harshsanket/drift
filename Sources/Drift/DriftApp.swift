// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

@main
struct DriftApp: App {
    @NSApplicationDelegateAdaptor(DriftAppDelegate.self) private var appDelegate
    @State private var model: ListViewModel

    init() {
        CompletionMonitor.shared.install()
        LaunchPresentation.shared.presentOnLaunch()
        DriftTelemetry.shared.start()
        if LaunchPresentation.shared.didUpdate {
            DriftTelemetry.shared.diagnostic("update_installed", failure: false)
        }
        let model = ListViewModel()
        _model = State(initialValue: model)
        appDelegate.model = model
        MacIntegration.shared.install(model)
        StatusItemController.shared.install(model: model)
        GlobalHotkeyManager.shared.install(model: model)
        Task { await model.connectEngine() }
        // The embedded engine is a child process; stop it explicitly on the
        // normal quit path (its own watchdog reaps it after a crash).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                DriftTelemetry.shared.markCleanExit()
                PowerManagementManager.shared.shutdown()
            }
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
        VPNProtection.shared.start()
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

        Window("Add Torrent", id: "quick-add") {
            QuickAddHost(model: model)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 520, height: 420)
    }
}

private struct QuickAddHost: View {
    @Bindable var model: ListViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        AddTorrentSheet(model: model, closesOnComplete: true)
            .preferredColorScheme(AppSettings.shared.appearance.colorScheme)
            .onAppear {
                WindowOpener.openQuickAdd = { openWindow(id: "quick-add") }
            }
    }
}

private struct DriftCommands: Commands {
    let model: ListViewModel
    @Bindable private var shortcuts = ShortcutSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Command Palette…") {
                WindowOpener.openMain?()
                model.libraryTool = .commands
            }.keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Add Torrent…") {
                if let openQuickAdd = WindowOpener.openQuickAdd {
                    openQuickAdd()
                } else {
                    openWindow(id: "quick-add")
                }
            }
            .applyShortcut(shortcuts.binding(for: .addTorrent))
            .disabled(!model.isConnected)

            Button("Create Torrent…") {
                openWindow(id: "main")
                model.showTorrentCreatorSheet = true
            }
            .applyShortcut(shortcuts.binding(for: .createTorrent))
            .disabled(!model.isConnected)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: "settings") }
                .applyShortcut(shortcuts.binding(for: .openSettings))
        }
        CommandGroup(after: .toolbar) {
            RowHeightMenu()
            Divider()
            Button("Pause All Transfers") {
                model.pauseAll()
            }
            .applyShortcut(shortcuts.binding(for: .pauseAll))
            .disabled(!model.canPauseAll)

            Button("Resume All Transfers") {
                model.resumeAll()
            }
            .applyShortcut(shortcuts.binding(for: .resumeAll))
            .disabled(!model.canResumeAll)

            Button("Toggle Built-in VPN") {
                Task { @MainActor in
                    await TunnelService.shared.toggleFromUserAction {
                        model.tunnelSettingsRequest += 1
                        openWindow(id: "settings")
                    }
                }
            }
            .applyShortcut(shortcuts.binding(for: .toggleTunnel))

            Button("Toggle Alternative Speed") {
                model.toggleAlternativeSpeed()
            }
            .applyShortcut(shortcuts.binding(for: .toggleAltSpeed))
        }
        CommandGroup(replacing: .help) {
            Button("Setup Guide…") {
                openWindow(id: "main")
                if LaunchPresentation.shared.sheet == nil { LaunchPresentation.shared.sheet = .welcome }
            }
            Button("Report a Bug…") {
                openWindow(id: "main")
                if LaunchPresentation.shared.sheet == nil { LaunchPresentation.shared.sheet = .bugReport }
            }
        }
        CommandGroup(after: .windowArrangement) {
            Button("Open Drift Window") { openWindow(id: "main") }
                .applyShortcut(shortcuts.binding(for: .openDrift))
            Button("Downloads…") { openWindow(id: "downloads") }
                .applyShortcut(shortcuts.binding(for: .openDownloads))
        }
    }
}

private extension View {
    @ViewBuilder
    func applyShortcut(_ binding: KeyBinding?) -> some View {
        if let binding, let eq = binding.keyEquivalent {
            self.keyboardShortcut(eq, modifiers: binding.eventModifiers)
        } else {
            self
        }
    }
}

@MainActor
final class DriftAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: ListViewModel?

    private var shuttingDown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let model { VerificationHooks.closedLidDownload(model: model, arguments: ProcessInfo.processInfo.arguments) }
        if LaunchPresentation.shared.sheet != .welcome, AppSettings.shared.completionNotifications {
            CompletionMonitor.shared.requestPermission()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AppSettings.shared.runInBackground
    }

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
            do {
                try await EmbeddedEngine.shared.checkpointBeforeQuit()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Drift couldn’t save all changes."
                alert.informativeText = "Cancel to check available space and permissions, then try quitting again. Quitting now may lose recent changes."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Quit Anyway")
                guard alert.runModal() == .alertSecondButtonReturn else {
                    shuttingDown = false
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            if !(await EmbeddedEngine.shared.stop()) {
                writeProbeLog("[engine] shutdown checkpoint incomplete")
            } else {
                UserDefaults.standard.removeObject(forKey: "checkpoint.pending")
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
