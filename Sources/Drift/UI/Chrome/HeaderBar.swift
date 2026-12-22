// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

// MARK: - Shared chrome surface

/// The single Liquid Glass surface shared by every piece of window chrome, so
/// the header and the floating status bar read as one design. This is the
/// system material, so it adapts to the appearance, the window's active state
/// and the Reduce Transparency setting on its own.
extension View {
    func capsuleSurface() -> some View {
        glassEffect(.regular, in: Capsule(style: .continuous))
    }
}

/// Shared style for the circular header controls: uniform hit target, subtle
/// hover fill, pressed highlight and a dimmed disabled state.
struct CapsuleIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CapsuleIconButtonBody(configuration: configuration)
    }
}

private struct CapsuleIconButtonBody: View {
    let configuration: CapsuleIconButtonStyle.Configuration

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .font(.system(size: DesignSystem.Metrics.iconSize, weight: .medium))
            .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            .frame(
                width: DesignSystem.Metrics.controlHeight,
                height: DesignSystem.Metrics.controlHeight
            )
            .background {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(highlight))
            }
            .capsuleSurface()
            .contentShape(Capsule(style: .continuous))
            .onHover { hovering in
                guard isEnabled else { return }
                isHovering = hovering
            }
            .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    private var highlight: Double {
        guard isEnabled else { return 0 }
        if configuration.isPressed { return 0.16 }
        return isHovering ? 0.09 : 0
    }
}

/// A single circular control in the header.
struct CapsuleIconButton: View {
    let systemImage: String
    let title: String
    var help: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(CapsuleIconButtonStyle())
        .help(help ?? title)
        .accessibilityLabel(title)
    }
}

// MARK: - Titlebar trailing: separated action controls

/// The ChatGPT-style action cluster: each control owns its own translucent
/// capsule, and only Pause/Resume share one container as a logical pair.
struct HeaderTrailingControls: View {
    @Bindable var model: ListViewModel
    /// Width of the titlebar row, used to keep the controls responsive.
    let availableWidth: CGFloat
    @FocusState.Binding var filterFocused: Bool

    var body: some View {
        let fit = HeaderFit(width: availableWidth)
        HStack(spacing: DesignSystem.Metrics.controlGap) {
            // Add Torrent — disabled until a connection exists: adds go to
            // engine, so there is nothing to add to while disconnected.
            CapsuleIconButton(
                systemImage: "plus",
                title: "Add Torrent",
                help: model.isConnected
                    ? "Add torrent"
                    : "Available when Drift finishes starting",
                action: { model.showAddSheet = true }
            )
            .disabled(!model.isConnected)

            TransportControls(model: model)

            PrivacyShield(model: model)

            FilterField(
                text: $model.searchText,
                isFocused: $filterFocused,
                width: fit.filterWidth,
                collapseDetails: { model.collapseDetailsFromOutsideClick() }
            )

            MoreOptionsMenu(model: model)

            if fit.showsInfoButton {
                CapsuleIconButton(
                    systemImage: model.detailsCollapsed ? "info.circle" : "info.circle.fill",
                    title: model.detailsCollapsed ? "Expand details" : "Collapse details",
                    action: {
                        writeProbeLog("[ui] header info button")
                        model.toggleDetails()
                    }
                )
                .disabled(!model.canExpandDetails)
            }
        }
        .padding(.trailing, DesignSystem.Metrics.headerTrailing)
        .frame(height: DesignSystem.Metrics.headerHeight)
    }
}

/// Chooses how much room the header actions take as the window narrows.
/// The filter field stays available at every width; the secondary details
/// toggle folds back into the existing More Options menu when space runs out.
struct HeaderFit {
    let filterWidth: CGFloat
    let showsInfoButton: Bool

    init(width: CGFloat) {
        switch width {
        case ..<440:
            filterWidth = 80
            showsInfoButton = false
        case ..<520:
            filterWidth = 100
            showsInfoButton = false
        case ..<680:
            filterWidth = 130
            showsInfoButton = true
        case ..<840:
            filterWidth = 160
            showsInfoButton = true
        default:
            filterWidth = 180
            showsInfoButton = true
        }
    }
}

// MARK: - Pause / Resume pair

/// A single compact capsule holding two independently interactive segments.
private struct TransportControls: View {
    let model: ListViewModel

    var body: some View {
        HStack(spacing: 0) {
            segment(
                systemImage: "pause.fill",
                title: "Pause all",
                help: "Pause all",
                enabled: model.canPauseAll
            ) {
                model.pauseAll()
            }
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: DesignSystem.Metrics.hairline, height: 13)
            segment(
                systemImage: "play.fill",
                title: "Resume all",
                help: "Resume all",
                enabled: model.canResumeAll
            ) {
                model.resumeAll()
            }
        }
        .capsuleSurface()
        .clipShape(Capsule(style: .continuous))
    }

    private func segment(
        systemImage: String,
        title: String,
        help: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: DesignSystem.Metrics.iconSize, weight: .medium))
                .frame(
                    width: DesignSystem.Metrics.controlHeight,
                    height: DesignSystem.Metrics.controlHeight
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(TransportSegmentStyle())
        .help(help)
        .accessibilityLabel(title)
        .disabled(!enabled)
    }
}

