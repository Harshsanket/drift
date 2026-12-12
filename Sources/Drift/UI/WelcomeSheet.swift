// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UserNotifications

enum DriftSupport {
    static let url = URL(string: "https://buymeacoffee.com/harshsanket")!
}

@MainActor
@Observable
final class LaunchPresentation {
    enum Sheet: String, Identifiable {
        case welcome, updated, bugReport
        var id: String { rawValue }
    }

    static let shared = LaunchPresentation()
    nonisolated static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    nonisolated static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    var sheet: Sheet?
    private var didPresent = false
    private(set) var didUpdate = false
    private let defaults: UserDefaults
    private let currentBuild: String

    init(defaults: UserDefaults = .standard, currentBuild: String = LaunchPresentation.build) {
        self.defaults = defaults
        self.currentBuild = currentBuild
    }

    func presentOnLaunch() {
        guard !didPresent else { return }
        didPresent = true
        let previousBuild = defaults.string(forKey: "launch.lastBuild")
        let expectedBuild = defaults.string(forKey: "launch.pendingUpdateBuild")
        let welcomeComplete = defaults.object(forKey: "launch.welcomeComplete") as? Bool
        let existingInstall = defaults.bool(forKey: "legacy.qbCredentialCleanupDone")
        if welcomeComplete == false || (welcomeComplete == nil && previousBuild == nil && expectedBuild == nil && !existingInstall) {
            defaults.set(false, forKey: "launch.welcomeComplete")
            sheet = .welcome
            return
        }
        // Persist the new build after the sheet is acknowledged so a quit
        // before the window appears does not consume the update notice.
        if (previousBuild.map { currentBuild.compare($0, options: .numeric) == .orderedDescending } ?? false)
            || (expectedBuild == currentBuild && previousBuild != currentBuild)
            || (previousBuild == nil && expectedBuild == nil && existingInstall && welcomeComplete == nil) {
            didUpdate = true
            sheet = .updated
        } else if previousBuild == nil {
            defaults.set(currentBuild, forKey: "launch.lastBuild")
        }
    }

    func finish() {
        if sheet == .welcome {
            defaults.set(true, forKey: "launch.welcomeComplete")
        }
        if sheet == .updated {
            defaults.removeObject(forKey: "launch.pendingUpdateBuild")
        }
        if sheet == .welcome || sheet == .updated {
            defaults.set(currentBuild, forKey: "launch.lastBuild")
        }
        sheet = nil
    }
}

struct WelcomeSheet: View {
    private enum Page: String, CaseIterable {
        case basics, permissions, tools, sharing
        var title: String {
            switch self {
            case .basics: "Welcome to Drift"
            case .permissions: "Permissions & Background"
            case .tools: "Make Drift work for you"
            case .sharing: "You’re ready"
            }
        }
    }

