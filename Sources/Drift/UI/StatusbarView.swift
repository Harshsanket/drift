// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The content of the floating status bar: internet status on the left,
/// global transfer speeds on the right, in a single balanced row. The
/// surrounding Liquid Glass surface is supplied by the expanding footer in
/// `ContentView`.
struct StatusbarView: View {
    let model: ListViewModel
    @State private var reachability = InternetReachability()

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.lg) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                internetIndicator
                    .help(reachability.status.label)
                    .accessibilityLabel(reachability.status.label)
                    .accessibilityIdentifier("dock.internet-status")
                alternativeSpeedButton
                contextSection
            }

            Spacer(minLength: DesignSystem.Spacing.md)

            HStack(spacing: DesignSystem.Spacing.lg) {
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
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .frame(maxWidth: .infinity, minHeight: DesignSystem.Metrics.statusBarHeight)
        .task { await reachability.monitorConnection() }
    }

    @ViewBuilder
    private var contextSection: some View {
        if model.showSearchPane {
            searchContextControls
        } else if model.showRSSPane {
            rssContextControls
        } else if model.showStatsPane {
            statsContextControls
        } else {
            torrentListContextControls
        }
    }

    private var searchContextControls: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Text(
                "\(model.searchResults.count) result\(model.searchResults.count == 1 ? "" : "s")"
                    + (model.searchRunning ? " · searching" : "")
            )
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .accessibilityIdentifier("dock.search-count")

            Button("Clear") {
                model.clearSearchResults()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(model.searchResults.isEmpty && !model.searchRunning)
            .accessibilityIdentifier("dock.search-clear")
        }
    }

    private var rssContextControls: some View {
        let rss = RSSManager.shared
        return HStack(spacing: DesignSystem.Spacing.sm) {
            Text("\(rss.feeds.count) feed\(rss.feeds.count == 1 ? "" : "s") · \(rss.totalUnreadCount) unread")
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Button("Refresh") {
                Task { await rss.refreshAllFeeds() }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(rss.refreshing || rss.feeds.isEmpty)
        }
    }

    private var statsContextControls: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Text("\(model.torrents.count) torrent\(model.torrents.count == 1 ? "" : "s") · \(model.count(for: .downloading)) DL · \(model.count(for: .seeding)) UP")
                .foregroundStyle(.secondary)
                .monospacedDigit()

            if model.isConnected, let stats = model.statistics, stats.freeSpaceOnDisk > 0 {
                Text("· " + DesignSystem.Format.size(stats.freeSpaceOnDisk) + " free")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
    }

    @ViewBuilder
    private var torrentListContextControls: some View {
        if !model.detailsCollapsed,
           let general = model.selectedDetails?.general,
           general.piecesTotal > 0 {
            pieces(general)
        } else if model.isConnected,
                  let stats = model.statistics,
                  stats.freeSpaceOnDisk > 0 {
            Text(DesignSystem.Format.size(stats.freeSpaceOnDisk) + " free")
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .help("Free space on disk")
        }
        transientChips
    }

    private func pieces(_ general: GeneralInfo) -> some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Text("Pieces")
                .foregroundStyle(.secondary)
            ProgressView(
                value: Double(general.piecesHave),
                total: Double(max(general.piecesTotal, 1))
            )
            .progressViewStyle(.linear)
            .tint(DesignSystem.Palette.accent)
            .frame(width: 140)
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
        // Keyed on the counts, not the whole torrent churn: chips grow in and
        // dissolve out only when the states start/end.
        .animation(.spring(duration: 0.45, bounce: 0.25), value: [checking, moving])
    }

    @ViewBuilder
    private func activityChip(_ status: TorrentStatus, count: Int) -> some View {
        if let name = model.leadingName(for: status) {
            HStack(spacing: 4) {
                Image(systemName: status.systemImage)
                Text(status.label)
                    .fontWeight(.medium)
                Text(name)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
            .foregroundStyle(status.tint)
            .frame(maxWidth: 320, alignment: .leading)
            .help("\(count) torrent\(count == 1 ? "" : "s") \(status.label.lowercased()) in the engine right now")
        }
    }

    @ViewBuilder
    private var internetIndicator: some View {
        switch reachability.status {
        case .online:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(DesignSystem.Palette.seeding)
        case .checking:
            Image(systemName: "circle.dotted")
                .foregroundStyle(.secondary)
        case .offline:
            Image(systemName: "wifi.slash")
                .foregroundStyle(.secondary)
        }
    }

    private var alternativeSpeedButton: some View {
        let speed = SpeedSettings.shared
        let title = speed.alternativeEnabled ? "Use standard speed limits" : "Use alternative speed limits"
        return Button(action: model.toggleAlternativeSpeed) {
            Image(systemName: speed.alternativeEnabled ? "tortoise.fill" : "tortoise")
                .foregroundStyle(speed.alternativeEnabled ? DesignSystem.Palette.accent : .secondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!speed.loaded)
        .help(speed.errorMessage ?? title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(speed.alternativeEnabled ? .isSelected : [])
        .accessibilityIdentifier("dock.alternative-speed")
    }

    private func speed(_ title: String, systemImage: String, value: Int64, tint: Color) -> some View {
        let style: AnyShapeStyle = value > 0 ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary)
        return HStack(spacing: DesignSystem.Spacing.xs) {
            Image(systemName: systemImage)
                .foregroundStyle(style)
            Text(DesignSystem.Format.speed(value))
                .monospacedDigit()
                .foregroundStyle(style)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(DesignSystem.Format.speed(value))
        .help(title)
    }
}