/// Hover/pressed fill for a segment inside the shared capsule. Square edges are
/// clipped away by the capsule, so the highlight reads as a native segment.
private struct TransportSegmentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TransportSegment(configuration: configuration)
    }
}

private struct TransportSegment: View {
    let configuration: TransportSegmentStyle.Configuration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            .background { Color.primary.opacity(highlight) }
            .onHover { hovering in
                guard isEnabled else { return }
                isHovering = hovering
            }
            .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    private var highlight: Double {
        guard isEnabled else { return 0 }
        if configuration.isPressed { return 0.16 }
        return isHovering ? 0.09 : 0
    }
}

// MARK: - Privacy shield

/// Shows the current tunnel privacy state, lets the user start/stop the tunnel,
/// and runs a live leak check when connected.
private struct PrivacyShield: View {
    let model: ListViewModel
    @Bindable private var tunnel = TunnelService.shared
    @Environment(\.openWindow) private var openWindow
    @State private var isChecking = false
    @State private var showsSetupPopover = false
    @State private var hasProfile = false
    @State private var prerequisiteFailure: TunnelService.PrerequisiteFailure?
    @State private var actionError: String?

    private var notSetUp: Bool {
        tunnel.phase != .up && (!hasProfile || prerequisiteFailure == .missingProfile)
    }

    private var isActiveOrStarting: Bool {
        tunnel.phase == .up || tunnel.phase == .starting || tunnel.isStarting
    }

