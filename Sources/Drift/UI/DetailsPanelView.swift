// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct DetailsPanelView: View {
    @Bindable var model: ListViewModel
    @Bindable private var downloads = DownloadCenter.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                if let torrent = model.selectedTorrent {
                    Circle()
                        .fill(torrent.status.tint)
                        .frame(width: 7, height: 7)
                }

                MarqueeTitle(
                    text: model.selectedTorrent?.name ?? "No selection",
                    isPlaceholder: model.selectedTorrent == nil
                )
                .frame(maxWidth: .infinity, alignment: .leading)

                if model.selectedIDs.count > 1 {
                    Text("\(model.selectedIDs.count) selected")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.quaternary))
                        .fixedSize()
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignSystem.Spacing.xs) {
                        actionButton("Boost", systemImage: "bolt.horizontal.fill", help: boostHelp,
                                     disabled: !canBoost, action: boost)
                        actionButton("Open in Finder", systemImage: "folder", help: "Open in Finder",
                                     disabled: !canOpenInFinder, action: openInFinder)
                        removalMenu
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    Menu {
                        Button("Boost", action: boost).disabled(!canBoost)
                        Button("Open in Finder", action: openInFinder).disabled(!canOpenInFinder)
                        Divider()
                        removalActions
                    } label: {
                        Label("Actions", systemImage: "ellipsis.circle")
                    }
                    .controlSize(.regular)
                }
            }
            .padding(.bottom, DesignSystem.Spacing.sm)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(DetailTab.allCases) { tab in
                        pill(tab)
                    }
                }
                .fixedSize()
                Picker("Details", selection: $model.selectedTab) {
                    ForEach(DetailTab.allCases) { tab in
                        Label(tab.label, systemImage: tab.systemImage).tag(tab)
                    }
                }
                .labelsHidden()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, DesignSystem.Spacing.sm)

            content
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.top, DesignSystem.Spacing.md)
        .padding(.bottom, DesignSystem.Spacing.sm)
    }

    private func pill(_ tab: DetailTab) -> some View {
        let active = model.selectedTab == tab
        let enabled = model.selectedTorrent != nil
        let badgeCount = tabBadgeCount(for: tab)

        return Button {
            model.selectedTab = tab
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tab.systemImage)
                    .font(.body)
                Text(tab.label)
                    .font(.body.weight(active ? .semibold : .regular))
                if let badgeCount {
                    Text("\(badgeCount)")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(active ? AnyShapeStyle(DesignSystem.Palette.accent) : AnyShapeStyle(.tertiary))
                }
            }
            .padding(.horizontal, DesignSystem.Spacing.md)
            .frame(height: DesignSystem.Metrics.controlHeight)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active ? DesignSystem.Palette.accent.opacity(0.16) : Color.primary.opacity(0.05))
            }
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DesignSystem.Palette.accent.opacity(0.35), lineWidth: DesignSystem.Metrics.hairline)
                }
            }
            .foregroundStyle(
                active ? AnyShapeStyle(DesignSystem.Palette.accent) : AnyShapeStyle(.secondary)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .help(tab.label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func tabBadgeCount(for tab: DetailTab) -> Int? {
        guard let details = model.selectedDetails else { return nil }
        switch tab {
        case .general: return nil
        case .trackers: return details.trackers.count
        case .peers: return details.peers.count
        case .sources: return details.webSeeds.count
        case .files: return details.files.count
        }
    }

    private var removalMenu: some View {
        Menu {
            removalActions
        } label: {
            Label("Remove", systemImage: "trash")
        }
        .controlSize(.regular)
        .disabled(!canModify)
    }

    @ViewBuilder
    private var removalActions: some View {
        Button(model.selectedIDs.count > 1 ? "Remove Selected Torrents…" : "Remove Torrent…",
               role: .destructive) {
            requestRemoval(deleteFiles: false)
        }
        .disabled(!canModify)
        Button("Remove and Delete Files…", role: .destructive) {
            requestRemoval(deleteFiles: true)
        }
        .disabled(!canModify)
    }

    private var canOpenInFinder: Bool {
        model.selectedIDs.count == 1 && model.selectedTorrent?.savePath.isEmpty == false
    }

    private var canModify: Bool {
        model.selectedTorrent != nil && model.isConnected
    }

    private var boostTask: TorrentBoostTask? {
        guard let id = model.selectedTorrent?.id else { return nil }
        return downloads.boosts.first {
            $0.hash == id && $0.status != .failed && $0.status != .done
        }
    }

    private var canBoost: Bool {
        guard model.selectedIDs.count == 1,
              let torrent = model.selectedTorrent,
              model.isConnected,
              torrent.status != .stopped,
              boostTask == nil
        else { return false }
        return torrent.progress < 1
    }

    private var boostHelp: String {
        guard let torrent = model.selectedTorrent else {
            return "Select a torrent to boost"
        }
        if model.selectedIDs.count > 1 { return "Select a single torrent to boost" }
        if !model.isConnected { return "Not connected" }
        if torrent.status == .stopped { return "Resume the torrent to boost it" }
        if boostTask != nil { return "Boosting…" }
        if !BoosterSettings.shared.enabled {
            return "Connection Booster is off — click to enable and configure"
        }
        guard let info = downloads.eligibility(for: torrent.id), info.boostable else {
            return "No web seed URL yet — click to enter a mirror URL"
        }
        return "Boost with Connection Booster (\(info.webSeedCount) web seeds)"
    }

    private func actionButton(
        _ title: String,
        systemImage: String,
        help: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.body.weight(.medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }

    private func boost() {
        guard let torrent = model.selectedTorrent else { return }
        model.requestBoost(for: torrent)
    }

    private func requestRemoval(deleteFiles: Bool) {
        guard let torrent = model.selectedTorrent else { return }
        let targets = model.selectedIDs.contains(torrent.id)
            ? Array(model.selectedIDs)
            : [torrent.id]
        model.requestRemoval(targets, deleteFiles: deleteFiles)
    }

    private func openInFinder() {
        guard let torrent = model.selectedTorrent else { return }
        let expanded = NSString(string: torrent.savePath).expandingTildeInPath
        guard FileManager.default.isReadableFile(atPath: expanded) else {
            writeProbeLog("[ui] open destination skipped (unreadable) \(expanded)")
            return
        }
        if downloads.openDestinationFolder(expanded) {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded)
        }
    }

    @ViewBuilder
    private var content: some View {
        Group {
            if let details = model.selectedDetails {
                tabContent(details)
            } else if model.selectedTorrent == nil {
                DetailsEmptyState(title: "Select a torrent to see its details", systemImage: "cursor.arrow")
            } else if model.isConnected {
                ProgressView("Loading torrent details…")
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                DetailsEmptyState(title: "Torrent details are unavailable", systemImage: "bolt.horizontal.circle")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func tabContent(_ details: TorrentDetails) -> some View {
        switch model.selectedTab {
        case .general:
            if let torrent = model.selectedTorrent {
                GeneralTabView(torrent: torrent, general: details.general)
            } else {
                DetailsEmptyState(title: "No torrent selected", systemImage: "cursor.arrow")
            }
        case .trackers:
            TrackersTabView(model: model, torrentID: model.selectedIDs.first ?? "", rows: details.trackers)
        case .peers:
            PeersTabView(rows: details.peers) { rows in
                model.banPeers(rows)
            }
        case .sources:
            SourcesTabView(model: model, torrentID: model.selectedIDs.first ?? "", rows: details.webSeeds)
        case .files:
            FilesTabView(rows: details.files) { row, priority in
                model.setFilePriority(file: row, priority: priority)
            }
        }
    }
}

private struct MarqueeTitle: View {
    let text: String
    let isPlaceholder: Bool

    @State private var containerWidth: CGFloat = 0
    @State private var textWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    private var overflow: CGFloat {
        max(0, textWidth - containerWidth)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Text(text)
                    .font(.headline)
                    .foregroundStyle(isPlaceholder ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(
                        GeometryReader { textGeo in
                            Color.clear
                                .onAppear { textWidth = textGeo.size.width }
                                .onChange(of: textGeo.size.width) { _, w in textWidth = w }
                                .onChange(of: text) { _, _ in textWidth = textGeo.size.width }
                        }
                    )
                    .offset(x: offset)
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .clipped()
            .onAppear { containerWidth = proxy.size.width }
            .onChange(of: proxy.size.width) { _, w in containerWidth = w }
        }
        .frame(height: 20)
        .help(text)
        .task(id: "\(text)|\(Int(containerWidth))|\(Int(textWidth))") {
            offset = 0
            let travel = overflow
            guard travel > 4 else { return }
            let duration = min(8.0, max(2.0, Double(travel) / 40.0))
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.2))
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: duration)) {
                    offset = -travel
                }
                try? await Task.sleep(for: .seconds(duration + 1.2))
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: duration)) {
                    offset = 0
                }
                try? await Task.sleep(for: .seconds(duration))
            }
        }
    }
}

extension View {
    func detailTableStyle() -> some View {
        tableStyle(.inset)
            .font(.body)
            .alternatingRowBackgrounds(.disabled)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectHidden(true)
            .background { TorrentTableProbeView() }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
