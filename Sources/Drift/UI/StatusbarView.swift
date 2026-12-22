// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The content of the floating status bar: left-aligned control icons and
/// dynamic context info on the left, global transfer speeds on the right.
struct StatusbarView: View {
    let model: ListViewModel
    @Bindable private var tunnel = TunnelService.shared
    @Environment(\.openWindow) private var openWindow
    @State private var downloadCycleIndex = 0
    @State private var hoveringTurtle = false

    private var activeDownloads: [TorrentSummary] {
        model.torrents.filter { $0.status == .downloading }
    }

    var body: some View {
        let activeIDs = activeDownloads.map(\.id)
        HStack(spacing: DesignSystem.Spacing.lg) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                alternativeSpeedButton
                if tunnel.enabled || tunnel.phase != .disabled || VPNProtection.shared.mode == .system {
                    shieldDockButton
                }
                if hoveringTurtle {
                    let settings = SpeedSettings.shared
                    let limits = settings.alternativeEnabled ? "On" : "Off"
                    Text("Alternative speed · \(limits)   ↓ \(alternativeRate(settings.alternativeDownloadLimit))   ↑ \(alternativeRate(settings.alternativeUploadLimit))")
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                } else {
                    contextSection
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if model.showSearchPane {
                Button("Clear") {
                    model.clearSearchResults()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.searchResults.isEmpty && !model.searchRunning)
                .accessibilityIdentifier("dock.search-clear")
                .fixedSize(horizontal: true, vertical: false)
            } else if model.showRSSPane {
                let rss = RSSManager.shared
                Button("Refresh") {
                    Task { await rss.refreshAllFeeds() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(rss.refreshing || rss.feeds.isEmpty)
                .accessibilityIdentifier("dock.rss-refresh")
                .fixedSize(horizontal: true, vertical: false)
            } else {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    speed(
                        "Download speed", systemImage: "arrow.down",
                        value: model.globalDownloadSpeed,
                        tint: DesignSystem.Palette.downloading
                    )
                    speed(
                        "Upload speed", systemImage: "arrow.up",
                        value: model.globalUploadSpeed,
                        tint: DesignSystem.Palette.seeding
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(.body)
        .lineLimit(1)
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .frame(maxWidth: .infinity, minHeight: DesignSystem.Metrics.statusBarHeight)
        .task(id: activeIDs) {
            if downloadCycleIndex >= activeDownloads.count {
                downloadCycleIndex = 0
            }
            guard activeDownloads.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled, !activeDownloads.isEmpty else { break }
                downloadCycleIndex = (downloadCycleIndex + 1) % activeDownloads.count
            }
        }
    }

    @ViewBuilder
    private var contextSection: some View {
        if model.showSearchPane {
            searchContextControls
        } else if model.showRSSPane {
            rssContextControls
        } else {
            torrentListContextControls
        }
    }

    private var searchContextControls: some View {
        Label {
            Text(
                "\(model.searchResults.count) result\(model.searchResults.count == 1 ? "" : "s")"
                    + (model.searchRunning ? " · searching" : "")
            )
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .accessibilityIdentifier("dock.search-count")
        } icon: {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
        }
    }

    private var rssContextControls: some View {
        let rss = RSSManager.shared
        return Label {
            Text("\(rss.feeds.count) feed\(rss.feeds.count == 1 ? "" : "s") · \(rss.totalUnreadCount) unread")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        } icon: {
            Image(systemName: "dot.radiowaves.up.forward")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var torrentListContextControls: some View {
        let downloading = activeDownloads
        if !downloading.isEmpty {
            let safeIndex = downloadCycleIndex % downloading.count
            let active = downloading[safeIndex]
            activeDownloadRow(active, index: safeIndex, total: downloading.count)
            transientChips
        } else if !model.detailsCollapsed,
                  let general = model.selectedDetails?.general,
                  general.piecesTotal > 0 {
            pieces(general)
            transientChips
        } else {
            transientChips
            if model.isConnected,
               let stats = model.statistics,
               stats.freeSpaceOnDisk > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "internaldrive")
                        .foregroundStyle(.tertiary)
                    Text(DesignSystem.Format.size(stats.freeSpaceOnDisk) + " free")
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                .help("Free space on disk")
            }
        }
    }

    private func activeDownloadRow(_ torrent: TorrentSummary, index: Int, total: Int) -> some View {
        let shortName = Self.truncatedName(torrent.name, maxChars: 28)
        let downloaded = DesignSystem.Format.size(max(0, torrent.completedBytes))
        let progressText = torrent.size > 0
            ? "\(downloaded) / \(DesignSystem.Format.size(torrent.size))"
            : downloaded
        return HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(DesignSystem.Palette.downloading)
            Text(shortName)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
            Text("· \(progressText)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
            if total > 1 {
                Text("(\(index + 1)/\(total))")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .help("\(torrent.name) — \(progressText) complete")
        .accessibilityIdentifier("dock.active-download")
    }

    private func pieces(_ general: GeneralInfo) -> some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Image(systemName: "square.grid.3x3")
                .foregroundStyle(.secondary)
            Text("Pieces")
                .foregroundStyle(.secondary)
            ProgressView(
                value: Double(general.piecesHave),
                total: Double(max(general.piecesTotal, 1))
            )
            .progressViewStyle(.linear)
            .tint(DesignSystem.Palette.accent)
            .frame(maxWidth: 140)
            Text("\(general.piecesHave) / \(general.piecesTotal)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .help("Pieces downloaded for the selected torrent")
    }

    private var transientChips: some View {
        let checking = model.count(for: .checking)
        let moving = model.count(for: .moving)
        return HStack(spacing: DesignSystem.Spacing.sm) {
            if checking > 0 {
                activityChip(.checking, count: checking)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.7, anchor: .leading)
                            .combined(with: .opacity),
                        removal: .opacity.combined(with: .scale(scale: 0.8, anchor: .leading))
                    ))
            }
            if moving > 0 {
                activityChip(.moving, count: moving)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.7, anchor: .leading)
                            .combined(with: .opacity),
                        removal: .opacity.combined(with: .scale(scale: 0.8, anchor: .leading))
                    ))
            }
        }
        .animation(.spring(duration: 0.45, bounce: 0.25), value: [checking, moving])
    }

