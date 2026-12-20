// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case downloads
    case connection
    case bittorrent
    case speed
    case rss
    case plugins
    case security
    case shortcuts
    case advanced
    case about

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general: "General"
        case .downloads: "Downloads"
        case .connection: "Connection"
        case .bittorrent: "BitTorrent"
        case .speed: "Speed"
        case .rss: "RSS"
        case .plugins: "Plugins"
        case .security: "Security"
        case .shortcuts: "Shortcuts"
        case .advanced: "Advanced"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .downloads: "arrow.down.circle"
        case .connection: "network"
        case .bittorrent: "point.3.connected.trianglepath.dotted"
        case .speed: "gauge.with.needle"
        case .rss: "dot.radiowaves.up.forward"
        case .plugins: "puzzlepiece.extension"
        case .security: "lock.shield"
        case .shortcuts: "command"
        case .advanced: "slider.horizontal.3"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @Bindable var model: ListViewModel
    @Bindable private var app = AppSettings.shared
    @Bindable private var transferLibrary = TransferLibrary.shared
    @Bindable private var externalSearch = ExternalSearchSettings.shared
    @Bindable private var speed = SpeedSettings.shared
    @Bindable private var leech = LeechGuard.shared
    @Bindable private var booster = BoosterSettings.shared
    @Bindable private var tunnel = TunnelService.shared
    @Bindable private var completion = CompletionMonitor.shared
    @Bindable private var plugins = PluginsManager.shared
    @State private var updates = UpdateService.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var leecherText = ""
    @State private var playerText = ""
    @State private var whitelistClientText = ""
    @State private var whitelistIPText = ""
    @State private var engineBans: [String] = []
    @State private var externalSearchURL = ""
    @State private var externalSearchKey = ""
    @State private var externalSearchStatus: String?
    @State private var externalSearchSaveFailed = false
    @State private var lastSearchSettingsRequest = 0
    @State private var qbBackupPath = ""
    @State private var qbImportSavePath = ""
    @State private var qbImportStart = true
    @State private var qbDetecting = false
    @State private var qbImporting = false
    @State private var qbImportStatus: String?
    @State private var creditHovered = false
    @State private var pluginURLInput = ""
    @State private var pluginFilter = ""
    @State private var installingPlugin = false
    @State private var pluginInstallStatus: String?
    @State private var pluginInstallFailed = false
    @State private var showingPeerRules = false
    @State private var showingBannedIPs = false
    @State private var showingManualProfile = false
    @State private var confirmUninstall = false
    @State private var isRecordingShortcut = false
    @State private var showingLicenses = ProcessInfo.processInfo.arguments.contains("--show-licenses")
    @State private var selectedTab: SettingsTab = SettingsView.initialTabFromArguments()

    @State private var tunnelProfileText = ""
    @State private var loadingTunnelProfile = true
    @State private var startingTunnel = false
    @State private var savingTunnelProfile = false
    @State private var tunnelProfileFilename: String?
    @State private var storedTunnelProfile = ""
    @State private var tunnelProfileStatus: String?
    @State private var tunnelProfileFailed = false
    @State private var lastTunnelSettingsRequest = 0

    private static let repositoryURL = URL(string: "https://github.com/Harshsanket/drift")!
    private static let issuesURL = URL(string: "https://github.com/Harshsanket/drift/issues")!
    private static let authorURL = URL(string: "https://github.com/harshsanket")!

    static let appIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.size = NSSize(width: 128, height: 128)
        return image
    }()

    /// Verification-only: --screenshot-settings trims the form to the two
    /// feature cards (Connection Booster + Peer Protection) so captures
    /// show them without scrolling.
    private let screenshotMode =
        ProcessInfo.processInfo.arguments.contains("--screenshot-settings")

    private static func initialTabFromArguments() -> SettingsTab {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--settings-tab"), idx + 1 < args.count,
           let tab = SettingsTab(rawValue: args[idx + 1].lowercased()) {
            return tab
        }
        return .general
    }

    // Date pickers and text fields can keep their selection after a click on
    // non-focusable form chrome. Leave clicks inside editors to AppKit.
    static func finishEditing(in window: NSWindow, unlessInside hit: NSView? = nil) -> Bool {
        var view = hit
        while let current = view {
            if current is NSTextView || current is NSTextField || current is NSDatePicker { return false }
            view = current.superview
        }
        guard let responder = window.firstResponder as? NSView else { return false }
        view = responder
        while let current = view {
            if current is NSTextView || current is NSTextField || current is NSDatePicker {
                window.makeFirstResponder(nil)
                return true
            }
            view = current.superview
        }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            if !screenshotMode {
                settingsTabStrip
                Divider().opacity(0.45)
            }

            ScrollViewReader { proxy in
                tabContent(scrollProxy: proxy)
                    .onChange(of: model.scheduleControlsTargets, initial: true) { _, ids in
                        if !ids.isEmpty { selectedTab = .downloads }
                    }
                    .onChange(of: model.setupSettingsDestination, initial: true) { _, destination in
                        guard let destination else { return }
                        selectedTab = destination == .booster ? .speed : .security
                        model.setupSettingsDestination = nil
                    }
                    .onChange(of: model.searchSettingsRequest, initial: true) { _, request in
                        guard request != lastSearchSettingsRequest else { return }
                        lastSearchSettingsRequest = request
                        selectedTab = .plugins
                        Task { @MainActor in
                            await Task.yield()
                            proxy.scrollTo("search-provider", anchor: .top)
                        }
                    }
                    .onChange(of: model.tunnelSettingsRequest, initial: true) { _, request in
                        guard request != lastTunnelSettingsRequest else { return }
                        lastTunnelSettingsRequest = request
                        selectedTab = .security
                        proxy.scrollTo("tunnel-section", anchor: .top)
                    }
            }
        }
        .simultaneousGesture(TapGesture().onEnded {
            guard let window = NSApp.keyWindow, window.attachedSheet == nil,
                  let content = window.contentView else { return }
            let point = content.superview?.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                ?? window.mouseLocationOutsideOfEventStream
            _ = Self.finishEditing(in: window, unlessInside: content.hitTest(point))
        })
        .frame(minWidth: 720, idealWidth: 780, minHeight: 540, idealHeight: 700)
        .preferredColorScheme(app.appearance.colorScheme)
        .background {
            if !showingLicenses && !showingManualProfile && !confirmUninstall && !isRecordingShortcut {
                Button("") {
                    if let window = NSApp.keyWindow, Self.finishEditing(in: window) { return }
                    dismissWindow(id: "settings")
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onAppear(perform: loadSavedSettings)
        .sheet(isPresented: $showingLicenses) {
            LicensesSheet()
        }
        .task {
            tunnel.refresh()
            loadingTunnelProfile = true
            let service = tunnel
            let saved = await Task.detached(priority: .userInitiated) { service.storedProfileText() }.value
            guard !Task.isCancelled else { return }
            storedTunnelProfile = saved ?? ""
            tunnelProfileText = storedTunnelProfile
            loadingTunnelProfile = false
        }
    }

    private var settingsTabStrip: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 18, weight: active ? .semibold : .regular))
                        Text(tab.label)
                            .font(.caption.weight(active ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(active ? DesignSystem.Palette.accent : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(active ? DesignSystem.Palette.accent.opacity(0.14) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.tab.\(tab.rawValue)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder
    private func tabContent(scrollProxy: ScrollViewProxy) -> some View {
        if screenshotMode {
            screenshotForm
        } else {
            switch selectedTab {
            case .general:
                generalForm
            case .downloads:
                DownloadsSettingsTab(model: model)
            case .connection:
                NetworkConnectionTab(model: model)
            case .bittorrent:
                BitTorrentSettingsTab(model: model)
            case .speed:
                SpeedSettingsTab(model: model) { selectedTab = .connection }
            case .rss:
                RSSSettingsTab(model: model)
            case .plugins:
                pluginsForm(scrollProxy: scrollProxy)
            case .security:
                securityForm
            case .shortcuts:
                shortcutsForm
            case .advanced:
                AdvancedSettingsTab(model: model)
            case .about:
                aboutForm
            }
        }
    }

    private var screenshotForm: some View {
        Form {
            Section("Connection Booster") {
                ConnectionBoosterSectionView { selectedTab = .connection }
            }
            SpotlightSection()
            Section("Peer Protection") {
                peerProtectionSection
            }
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
    }

    private var generalForm: some View {
        Form {
            Section("General") {
                HStack {
                    TextField("Default save destination", text: $app.defaultSavePath)
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { chooseFolder() }
                }
                Text("New torrents start in this folder; the Add sheet remembers your last choice.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Notify when a download completes", isOn: $app.completionNotifications)
                    .onChange(of: app.completionNotifications) { _, enabled in
                        if enabled {
                            completion.requestPermission()
                        }
                    }
                if app.completionNotifications {
                    TextField("Torrent tag filter (blank for all)", text:$app.notificationTag)
                    Text("Scheduled completion alerts override the tag filter.").font(.caption).foregroundStyle(.secondary)
                    if completion.authorizationStatus == .denied {
                        HStack {
                            Text("Notifications are turned off for Drift in macOS System Settings.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Open Notification Settings…") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                        }
                    } else if completion.authorizationStatus == .notDetermined {
                        HStack {
                            Text("Allow Drift in macOS Notifications to see completion alerts.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Allow Notifications…") {
                                completion.requestPermission()
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Toggle("Prevent idle sleep and keep downloads running with lid closed", isOn: $app.preventIdleSleep)
                Text("While Drift is running, active downloads and seeding uploads keep your Mac awake, including with the lid closed. The display can turn off. Enable Run Drift in background to close its window. Normal lid sleep returns when transfers stop or you turn this off. Keep your Mac on a ventilated surface while downloading with the lid closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if app.preventIdleSleep {
                    Text(ClosedLidController.shared.statusText)
                        .font(.caption)
                        .foregroundStyle(ClosedLidController.shared.isActive ? Color.secondary : Color.orange)
                }
                Picker("Power profile", selection: Binding(
                    get: { PowerProfile.current(app.batteryAction, app.lowPowerAction) },
                    set: { profile in
                        if let pair = profile.actions {
                            app.batteryAction = pair.0
                            app.lowPowerAction = pair.1
                        }
                    }
                )) {
                    ForEach(PowerProfile.allCases, id: \.self) { profile in
                        Text(profile.rawValue).tag(profile).disabled(profile == .custom)
                    }
                }
                Picker("On battery power", selection: $app.batteryAction) {
                    ForEach(PowerSavingAction.allCases) { action in
                        Text(action.label).tag(action)
                    }
                }
                Picker("In macOS Low Power Mode", selection: $app.lowPowerAction) {
                    ForEach(PowerSavingAction.allCases) { action in
                        Text(action.label).tag(action)
                    }
                }
                Text("Pause takes priority over Alt Speed and Prevent idle. Off keeps transfers running. Alt Speed applies to torrent peers and HTTP downloads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("When all downloads finish", selection: $app.onAllDownloadsComplete) {
                    ForEach(AllDownloadsCompleteAction.allCases) { action in
                        Text(action.label).tag(action)
                    }
                }
                Picker("Speed display unit", selection: $app.speedUnit) {
                    ForEach(SpeedUnit.allCases) { unit in
                        Text(unit.label).tag(unit)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.speed-unit")
                Text("Switch all live and peak speeds between bytes per second (kB/s, MB/s) and bits per second (kbps, Mbps).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Background & Menu Bar") {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Run Drift in background", isOn: $app.runInBackground)
                    Text("Keep transfers, global shortcuts, and the menu bar active when windows are closed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Start automatically in background at login", isOn: Binding(
                        get: { app.launchAtLogin },
                        set: { app.setLaunchAtLogin($0) }
                    ))
                    Text("Automatically start Drift when your Mac boots or restarts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let error = app.launchAtLoginError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Picker("Menu bar behavior", selection: $app.menuBarBehavior) {
                    ForEach(MenuBarBehavior.allCases) { behavior in
                        Text(behavior.label).tag(behavior)
                    }
                }
            }

            Section("Behavior & Confirmations") {
                Picker("Double-click torrent action", selection: $app.doubleClickAction) {
                    ForEach(TorrentDoubleClickAction.allCases) { action in
                        Text(action.label).tag(action)
                    }
                }
                Toggle("Confirm before removing torrents", isOn: $app.confirmDeleteTorrents)
                Toggle("Confirm before deleting torrent files", isOn: $app.confirmDeleteFiles)
                Toggle("Confirm before quitting when transfers are active", isOn: $app.confirmExitWhenActive)
            }

            Section("Appearance") {
                Picker("Theme", selection: $app.appearance) {
                    ForEach(Appearance.allCases) { theme in
                        Text(theme.label).tag(theme)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("Import from qBittorrent Backup (local files)") {
                HStack {
                    TextField("Backup folder", text: $qbBackupPath)
                        .textFieldStyle(.roundedBorder)
                    Button(qbDetecting ? "Scanning…" : "Auto-detect", action: autoDetectQBFolder)
                        .disabled(qbDetecting)
                    Button("Choose…") { chooseQBFolder() }
                }
                HStack {
                    TextField("Download folder", text: $qbImportSavePath)
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { chooseImportFolder() }
                }
                Toggle("Start imported torrents", isOn: $qbImportStart)
                if let status = qbImportStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Find or choose your qBittorrent backup, pick the folder with your downloaded files, then click Import.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(qbImporting ? "Importing…" : "Import") {
                        Task { await importQbittorrentBackup() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(qbDetecting || qbBackupPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.isConnected)
                }
            }
            .disabled(qbImporting)
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
    }

    private var securityForm: some View {
        Form {
            SpotlightSection()
            Section("Peer Protection") {
                peerProtectionSection
            }

            Section("Tunnel") {
                tunnelSection
            }
            .id("tunnel-section")
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
    }

    private var shortcutsForm: some View {
        ShortcutsSettingsView(isRecordingAny: $isRecordingShortcut)
    }

    private var aboutForm: some View {
        Form {
            Section("About") {
                aboutSection
            }

            Section("Active Days") {
                ActivityHeatmapView()
            }

            Section("Sharing") {
                TelemetryPreferences()
            }

            Section("Engine & Core Dependencies") {
                engineAndLicensesSection
            }

            Section("Updates") {
                updatesSection
            }

            Section("Uninstall") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Uninstall Drift")
                        Text("Removes Drift.app, settings, encrypted vault, caches, and resume data. Downloaded files in your Downloads folder are kept.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    Button("Uninstall…", role: .destructive) {
                        confirmUninstall = true
                    }
                }
            }
            .alert("Uninstall Drift?", isPresented: $confirmUninstall) {
                Button("Uninstall & Wipe Data", role: .destructive) {
                    Task { await AppUninstaller.performCompleteWipe() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes all Drift preferences, encrypted secrets, caches, logs, and moves Drift.app to the Trash. Your downloaded files will not be deleted.")
            }

            Section {
                Link(destination: Self.authorURL) {
                    Text("a **Harsh Sanket** production")
                        .font(.caption)
                        .foregroundStyle(creditHovered ? Color.blue : Color.secondary)
                }
                .onHover { creditHovered = $0 }
                .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
    }

    private func loadSavedSettings() {
        leecherText = leech.config.leecherClients.joined(separator: "\n")
        playerText = leech.config.playerClients.joined(separator: "\n")
        whitelistClientText = leech.config.whitelistClients.joined(separator: "\n")
        whitelistIPText = leech.config.whitelistIPs.joined(separator: "\n")
        if qbImportSavePath.isEmpty { qbImportSavePath = app.defaultSavePath }
        externalSearchURL = externalSearch.baseURL
        externalSearchKey = ""
        externalSearchStatus = externalSearch.isConfigured ? "Search connection saved." : nil
        externalSearchSaveFailed = false
        writeProbeLog("[settings] shown")
        WindowOpener.openSettings = { openWindow(id: "settings") }
        completion.refreshAuthorizationStatus()
        Task { engineBans = await leech.engineBans?() ?? [] }
    }

    // MARK: - Tools & Plugins

    private var filteredPlugins: [DriftPluginItem] {
        let query = pluginFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return plugins.plugins }
        return plugins.plugins.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.summary.localizedCaseInsensitiveContains(query)
        }
    }

    private func pluginsForm(scrollProxy: ScrollViewProxy) -> some View {
        Form {
            Section("Tools") {
                Toggle(isOn: $app.statsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Statistics")
                        Text("Show live transfer graphs, speed test, and lifetime totals in Drift’s sidebar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .help("Show Statistics in Drift’s sidebar.")

                Toggle(isOn: $transferLibrary.foldersEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Smart Folders")
                        Text("Show saved folders and apply rules for routing, tags and cleanup. Turning this off keeps your rules.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Smart Folders")
                .accessibilityHint("Controls folder visibility and automatic rules. Saved rules are kept when disabled.")
                .onChange(of: transferLibrary.foldersEnabled) { _, enabled in
                    if !enabled { model.disableFolderActions() }
                }

                Toggle(isOn: $app.rssEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("RSS Feeds & Auto-Downloader")
                        Text("Subscribe to RSS/Atom feeds and automate torrent downloads in Drift’s sidebar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .help("Show RSS Feeds in Drift’s sidebar.")

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Torrent Creator")
                        Text("Create a .torrent file from a local file or folder.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Create Torrent…") {
                        model.showTorrentCreatorSheet = true
                    }
                    .disabled(!model.isConnected)
                }
            }

            Section("Install Plugin") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Install from .py File")
                        Text("Load a qBittorrent-compatible Python search plugin (.py) from disk.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Choose .py File…", action: choosePythonPluginFile)
                        .disabled(installingPlugin)
                }

                HStack(spacing: 8) {
                    TextField("Plugin web link (https://…/plugin.py)", text: $pluginURLInput)
                        .textFieldStyle(.roundedBorder)
                        .disabled(installingPlugin)
                        .onSubmit {
                            installPluginFromWebLink()
                        }
                    Button(installingPlugin ? "Installing…" : "Install") {
                        installPluginFromWebLink()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(installingPlugin || pluginURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !plugins.isPythonRuntimeAvailable {
                    Label(
                        "Python 3 was not found on this Mac. Install Xcode Command Line Tools or Python 3 to run .py plugins.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }

                if let pluginInstallStatus {
                    Label(
                        pluginInstallStatus,
                        systemImage: pluginInstallFailed ? "exclamationmark.circle" : "checkmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(pluginInstallFailed ? Color.red : Color.secondary)
                }
            }

            Section("Installed Plugins") {
                HStack(spacing: 8) {
                    TextField("Search plugins", text: $pluginFilter)
                        .textFieldStyle(.roundedBorder)
                    Button("Check for Updates") {
                        Task { await plugins.checkForUpdates(force: true) }
                    }
                }

                if filteredPlugins.isEmpty {
                    Text("No plugins match “\(pluginFilter)”.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredPlugins) { plugin in
                        pluginRow(plugin, scrollProxy: scrollProxy)
                    }
                }
            }

            Section("Search Provider (Jackett / Prowlarr)") {
                searchProviderSection
            }
            .id("search-provider")
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
    }

    @ViewBuilder
    private func pluginRow(_ plugin: DriftPluginItem, scrollProxy: ScrollViewProxy) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { plugin.enabled },
                set: { model.setPluginEnabled($0, id: plugin.id) }
            ))
            .labelsHidden()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(plugin.name)
                        .fontWeight(.medium)
                    Text("v\(plugin.version)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                    if plugin.kind == .pythonSearch {
                        Text(".py")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.quaternary))
                    }
                    if plugin.updateAvailable {
                        Text("Update available")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                    }
                }
                Text(plugin.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(plugin.statusText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            if plugin.id == "external-search" {
                Button("Configure") {
                    withAnimation {
                        scrollProxy.scrollTo("search-provider", anchor: .top)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if plugin.id == "trackers-sync" || plugin.id == "ip-blocklist" {
                let busy = plugins.busyPluginIDs.contains(plugin.id)
                Button(busy ? "Syncing…" : "Sync Now") {
                    Task { await model.runPluginAction(id: plugin.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busy)
            } else if plugin.kind == .pythonSearch {
                if plugin.sourceURL != nil {
                    let busy = plugins.busyPluginIDs.contains(plugin.id)
                    Button(busy ? "Updating…" : "Update") {
                        Task { await model.runPluginAction(id: plugin.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                }
                Button(role: .destructive) {
                    plugins.removePlugin(id: plugin.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Remove plugin")
            }
        }
        .padding(.vertical, 2)
    }

    private func choosePythonPluginFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "py") ?? .pythonScript]
        panel.prompt = "Install Plugin"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let installed = try plugins.installPlugin(fromFile: url)
            pluginInstallStatus = "Installed \(installed.name) (v\(installed.version))."
            pluginInstallFailed = false
        } catch {
            pluginInstallStatus = error.localizedDescription
            pluginInstallFailed = true
        }
    }

    private func installPluginFromWebLink() {
        let raw = pluginURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !installingPlugin else { return }
        installingPlugin = true
        pluginInstallStatus = nil
        Task {
            defer { installingPlugin = false }
            do {
                let installed = try await plugins.installPlugin(fromURL: raw)
                pluginURLInput = ""
                pluginInstallStatus = "Installed \(installed.name) (v\(installed.version))."
                pluginInstallFailed = false
            } catch {
                pluginInstallStatus = error.localizedDescription
                pluginInstallFailed = true
            }
        }
    }

    private var boosterEnabledBinding: Binding<Bool> {
        Binding(
            get: { booster.enabled },
            set: { booster.enabled = $0; booster.save() }
        )
    }

    @ViewBuilder
    private var searchProviderSection: some View {
        TextField("Jackett or Prowlarr URL", text: $externalSearchURL)
            .textFieldStyle(.roundedBorder)
        SecureField(externalSearch.isConfigured ? "API key saved · enter to replace" : "API key",
                    text: $externalSearchKey)
            .textFieldStyle(.roundedBorder)
        HStack(alignment: .top) {
            Text("Add indexers in Jackett or Prowlarr, then paste its URL and API key here and save the connection.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Save Connection") {
                do {
                    try externalSearch.save(baseURL: externalSearchURL, apiKey: externalSearchKey)
                    externalSearchURL = externalSearch.baseURL
                    externalSearchKey = ""
                    externalSearchStatus = "Search connection saved."
                    externalSearchSaveFailed = false
                } catch {
                    externalSearchStatus = error.localizedDescription
                    externalSearchSaveFailed = true
                }
            }
            .buttonStyle(.borderedProminent)
        }
        if let status = externalSearchStatus {
            Label(status, systemImage: externalSearchSaveFailed ? "exclamationmark.circle" : "checkmark.circle")
                .font(.caption)
                .foregroundStyle(externalSearchSaveFailed ? Color.red : Color.secondary)
        }
    }

    @ViewBuilder
    private var connectionBoosterSection: some View {
        Toggle("Enable Connection Booster", isOn: boosterEnabledBinding)
        Picker("Streams", selection: $booster.mode) {
            ForEach(
                BoosterSettings.StreamMode.allCases
            ) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)

        if booster.mode == .fixed {
            Stepper(
                "Fixed streams: \(booster.fixedStreams)",
                value: $booster.fixedStreams,
                in: 2...16
            )
        }
        Toggle("Use cellular-dependent interfaces", isOn: $booster.allowCellular)
        Text("Use Wi-Fi, Ethernet, or a phone tethered by USB. If using cellular, allow cellular-dependent interfaces. For torrents, supply a web seed or direct link to the same file.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .onChange(of: booster.mode) { persistBooster() }
            .onChange(of: booster.fixedStreams) { persistBooster() }
            .onChange(of: booster.allowCellular) { persistBooster() }
    }

    @ViewBuilder
    private var peerProtectionSection: some View {
        Picker("Mode", selection: $leech.config.mode) {
            ForEach(LeechGuard.Mode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)

        Text(explainer(for: leech.config.mode))
            .font(.caption)
            .foregroundStyle(.secondary)

        Toggle("Ban known leecher clients", isOn: $leech.config.banLeecherClients)
        Toggle("Ban peers that never transfer", isOn: $leech.config.banIdleLeechers)
        if leech.config.banIdleLeechers {
            Stepper(
                "No-transfer timeout: \(leech.config.idleMinutes) min",
                value: $leech.config.idleMinutes,
                in: 5...120,
                step: 5
            )
        }
        Toggle("Ban BitTorrent media players", isOn: $leech.config.banMediaPlayers)

        Button("Patterns & IP Whitelist…") { showingPeerRules = true }
            .popover(isPresented: $showingPeerRules) {
                Form {
                    patternEditor("Leecher clients (one per line)", text: $leecherText)
                    patternEditor("Media-player clients (one per line)", text: $playerText)
                    patternEditor("Whitelist clients (one per line)", text: $whitelistClientText)
                    patternEditor("Whitelist IPs or CIDR (e.g. 192.168.1.0/24)", text: $whitelistIPText)
                    Button("Done") { showingPeerRules = false }
                }
                .formStyle(.grouped)
                .frame(width: 410, height: 470)
            }
        if !leech.log.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Recent decisions")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Button("Clear") { leech.clearLog() }
                        .controlSize(.small)
                }
                ForEach(leech.log.prefix(5)) { entry in
                    let badge = entry.reason.hasPrefix("unbanned") ? "minus.circle"
                        : entry.reason.hasPrefix("unb") ? "minus.circle"
                        : "xmark.shield.fill"
                    HStack(spacing: 6) {
                        Image(systemName: badge)
                            .foregroundStyle(
                                entry.reason.contains("shadow") ? .secondary
                                    : entry.reason.hasPrefix("unbanned") ? .orange
                                    : DesignSystem.Palette.accent
                            )
                            .font(.caption2)
                        Text(entry.time, style: .time)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text("\(entry.ip) — \(entry.reason)\(entry.matched.isEmpty ? "" : " (\(entry.matched))")")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }

        Button("Banned IPs (\(engineBans.count))…") { showingBannedIPs = true }
            .popover(isPresented: $showingBannedIPs) {
                Form {
                    bannedIPRows
                    Button("Done") { showingBannedIPs = false }
                }
                .formStyle(.grouped)
                .frame(width: 350, height: 290)
                .task { engineBans = await leech.engineBans?() ?? [] }
            }

        HStack {
            Spacer()
            Button("Apply", action: commitRuleEditors)
                .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private var bannedIPRows: some View {
        if engineBans.isEmpty {
            Text("None. (Requires a running engine.)")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(engineBans, id: \.self) { ip in
                HStack {
                    Text(ip)
                        .monospaced()
                    Spacer()
                    Button("Remove") {
                        Task {
                            await leech.performUnban?([ip])
                            engineBans = await leech.engineBans?() ?? []
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
        Button("Refresh") {
            Task { engineBans = await leech.engineBans?() ?? [] }
        }
        .controlSize(.small)
    }

    private func explainer(for mode: LeechGuard.Mode) -> String {
        switch mode {
        case .off:
            "Detection is off. Manual bans from the Peers tab still work."
        case .shadow:
            "Decisions are logged for review, nothing is banned automatically yet."
        case .live:
            "Matching peers are banned in the embedded engine immediately."
        }
    }

    // MARK: - Tunnel card

    @ViewBuilder
    private var tunnelSection: some View {
        Toggle("Route Drift traffic through the tunnel", isOn: $tunnel.enabled)

        HStack(spacing: 6) {
            Image(systemName: tunnelPhaseIcon)
            Text(tunnel.phase.label)
            if tunnel.phase == .up {
                Text("· \(tunnel.deviceName ?? "utun")")
                    .monospacedDigit()
                Text("↓\(Self.format(tunnel.receivedBytes)) ↑\(Self.format(tunnel.sentBytes))")
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(tunnelActionColor)
        .frame(maxWidth: .infinity, alignment: .leading)

        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack {
                Button("Choose WireGuard Profile…", action: chooseWireGuardProfile)
                Button("Enter Manually…") { showingManualProfile = true }
                    .popover(isPresented: $showingManualProfile) {
                        VStack(alignment: .leading) {
                            Text("WireGuard profile").font(.headline)
                            TextEditor(text: $tunnelProfileText)
                                .font(.caption.monospaced())
                                .frame(height: 190)
                                .accessibilityLabel("WireGuard profile")
                            Button("Done") { showingManualProfile = false }
                        }
                        .padding()
                        .frame(width: 410)
                    }
                if let tunnelProfileFilename {
                    Text(tunnelProfileFilename)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(tunnelProfileFilename)
                }
            }
        }
        .disabled(loadingTunnelProfile || savingTunnelProfile || startingTunnel || tunnel.isStarting)

        HStack {
            Button(savingTunnelProfile ? "Saving…" : "Save Profile") {
                savingTunnelProfile = true
                Task {
                    defer { savingTunnelProfile = false }
                    _ = await saveTunnelProfile()
                }
            }
            .disabled(loadingTunnelProfile || !hasProfileDraft || savingTunnelProfile || startingTunnel || tunnel.isStarting)

            Spacer()

            if tunnel.phase == .up {
                Button("Stop Tunnel") { tunnel.stopTunnel() }
            } else {
                Button((startingTunnel || tunnel.isStarting) ? "Starting…" : "Start Tunnel…") {
                    startingTunnel = true
                    Task {
                        defer { startingTunnel = false }
                        guard await saveTunnelProfile(useStoredIfEmpty: true) else { return }
                        await tunnel.startWithElevation()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(loadingTunnelProfile || !tunnel.enabled || tunnel.phase == .starting || startingTunnel || tunnel.isStarting
                          || savingTunnelProfile || (!hasProfileDraft && storedTunnelProfile.isEmpty))
            }
        }

        if let tunnelProfileStatus {
            Label(tunnelProfileStatus, systemImage: tunnelProfileFailed ? "exclamationmark.circle" : "checkmark.circle")
                .font(.caption)
                .foregroundStyle(tunnelProfileFailed ? Color.red : Color.secondary)
        }

        Text("Import or paste your WireGuard profile, then click Start Tunnel and approve the macOS prompt. Wait for Connected before using web search, adding HTTP torrent links, or running a speed test. Torrent peers still use your regular connection.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var tunnelPhaseIcon: String {
        switch tunnel.phase {
        case .up: "checkmark.circle.fill"
        case .down: "xmark.circle.fill"
        case .starting: "hourglass"
        default: "circle"
        }
    }

    private var tunnelActionColor: Color {
        switch tunnel.phase {
        case .up: .green
        case .down: .red
        default: .secondary
        }
    }

    private var hasProfileDraft: Bool {
        !tunnelProfileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func chooseWireGuardProfile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "conf") ?? .plainText]
        panel.prompt = "Choose Profile"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            tunnelProfileText = try TunnelService.readWireGuardProfile(at: url)
            tunnelProfileFilename = url.lastPathComponent
            tunnelProfileStatus = "Profile loaded. Save it or start the tunnel."
            tunnelProfileFailed = false
        } catch {
            tunnelProfileStatus = (error as? TunnelError)?.localizedDescription ?? "Couldn’t read the selected profile."
            tunnelProfileFailed = true
        }
    }

    private func saveTunnelProfile(useStoredIfEmpty: Bool = false) async -> Bool {
        let draft = useStoredIfEmpty && !hasProfileDraft ? storedTunnelProfile : tunnelProfileText
        do {
            try await tunnel.saveProfile(draft)
            storedTunnelProfile = draft
            tunnelProfileStatus = "Profile saved in encrypted vault."
            tunnelProfileFailed = false
            return true
        } catch {
            tunnelProfileStatus = error.localizedDescription
            tunnelProfileFailed = true
            return false
        }
    }

    private static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }

    private func patternEditor(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.caption)
                .frame(height: 56)
                .scrollContentBackground(.hidden)
                .background(.quaternary.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func commitRuleEditors() {
        leech.config.leecherClients = patternList(leecherText)
        leech.config.playerClients = patternList(playerText)
        leech.config.whitelistClients = patternList(whitelistClientText)
        leech.config.whitelistIPs = patternList(whitelistIPText)
        leech.save()
        writeProbeLog("[settings] peer protection applied mode=\(leech.config.mode.rawValue)")
    }

    private func persistBooster() {
        booster.save()
    }

    private func patternList(_ text: String) -> [String] {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    @State private var integrityResult: IntegrityChecker.Result?
    @State private var checkingIntegrity = false

    private func checkIntegrity() {
        guard !checkingIntegrity else { return }
        checkingIntegrity = true
        integrityResult = nil
        Task {
            let contents = Bundle.main.resourceURL?.deletingLastPathComponent()
            integrityResult = await Task.detached(priority: .userInitiated) {
                guard let contents else {
                    return IntegrityChecker.Result.unavailable(reason: "No bundle resources")
                }
                return IntegrityChecker.verify(contentsRoot: contents)
            }.value
            checkingIntegrity = false
        }
    }

    @ViewBuilder
    private var integrityStatusRow: some View {
        if let integrityResult {
            Group {
                switch integrityResult {
                case .verified:
                    Label("Bundle verified", systemImage: "checkmark.seal")
                        .foregroundStyle(.green)
                case .manifestMissing:
                    Label("No release manifest available", systemImage: "file.badge.questionmark")
                        .foregroundStyle(.secondary)
                case .signatureMissing:
                    Label("Manifest signature missing", systemImage: "exclamationmark.shield")
                        .foregroundStyle(.orange)
                case .tampered(let detail):
                    Label("Bundle verification failed. \(detail)", systemImage: "exclamationmark.shield")
                        .foregroundStyle(.red)
                case .unavailable(let reason):
                    Label("Verification unavailable. \(reason)", systemImage: "exclamationmark.shield")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .textSelection(.enabled)
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Group {
                    if let icon = Self.appIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                    } else {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(LinearGradient(
                                colors: [Color(red: 0.10, green: 0.35, blue: 0.95),
                                         Color(red: 0.30, green: 0.72, blue: 1.00)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ))
                            .overlay(
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 23, weight: .heavy))
                                    .foregroundStyle(.white)
                            )
                    }
                }
                .frame(width: 52, height: 52)
                .shadow(color: Color(red: 0.10, green: 0.35, blue: 0.95).opacity(0.35),
                        radius: 6, y: 2)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Drift")
                            .font(.title2.weight(.bold))
                        Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0")")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.quaternary))
                    }
                    Text("An open-source native BitTorrent client for macOS.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                aboutButton("Support", systemImage: "heart", url: DriftSupport.url)
                aboutButton("Star on GitHub", systemImage: "star", url: Self.repositoryURL)
                aboutButton("Report an Issue", systemImage: "ladybug", url: Self.issuesURL)
            }

            Text("Proudly made in Mumbai by **Harsh Sanket** · © 2026")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var engineAndLicensesSection: some View {
        let info = model.engineVersionInfo()
        let libtorrentDisplay = info.libtorrent == "unknown" ? "2.1.3.0" : info.libtorrent
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("BitTorrent Engine")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(info.engine) \(info.version) · libtorrent \(libtorrentDisplay)")
                    .font(.callout.weight(.medium).monospacedDigit())
            }
            HStack {
                Text("Tunnel Core")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Partout 0.170.0")
                    .font(.callout.weight(.medium))
            }
            Divider().opacity(0.4)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open-Source License")
                        .font(.callout.weight(.medium))
                    Text("Drift is licensed under GNU GPL v3.0 · libtorrent under BSD 3-Clause")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("View Licenses…") {
                    showingLicenses = true
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("about.view-licenses")
            }
        }
        .padding(.vertical, 4)
    }

    private var updatesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("Check for Updates", action: updates.check)

                Button(checkingIntegrity ? "Checking Integrity…" : "Check Integrity", action: checkIntegrity)
                    .disabled(checkingIntegrity)
                    .help("Verify the running app against its signed release manifest")

                Spacer()
            }

            Toggle("Automatically check for updates", isOn: $app.updateAuto)
                .font(.caption)

            updateStatusRow
            integrityStatusRow
        }
        .padding(.vertical, 4)
    }

    private func aboutButton(_ title: String, systemImage: String, url: URL) -> some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            Label(title, systemImage: systemImage)
                .padding(.horizontal, 2)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private var updateStatusRow: some View {
        switch updates.state {
        case .idle, .checking, .available:
            EmptyView()
        case .none:
            Label("You're running the latest version.", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .error(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func speedField(_ label: String, value: Binding<Int64>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder)
    }

    private func chooseQBFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose backup folder"
        if panel.runModal() == .OK, let url = panel.url {
            qbBackupPath = url.path
            qbImportStatus = nil
        }
    }

    private func autoDetectQBFolder() {
        qbDetecting = true
        let previousPath = qbBackupPath
        Task {
            let found = await Task.detached(priority: .userInitiated) { QBitBackup.locate() }.value
            qbDetecting = false
            guard qbBackupPath == previousPath else { return }
            if let found {
                qbBackupPath = found.path
                qbImportStatus = "Backup folder found."
            } else {
                qbImportStatus = "No qBittorrent backup found. Use Choose to select the folder."
            }
        }
    }

    private func chooseImportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose download folder"
        panel.directoryURL = URL(
            fileURLWithPath: NSString(string: qbImportSavePath).expandingTildeInPath
        )
        if panel.runModal() == .OK, let url = panel.url {
            qbImportSavePath = url.path
        }
    }

    private func importQbittorrentBackup() async {
        qbImporting = true
        defer { qbImporting = false }
        let result = await EmbeddedEngine.shared.importQbittorrent(
            backupPath: NSString(string: qbBackupPath.trimmingCharacters(in: .whitespacesAndNewlines))
                .expandingTildeInPath,
            savePath: qbImportSavePath.isEmpty ? nil : qbImportSavePath,
            start: qbImportStart
        )
        if result.errors.isEmpty {
            qbImportStatus = "Imported \(result.imported), skipped \(result.skipped)."
        } else {
            qbImportStatus = "Imported \(result.imported), skipped \(result.skipped). "
                + (result.errors.first ?? "")
        }
        model.refresh()
        writeProbeLog("[settings] qB import imported=\(result.imported) skipped=\(result.skipped)")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(
            fileURLWithPath: NSString(string: app.defaultSavePath).expandingTildeInPath
        )
        if panel.runModal() == .OK, let url = panel.url {
            app.defaultSavePath = url.path
        }
    }

}

private struct ShortcutsSettingsView: View {
    @Binding var isRecordingAny: Bool
    @Bindable private var shortcuts = ShortcutSettings.shared
    @Bindable private var app = AppSettings.shared
    @State private var recordingAction: ShortcutAction?
    @State private var monitor: Any?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Use shortcuts globally", isOn: $shortcuts.globalShortcutsEnabled)
                        .disabled(!app.runInBackground)
                    Text("Global shortcuts can only be used when Drift is allowed to run in the background (Settings → General → Run Drift in background).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Essential Shortcuts") {
                ForEach(ShortcutAction.allCases) { action in
                    HStack(spacing: 12) {
                        Text(action.label)
                        Spacer()
                        let isRecording = recordingAction == action
                        let binding = shortcuts.binding(for: action)
                        let tokens = binding?.threeSlotTokens ?? ["", "", ""]
                        Button {
                            if isRecording {
                                stopRecording()
                            } else {
                                startRecording(for: action)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                if isRecording {
                                    Text("Press shortcut…")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 136, height: 26)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(Color.accentColor.opacity(0.14))
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                                        )
                                } else {
                                    ForEach(0..<3, id: \.self) { index in
                                        if index > 0 {
                                            Text("+")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(tokens[index])
                                            .font(.system(.callout, design: .rounded).weight(.medium))
                                            .foregroundStyle(tokens[index].isEmpty ? .tertiary : .primary)
                                            .frame(width: 34, height: 26)
                                            .background(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .fill(tokens[index].isEmpty
                                                          ? Color.secondary.opacity(0.06)
                                                          : Color.secondary.opacity(0.16))
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .strokeBorder(Color.secondary.opacity(tokens[index].isEmpty ? 0.16 : 0.3), lineWidth: 1)
                                            )
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if shortcuts.binding(for: action) != nil {
                            Button {
                                if isRecording { stopRecording() }
                                shortcuts.setBinding(nil, for: action)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Clear shortcut")
                        }
                    }
                }
            }

            Section {
                HStack {
                    Text("Click a shortcut and press 1–2 modifiers + 1 key (3 keys max). Press Esc to cancel.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset Defaults") {
                        stopRecording()
                        shortcuts.resetAll()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .defaultScrollAnchor(.top)
        .onDisappear { stopRecording() }
    }

    private func startRecording(for action: ShortcutAction) {
        stopRecording()
        recordingAction = action
        isRecordingAny = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc
                stopRecording()
                return nil
            }
            if event.keyCode == 51 || event.keyCode == 117 { // Delete / Forward Delete
                shortcuts.setBinding(nil, for: action)
                stopRecording()
                return nil
            }
            if let binding = KeyBinding(event: event) {
                shortcuts.setBinding(binding, for: action)
                stopRecording()
                return nil
            }
            NSSound.beep()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        recordingAction = nil
        isRecordingAny = false
    }
}

private struct ActivityHeatmapView: View {
    @Bindable private var tracker = ActivityTracker.shared
    @State private var range: ActivityTracker.HeatmapRange = .year
    @State private var gridWidth: CGFloat = 0

    var body: some View {
        let weekCount = ActivityTracker.weekColumnsFit(width: gridWidth, spacing: 2, targetBox: 11)
        let dayCount = ActivityTracker.dayBoxesFit(width: gridWidth, spacing: 3, targetBox: 16)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("\(tracker.totalActiveDays) active \(tracker.totalActiveDays == 1 ? "day" : "days")")
                    .font(.headline)
                Text("· Streak: \(tracker.currentStreak) \(tracker.currentStreak == 1 ? "day" : "days")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Range", selection: $range) {
                    ForEach(ActivityTracker.HeatmapRange.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 130)
            }

            Group {
                if range == .year {
                    let columns = tracker.weeks(weekCount: weekCount)
                    HStack(alignment: .top, spacing: 2) {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, week in
                            VStack(spacing: 2) {
                                ForEach(week) { entry in
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(color(for: entry.level))
                                        .frame(maxWidth: .infinity)
                                        .aspectRatio(1, contentMode: .fit)
                                        .help(tooltip(for: entry))
                                }
                            }
                        }
                    }
                } else {
                    let days = tracker.monthDays(dayCount: dayCount)
                    HStack(spacing: 3) {
                        ForEach(days) { entry in
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(color(for: entry.level))
                                .frame(maxWidth: .infinity)
                                .aspectRatio(1, contentMode: .fit)
                                .help(tooltip(for: entry))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }

            HStack(spacing: 6) {
                Text("Less").font(.caption2).foregroundStyle(.secondary)
                ForEach(0..<5, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(color(for: level))
                        .frame(width: 10, height: 10)
                }
                Text("More").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(range == .year ? "Last \(weekCount) weeks" : "Last \(dayCount) days")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func color(for level: Int) -> Color {
        switch level {
        case 0: Color.secondary.opacity(0.16)
        case 1: Color.green.opacity(0.32)
        case 2: Color.green.opacity(0.54)
        case 3: Color.green.opacity(0.76)
        default: Color.green
        }
    }

    private func tooltip(for entry: ActivityTracker.DayEntry) -> String {
        let dateStr = entry.date.formatted(date: .abbreviated, time: .omitted)
        if entry.seconds == 0 {
            return "\(dateStr): No activity"
        }
        let mins = max(1, entry.seconds / 60)
        return "\(dateStr): \(mins) min active"
    }
}