    @Bindable var model: ListViewModel
    let finish: () -> Void
    @Bindable private var app = AppSettings.shared
    @Bindable private var sharing = DriftTelemetry.shared
    @Bindable private var externalSearch = ExternalSearchSettings.shared
    @Bindable private var plugins = PluginsManager.shared
    @Bindable private var booster = BoosterSettings.shared
    @Bindable private var tunnel = TunnelService.shared
    @Bindable private var leech = LeechGuard.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @State private var page: Page = .basics
    @State private var detail: SetupDestination?
    @State private var milestones: Set<String> = []
    @State private var usage = DriftTelemetry.shared.usageEnabled
    @State private var diagnostics = DriftTelemetry.shared.diagnosticsEnabled
    @State private var skipped = false
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    @State private var folderWritable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(page.title).font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle).foregroundStyle(.secondary)
                }
                Spacer()
                if let icon = SettingsView.appIcon {
                    Image(nsImage: icon).resizable().frame(width: 54, height: 54)
                        .accessibilityHidden(true)
                }
            }
            Divider()
            Group {
                switch page {
                case .basics: basics
                case .permissions: permissions
                case .tools: tools
                case .sharing: sharingOptions
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            Divider()
            ZStack {
                HStack(spacing: 6) {
                    ForEach(Page.allCases, id: \.self) { step in
                        Capsule()
                            .fill(step == page ? Color.accentColor : Color.secondary.opacity(0.3))
                            .frame(width: step == page ? 16 : 6, height: 6)
                    }
                }
                .accessibilityHidden(true)

                HStack {
                    if page != .sharing {
                        Button("Skip Setup", action: skipSetup).keyboardShortcut(.cancelAction)
                    }
                    if page == .sharing {
                        Link(destination: DriftSupport.url) { Label("Support", systemImage: "heart") }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                    }
                    Spacer()
                    if page != .basics {
                        Button("Back") {
                            switch page {
                            case .basics: break
                            case .permissions: show(.basics)
                            case .tools: show(.permissions)
                            case .sharing: show(skipped ? .basics : .tools)
                            }
                        }
                    }
                    Button(page == .sharing ? "Start Using Drift" : "Continue") {
                        switch page {
                        case .basics: show(.permissions)
                        case .permissions: show(.tools)
                        case .tools: show(.sharing)
                        case .sharing:
                            sharing.setDiagnosticsEnabled(diagnostics)
                            sharing.setUsageEnabled(usage)
                            finish()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 660, height: 436)
        .tint(DesignSystem.Palette.accent)
        .interactiveDismissDisabled()
        .preferredColorScheme(app.appearance.colorScheme)
        .onAppear {
            if milestones.isEmpty {
                milestones.insert(Page.basics.rawValue)
            }
            refreshPermissionStates()
        }
        .sheet(item: $detail, onDismiss: openRequestedSettings) { destination in
            SetupDetailSheet(destination: destination, model: model)
        }
    }

    private var subtitle: String {
        switch page {
        case .basics: "Choose where downloads go, or bring over an existing library."
        case .permissions: "Grant macOS permissions Drift needs for alerts, folders, and background mode."
        case .tools: "Set up the tools you use. You can return to any of them in Settings."
        case .sharing: "Choose what to share and what to show in Drift."
        }
    }

    private var basics: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Download folder").font(.headline)
                    Text(app.defaultSavePath)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Choose Folder…", action: chooseDownloadFolder)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider().padding(.horizontal, 16)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Appearance").font(.headline)
                    Text("Match macOS or pick Light or Dark mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Picker("Appearance", selection: $app.appearance) {
                    ForEach(Appearance.allCases) { appearance in
                        Text(appearance == .system ? "System" : appearance.label).tag(appearance)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider().padding(.horizontal, 16)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import library").font(.headline)
                    Text("Bring over existing torrents from qBittorrent.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Import…") { detail = .migration }
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private var permissions: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "bell.badge.fill")
                    .font(.title3)
                    .foregroundStyle(notificationStatus == .authorized ? Color.accentColor : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Notifications").font(.headline)
                    Text("Get notified when downloads finish.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if notificationStatus == .authorized {
                    Label("Allowed", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                } else if notificationStatus == .denied {
                    Button("Open Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                } else {
                    Button("Allow") { requestNotificationPermission() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().padding(.horizontal, 16)

            HStack(spacing: 12) {
                Image(systemName: "folder.badge.person.crop")
                    .font(.title3)
                    .foregroundStyle(folderWritable ? Color.accentColor : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Folder Access").font(.headline)
                    Text("Save torrent files into \(app.defaultSavePath).")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if folderWritable {
                    Label("Ready", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                } else {
                    Button("Grant Access…") { chooseDownloadFolder() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().padding(.horizontal, 16)

            HStack(spacing: 12) {
                Image(systemName: "bolt.circle.fill")
                    .font(.title3)
                    .foregroundStyle(app.runInBackground ? Color.accentColor : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Run in Background").font(.headline)
                    Text("Keep transfers, menu bar, and global shortcuts active when closed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $app.runInBackground)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider().padding(.horizontal, 16)

            HStack(spacing: 12) {
                Image(systemName: "power.circle.fill")
                    .font(.title3)
                    .foregroundStyle(app.launchAtLogin ? Color.accentColor : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Start at Login").font(.headline)
                    Text("Automatically start Drift in the background when your Mac restarts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { app.launchAtLogin },
                    set: { app.setLaunchAtLogin($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private var tools: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            tool(.search, "magnifyingglass", "Connect a Jackett or Prowlarr indexer.")
            tool(.plugins, "puzzlepiece.extension", "Install recommended tracker, blocklist, or RSS plugins.")
            tool(.booster, "bolt.horizontal.circle", "Boost downloads using web seeds or HTTP mirrors.")
            tool(.protection, "shield.lefthalf.filled", "Set up the HTTP tunnel and choose peer rules.")
        }
    }

    private func isTileActive(_ destination: SetupDestination) -> Bool {
        switch destination {
        case .migration:
            false
        case .search:
            externalSearch.isConfigured
        case .plugins:
            app.rssEnabled || plugins.plugins.contains {
                ($0.id == "trackers-sync" && $0.enabled && $0.lastUpdated != nil)
                    || ($0.id == "ip-blocklist" && $0.enabled)
            }
        case .booster:
            booster.enabled
        case .protection:
            tunnel.enabled || leech.config.mode == .live
        }
    }

    private func tool(_ destination: SetupDestination, _ symbol: String, _ summary: String) -> some View {
        let active = isTileActive(destination)
        return Button {
            detail = destination
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(destination.title).font(.headline)
                        if active {
                            Text("On")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    .padding(.top, 4)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 92, maxHeight: .infinity, alignment: .leading)
            .background(
                active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(active ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.2), lineWidth: active ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sharingOptions: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share usage details").font(.headline)
                        Text("Helps us make Drift better.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $usage)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!sharing.usageAvailable && !usage)
                        .onChange(of: usage) { _, newValue in
                            sharing.setUsageEnabled(newValue)
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                Divider().padding(.horizontal, 14)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share crash and diagnostic reports").font(.headline)
                        Text("Helps us fix crashes and improve stability.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $diagnostics)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!sharing.diagnosticsAvailable && !diagnostics)
                        .onChange(of: diagnostics) { _, newValue in
                            sharing.setDiagnosticsEnabled(newValue)
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                Divider().padding(.horizontal, 14)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Statistics in Drift").font(.headline)
                        Text("Locally shows transfer charts and totals—never shared.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $app.statsEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            SetupIllustration(
                symbol: "chart.xyaxis.line",
                title: "Privacy & Stats",
                subtitle: "Opt-in & anonymous",
                showsChart: true
            )
            .frame(width: 184)
            .frame(maxHeight: .infinity)
        }
        .frame(height: 196)
    }

    private func skipSetup() {
        skipped = true
        show(.sharing)
    }

    private func show(_ next: Page) {
        milestones.insert(next.rawValue)
        if next == .tools { skipped = false }
        if next == .permissions { refreshPermissionStates() }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { page = next }
    }

    private func chooseDownloadFolder() {
        if let folder = chooseSetupFolder(prompt: "Choose Download Folder", currentPath: app.defaultSavePath) {
            app.defaultSavePath = folder.path
            refreshPermissionStates()
        }
    }

    private func refreshPermissionStates() {
        let expanded = NSString(string: app.defaultSavePath).expandingTildeInPath
        folderWritable = FileManager.default.isWritableFile(atPath: expanded)
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                notificationStatus = status
            }
        }
    }

    private func requestNotificationPermission() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        CompletionMonitor.shared.install()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            Task { @MainActor in
                CompletionMonitor.shared.refreshAuthorizationStatus()
                refreshPermissionStates()
            }
        }
    }

    private func openRequestedSettings() {
        if model.setupSettingsDestination != nil { openWindow(id: "settings") }
    }
}

private struct SetupIllustration: View {
    let symbol: String
    let title: String
    let subtitle: String
    let showsChart: Bool

    var body: some View {
        VStack(spacing: 12) {
            if showsChart {
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(Array([18, 32, 24, 46, 36, 56, 48].enumerated()), id: \.offset) { _, height in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.accentColor.gradient)
                            .frame(width: 12, height: CGFloat(height))
                    }
                }
                .frame(height: 58, alignment: .bottom)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 48, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                    .frame(height: 58)
            }
            VStack(spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
    }
}

struct UpdatedSheet: View {
    let finish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("What’s New in Drift", systemImage: "sparkles")
                .font(.title.bold()).accessibilityAddTraits(.isHeader)
            Text("Version \(LaunchPresentation.version) is installed.")
                .foregroundStyle(.secondary)
            Link("View Release Notes", destination: URL(string: "https://github.com/Harshsanket/drift/releases")!)
            HStack {
                Link(destination: DriftSupport.url) { Label("Support", systemImage: "heart") }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Continue", action: finish)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440)
        .interactiveDismissDisabled()
    }
}

enum SetupDestination: String, Identifiable {
    case migration, search, plugins, booster, protection
    var id: String { rawValue }
    var title: String {
        switch self {
        case .migration: "Import from qBittorrent"
        case .search: "Search Integration"
        case .plugins: "Recommended Plugins"
        case .booster: "Connection Booster"
        case .protection: "Tunnel & Peer Protection"
        }
    }
}

@MainActor
func chooseSetupFolder(prompt: String, currentPath: String = "") -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = prompt
    if !currentPath.isEmpty {
        panel.directoryURL = URL(fileURLWithPath: NSString(string: currentPath).expandingTildeInPath)
    }
    return panel.runModal() == .OK ? panel.url : nil
}