    var body: some View {
        let state = IPLeakProbe.shared.state
        let busy = isChecking || tunnel.isStarting || tunnel.phase == .starting
        Button(action: handleShieldTap) {
            ZStack {
                Image(systemName: shieldIcon(for: state))
                    .foregroundStyle(shieldColor(for: state))
                    .opacity(busy ? 0.35 : 1)
                ProgressView()
                    .controlSize(.mini)
                    .opacity(busy ? 1 : 0)
            }
        }
        .buttonStyle(CapsuleIconButtonStyle())
        .help(shieldHelp(for: state))
        .accessibilityLabel("Tunnel toggle")
        .accessibilityValue(busy ? "Working" : (notSetUp ? "Not set up" : tunnel.phase.label))
        .accessibilityIdentifier("header.tunnel-privacy")
        .task {
            await refreshPrerequisites()
        }
        .onChange(of: tunnel.phase) { _, _ in
            Task { await refreshPrerequisites() }
        }
        .popover(isPresented: $showsSetupPopover) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: shieldIcon(for: state))
                        .foregroundStyle(shieldColor(for: state))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(popoverTitle)
                            .font(.headline)
                        Text(notSetUp ? "Setup required" : tunnel.phase.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(popoverDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let actionError {
                    Label(actionError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button(notSetUp ? "Set Up Tunnel…" : "Open Tunnel Settings…") {
                        showsSetupPopover = false
                        model.tunnelSettingsRequest += 1
                        openWindow(id: "settings")
                    }
                    .buttonStyle(.borderedProminent)

                    if !notSetUp {
                        Spacer()
                        Button("Retry") {
                            showsSetupPopover = false
                            startTunnel()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding()
            .frame(width: 295, alignment: .leading)
            .task(id: showsSetupPopover) {
                guard showsSetupPopover else { return }
                await refreshPrerequisites()
            }
        }
    }

    private func handleShieldTap() {
        actionError = nil
        if VPNProtection.shared.mode == .system {
            model.tunnelSettingsRequest += 1
            openWindow(id: "settings")
            return
        }
        if isActiveOrStarting {
            tunnel.stopTunnel()
            return
        }
        Task {
            await refreshPrerequisites()
            if prerequisiteFailure != nil {
                showsSetupPopover = true
                return
            }
            startTunnel()
        }
    }

    private func shieldHelp(for state: IPLeakProbe.PrivacyState) -> String {
        if VPNProtection.shared.mode == .system { return "System VPN · Open protection settings" }
        if notSetUp {
            return "Tunnel not set up — Click to configure a WireGuard profile"
        }
        if let prerequisiteFailure {
            return prerequisiteFailure.userMessage
        }
        switch tunnel.phase {
        case .up:
            let traffic = "↓\(Self.formatBytes(tunnel.receivedBytes)) ↑\(Self.formatBytes(tunnel.sentBytes))"
            return "Tunnel ON (\(state.shortLabel) · \(traffic)) — Click to stop and keep transfers blocked"
        case .starting:
            return "Tunnel starting… — Click to stop"
        case .down(let reason):
            return "Tunnel down (\(reason)) — Click to retry"
        case .disabled, .needsElevation:
            return "Tunnel OFF — Click to start and route Drift traffic"
        }
    }

    private var popoverTitle: String {
        if notSetUp { return "Tunnel Not Set Up" }
        if case .helperMissing = prerequisiteFailure { return "Tunnel Unavailable" }
        if case .invalidProfile = prerequisiteFailure { return "Invalid Profile" }
        return "Tunnel Failed to Start"
    }

    private var popoverDetail: String {
        if let prerequisiteFailure, tunnel.phase != .up {
            return prerequisiteFailure.userMessage
        }
        if let actionError {
            return actionError
        }
        return "Check your WireGuard profile and admin elevation permissions in Tunnel Settings."
    }

    private func refreshPrerequisites() async {
        let failure = await tunnel.checkPrerequisites()
        prerequisiteFailure = failure
        hasProfile = failure != .missingProfile
    }

    private func shieldIcon(for state: IPLeakProbe.PrivacyState) -> String {
        if VPNProtection.shared.blocked { return "exclamationmark.shield.fill" }
        if VPNProtection.shared.mode == .system { return "shield.fill" }
        if notSetUp {
            return "shield.slash"
        }
        if prerequisiteFailure != nil && tunnel.phase != .up {
            return "exclamationmark.shield.fill"
        }
        switch tunnel.phase {
        case .up:
            switch state {
            case .unusualRoute, .refusingAllTraffic: return "exclamationmark.shield.fill"
            default: return "shield.fill"
            }
        case .down:
            return "exclamationmark.shield.fill"
        case .disabled, .needsElevation, .starting:
            return "shield"
        }
    }

    private func shieldColor(for state: IPLeakProbe.PrivacyState) -> Color {
        if VPNProtection.shared.blocked { return .orange }
        if VPNProtection.shared.mode == .system { return .blue }
        if notSetUp {
            return .gray
        }
        if prerequisiteFailure != nil && tunnel.phase != .up {
            return .orange
        }
        switch tunnel.phase {
        case .up:
            switch state {
            case .verifiedProtected: return .green
            case .unusualRoute, .refusingAllTraffic: return .orange
            default: return .blue
            }
        case .down:
            return .orange
        case .starting:
            return .blue
        case .needsElevation, .disabled:
            return .secondary
        }
    }

    private func startTunnel() {
        actionError = nil
        Task {
            let outcome = await tunnel.startFromSavedProfile()
            await refreshPrerequisites()
            switch outcome {
            case .started:
                hasProfile = true
                if tunnel.phase == .up { runCheck() }
            case .missingProfile:
                hasProfile = false
                showsSetupPopover = true
            case .failed(let reason):
                actionError = reason
                showsSetupPopover = true
            }
        }
    }

    private func runCheck() {
        guard !isChecking else { return }
        isChecking = true
        let phase = tunnel.phase
        Task { @MainActor in
            await IPLeakProbe.shared.runLiveCheck(phase: phase)
            isChecking = false
        }
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
}

// MARK: - Filter field

/// Separate, horizontally elongated search capsule with compact internal padding.
private struct FilterField: View {
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    let width: CGFloat
    var collapseDetails: () -> Void = {}

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: DesignSystem.Metrics.searchIconSize, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField("Filter", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: DesignSystem.Metrics.searchIconSize))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("Clear filter")
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: DesignSystem.Metrics.controlHeight)
        .capsuleSurface()
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(Color.accentColor.opacity(isFocused ? 0.8 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .contentShape(Capsule(style: .continuous))
        .onTapGesture {
            isFocused = true
            collapseDetails()
        }
    }
}

// MARK: - More options

/// Ellipsis menu kept as its own circular control. Still owns the details and
/// column toggles, so nothing becomes unreachable at narrow widths.
private struct MoreOptionsMenu: View {
    @Bindable var model: ListViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Toggle("Details Panel", isOn: Binding(
                get: { !model.detailsCollapsed },
                set: { newValue in
                    if newValue == model.detailsCollapsed {
                        model.toggleDetails()
                    }
                }
            ))
            .disabled(!model.canExpandDetails)

            Divider()

            Toggle("Show Categories", isOn: $model.showCategories)
            Toggle("Show Tags", isOn: $model.showTags)

            Divider()

            Menu("Columns") {
                Toggle("Status", isOn: columnVisibility("status"))
                Toggle("Progress", isOn: columnVisibility("progress"))
                Toggle("Size", isOn: columnVisibility("size"))
                Toggle("DL", isOn: columnVisibility("downloadSpeed"))
                Toggle("UP", isOn: columnVisibility("uploadSpeed"))
                Toggle("ETA", isOn: columnVisibility("eta"))
                Divider()
                Toggle("Seeds", isOn: columnVisibility("seeds"))
                Toggle("Peers", isOn: columnVisibility("peers"))
                Toggle("Ratio", isOn: columnVisibility("ratio"))
                Toggle("Added", isOn: columnVisibility("addedOn"))
                Toggle("Category", isOn: columnVisibility("category"))
                Toggle("Tags", isOn: columnVisibility("tags"))
            }

            Divider()

            Button {
                openWindow(id: "settings")
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .help("Settings")

        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(CapsuleIconButtonStyle())
        .menuIndicator(.hidden)
        .help("More options")
        .accessibilityLabel("More options")
    }

    private func columnVisibility(_ id: String) -> Binding<Bool> {
        Binding(
            get: { model.columnCustomization[visibility: id] != .hidden },
            set: { model.columnCustomization[visibility: id] = $0 ? .visible : .hidden }
        )
    }
}