    @ViewBuilder
    private func activityChip(_ status: TorrentStatus, count: Int) -> some View {
        if let name = model.leadingName(for: status) {
            HStack(spacing: 4) {
                Image(systemName: status.systemImage)
                Text(status.label)
                    .fontWeight(.medium)
                Text(Self.truncatedName(name, maxChars: 24))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(status.tint)
            .frame(maxWidth: 300, alignment: .leading)
            .help("\(count) torrent\(count == 1 ? "" : "s") \(status.label.lowercased()) in the engine right now")
        }
    }

    private var shieldDockButton: some View {
        let icon: String
        let color: Color
        let label: String
        if VPNProtection.shared.blocked {
            icon = "exclamationmark.shield.fill"
            color = .orange
            label = "VPN transfers paused"
        } else if VPNProtection.shared.mode == .system {
            icon = "shield.fill"
            color = DesignSystem.Palette.accent
            label = "System VPN"
        } else {
        switch tunnel.phase {
        case .up:
            let leakState = IPLeakProbe.shared.state
            if case .verifiedProtected = leakState {
                icon = "shield.fill"
                color = DesignSystem.Palette.seeding
                label = "Tunnel protected"
            } else {
                icon = "shield.fill"
                color = DesignSystem.Palette.accent
                label = "Tunnel connected"
            }
        case .starting:
            icon = "shield"
            color = DesignSystem.Palette.accent
            label = "Tunnel starting"
        case .down:
            icon = "exclamationmark.shield.fill"
            color = .orange
            label = tunnel.phase.label
        case .needsElevation, .disabled:
            icon = "shield"
            color = .secondary
            label = "Tunnel enabled (not connected)"
        }
        }
        return Button {
            model.tunnelSettingsRequest += 1
            openWindow(id: "settings")
        } label: {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("dock.tunnel-shield")
    }

    private func alternativeRate(_ limit: Int64) -> String {
        limit == 0 ? "Unlimited" : DesignSystem.Format.speed(limit * 1024)
    }

    private var alternativeSpeedButton: some View {
        let speed = SpeedSettings.shared
        let altDL = alternativeRate(speed.alternativeDownloadLimit)
        let altUL = alternativeRate(speed.alternativeUploadLimit)
        let stateLabel = speed.networkAlternative ? "Alternative limits active for this network" : speed.alternativeEnabled
            ? "Alternative speed limits ON (↓ \(altDL) · ↑ \(altUL)) — Click for standard limits"
            : "Alternative speed limits OFF (Alt: ↓ \(altDL) · ↑ \(altUL)) — Click to limit speeds"
        return Button(action: model.toggleAlternativeSpeed) {
            Image(systemName: speed.alternativeEnabled || speed.networkAlternative ? "tortoise.fill" : "tortoise")
                .foregroundStyle(speed.alternativeEnabled || speed.networkAlternative ? DesignSystem.Palette.accent : (hoveringTurtle ? .primary : .secondary))
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoveringTurtle ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveringTurtle = $0 }
        .disabled(!speed.loaded || speed.networkAlternative)
        .help(speed.errorMessage ?? stateLabel)
        .accessibilityLabel(stateLabel)
        .accessibilityAddTraits(speed.alternativeEnabled ? .isSelected : [])
        .accessibilityIdentifier("dock.alternative-speed")
    }

    private func speed(_ title: String, systemImage: String, value: Int64, tint: Color) -> some View {
        let activeStyle: AnyShapeStyle = value > 0 ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary)
        return HStack(spacing: 2) {
            Image(systemName: systemImage)
                .foregroundStyle(activeStyle)
            Text(DesignSystem.Format.speed(value))
                .monospacedDigit()
                .foregroundStyle(activeStyle)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(DesignSystem.Format.speed(value))
        .help(title)
    }

    private static func truncatedName(_ name: String, maxChars: Int) -> String {
        guard name.count > maxChars else { return name }
        return String(name.prefix(max(1, maxChars - 1))) + "…"
    }
}
