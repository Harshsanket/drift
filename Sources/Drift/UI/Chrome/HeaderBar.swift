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
    @State private var showsStatus = false
    @State private var hasProfile = true
    @State private var actionError: String?

    var body: some View {
        let state = IPLeakProbe.shared.state
        let busy = isChecking || tunnel.isStarting || tunnel.phase == .starting
        Button {
            showsStatus.toggle()
        } label: {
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
        .help("\(tunnel.phase.label) — \(state.detail)")
        .accessibilityLabel("Tunnel status")
        .accessibilityValue(busy ? "Working" : state.shortLabel)
        .accessibilityIdentifier("header.tunnel-privacy")
        .popover(isPresented: $showsStatus) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: shieldIcon(for: state))
                        .foregroundStyle(shieldColor(for: state))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isChecking ? "Checking tunnel…" : tunnel.phase.label)
                            .font(.headline)
                        Text(state.shortLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(state.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if tunnel.phase == .up {
                    HStack(spacing: 6) {
                        Text(tunnel.deviceName ?? "utun")
                        Text("·")
                        Text("↓\(Self.formatBytes(tunnel.receivedBytes)) ↑\(Self.formatBytes(tunnel.sentBytes))")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                Divider()

                Toggle("Route Drift traffic through tunnel", isOn: $tunnel.enabled)
                    .font(.callout)

                if let actionError {
                    Label(actionError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if !hasProfile && tunnel.phase != .up {
                    Text("No WireGuard profile saved yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if tunnel.phase == .up {
                        Button("Stop Tunnel") {
                            actionError = nil
                            tunnel.stopTunnel()
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                        Button("Check Again", action: runCheck)
                            .disabled(isChecking)
                    } else if tunnel.isStarting || tunnel.phase == .starting {
                        ProgressView("Starting…")
                            .controlSize(.small)
                        Spacer()
                        Button("Stop") {
                            tunnel.stopTunnel()
                        }
                    } else if !hasProfile {
                        Button("Open Tunnel Settings…") {
                            showsStatus = false
                            model.tunnelSettingsRequest += 1
                            openWindow(id: "settings")
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Start Tunnel…") {
                            startTunnel()
                        }
                        .buttonStyle(.borderedProminent)
                        Spacer()
                        Button("Settings…") {
                            showsStatus = false
                            model.tunnelSettingsRequest += 1
                            openWindow(id: "settings")
                        }
                    }
                }
            }
            .padding()
            .frame(width: 295, alignment: .leading)
            .task(id: showsStatus) {
                guard showsStatus else { return }
                actionError = nil
                hasProfile = await tunnel.hasStoredProfile()
                if tunnel.phase == .up {
                    runCheck()
                }
            }
        }
    }

    private func shieldIcon(for state: IPLeakProbe.PrivacyState) -> String {
        switch tunnel.phase {
        case .up:
            switch state {
            case .unusualRoute, .refusingAllTraffic: return "exclamationmark.shield.fill"
            default: return "shield.fill"
            }
        case .down:
            return "exclamationmark.shield.fill"
        case .disabled, .needsElevation, .starting:
            return tunnel.enabled ? "shield" : "shield.slash"
        }
    }

    private func shieldColor(for state: IPLeakProbe.PrivacyState) -> Color {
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
        case .needsElevation:
            return .blue
        case .disabled:
            return .gray
        }
    }

    private func startTunnel() {
        actionError = nil
        Task {
            let outcome = await tunnel.startFromSavedProfile()
            switch outcome {
            case .started:
                hasProfile = true
                if tunnel.phase == .up { runCheck() }
            case .missingProfile:
                hasProfile = false
                actionError = "Add a WireGuard profile in Settings first."
            case .failed(let reason):
                actionError = reason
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
                Toggle("Time", isOn: columnVisibility("timeActive"))
                Toggle("Category", isOn: columnVisibility("category"))
                Toggle("Tags", isOn: columnVisibility("tags"))
                Toggle("Ratio", isOn: columnVisibility("ratio"))
                Toggle("Added", isOn: columnVisibility("addedOn"))
                Toggle("Seeds", isOn: columnVisibility("seeds"))
                Toggle("Peers", isOn: columnVisibility("peers"))
                Toggle("Availability", isOn: columnVisibility("availability"))
                Toggle("Downloaded", isOn: columnVisibility("downloaded"))
                Toggle("Uploaded", isOn: columnVisibility("uploaded"))
                Toggle("Save Path", isOn: columnVisibility("savePath"))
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
