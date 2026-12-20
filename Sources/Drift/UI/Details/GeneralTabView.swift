// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import Combine

struct GeneralTabView: View {
    @State private var comparison = ""
    let torrent: TorrentSummary
    let general: GeneralInfo
    var constraint: TransferConstraint? = nil

    private var isStorageWarning: Bool {
        if case .storage = constraint { return true }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                progressStrip
                if let health = torrent.swarmHealth {
                    Label {
                        if let constraint {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(health.rawValue) · \(torrent.seeds) seeds · \(torrent.peers) peers total")
                                Text(constraint.message)
                                    .foregroundStyle(isStorageWarning ? Color.primary : Color.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text(torrent.swarmExplanation(globalLimit: SpeedSettings.shared.activeLimits?.download ?? 0))
                        }
                    } icon: {
                        Image(systemName: isStorageWarning ? "exclamationmark.triangle.fill" : health.symbol)
                            .foregroundStyle(isStorageWarning ? Color.orange : health.tint)
                    }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 12, alignment: .top)], spacing: 12) {
                    sectionCard("Transfer") {
                        row("Download", value: speedLimitText(speed: torrent.downloadSpeed, limit: torrent.downloadLimit))
                        row("Upload", value: speedLimitText(speed: torrent.uploadSpeed, limit: torrent.uploadLimit))
                        row("ETA", value: torrent.etaText)
                        row("Outlook",value:torrent.outlook)
                        if torrent.status == .downloading {
                            row("Speed trend",value:comparison)
                                .onChange(of:torrent.id, initial:true) { _,_ in comparison = ObservationHistory.shared.speed(torrent) }
                                .onReceive(Timer.publish(every:10,on:.main,in:.common).autoconnect()) { _ in comparison = ObservationHistory.shared.speed(torrent) }
                        }
                        row("Time Active", value: timeActiveText)
                        if torrent.completedBytes > general.downloaded {
                            row("Completed", value: DesignSystem.Format.size(torrent.completedBytes))
                        } else {
                            row("Downloaded", value: downloadedText)
                        }
                        row("Uploaded", value: DesignSystem.Format.size(general.uploaded))
                        row("Share Ratio", value: String(format: "%.2f", general.shareRatio))
                    }

                    sectionCard("Information") {
                        row("Total Size", value: sizeText)
                        row("Pieces", value: piecesText)
                        row("Connections", value: connectionsText)
                        row("Save Path", value: general.savePath)
                        row("Added On", value: general.addedOn.formatted(date: .abbreviated, time: .shortened))
                        row("Reannounce", value: torrent.status != .stopped && general.reannounceIn > 0
                            ? DesignSystem.Format.duration(general.reannounceIn) : "—")
                        row("Last Complete", value: general.lastSeenComplete?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                    }
                }

                sectionCard("Metadata") {
                    row("Info Hash v1", value: general.hash)
                    if !general.hashV2.isEmpty { row("Info Hash v2", value: general.hashV2) }
                    if let completedOn = general.completedOn {
                        row("Completed On", value: completedOn.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let createdOn = general.createdOn {
                        row("Created On", value: createdOn.formatted(date: .abbreviated, time: .shortened))
                    }
                    if !general.createdBy.isEmpty { row("Created By", value: general.createdBy) }
                    if !general.comment.isEmpty { row("Comment", value: general.comment) }
                }
            }
            .padding(.bottom, 4)
        }
        .frame(maxHeight: .infinity)
    }

    private var privacyLabel: String {
        guard general.piecesTotal > 0, let isPrivate = general.isPrivate else { return "Awaiting metadata" }
        return isPrivate ? "Private" : "Public"
    }

    private var availabilityLabel: String {
        if torrent.availability >= 0 { return String(format: "%.3f", torrent.availability) }
        if general.piecesTotal > 0 && general.piecesHave == general.piecesTotal { return "Complete locally" }
        return "Unknown"
    }

    private var progressStrip: some View {
        ViewThatFits(in: .horizontal) {
            progressGrid
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Progress").foregroundStyle(.secondary)
                    Text(DesignSystem.Format.percent(torrent.progress))
                    Spacer()
                    Text(torrent.status.label)
                }
                progressBar
                HStack {
                    Text("Availability").foregroundStyle(.secondary)
                    Text(availabilityLabel)
                    Spacer()
                    privacy
                }
                availabilityMap
            }
        }
        .font(.body.monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var progressGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Progress").foregroundStyle(.secondary)
                progressBar.frame(minWidth: 140, idealWidth: 140)
                Text(DesignSystem.Format.percent(torrent.progress))
                Text(torrent.status.label)
            }
            GridRow {
                Text("Availability").foregroundStyle(.secondary)
                availabilityMap
                Text(availabilityLabel)
                    .help("Distributed copies across connected peers and local storage")
                privacy
            }
        }
    }

    private var progressBar: some View {
        ProgressView(value: min(1, max(0, torrent.progress)))
            .progressViewStyle(.linear)
            .tint(torrent.status.tint)
            .accessibilityLabel("Progress")
    }

    private var privacy: some View {
        Label(privacyLabel, systemImage: general.isPrivate == true ? "lock.fill" : "info.circle")
            .help("Torrent type from the torrent metadata")
    }

    private var availabilityMap: some View {
        let ranges = general.pieceAvailability
        return Canvas { context, size in
            guard !ranges.isEmpty else { return }
            let width = size.width / CGFloat(ranges.count)
            for (index, copies) in ranges.enumerated() {
                let rect = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: size.height)
                let color: Color = copies == 0 ? .secondary.opacity(0.25) : copies == 1 ? .blue : .green
                context.fill(Path(rect), with: .color(color))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 10, maxHeight: 10)
        .background(.quaternary)
        .clipShape(Capsule())
        .accessibilityLabel("Piece availability")
        .accessibilityValue(availabilityLabel)
        .help("Rarest piece in each range, including local pieces. Gray means missing, blue means one copy, green means two or more.")
    }

    private func sectionCard<Content: View>(
        _ title: String,
        @ViewBuilder rows: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                rows()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func row(_ label: String, value: String) -> some View {
        GridRow {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 98, alignment: .leading)
            Text(value)
                .font(.body.monospacedDigit())
                .lineLimit(label == "Outlook" || label == "Speed trend" ? 3 : 1)
                .fixedSize(horizontal:false,vertical:true)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var timeActiveText: String {
        let active = DesignSystem.Format.duration(torrent.timeActive)
        if general.seedingTime > 0 {
            return "\(active) (Seeding \(DesignSystem.Format.duration(general.seedingTime)))"
        }
        return active
    }

    private var downloadedText: String {
        let dl = DesignSystem.Format.size(general.downloaded)
        if general.wasted > 0 {
            return "\(dl) (\(DesignSystem.Format.size(general.wasted)) wasted)"
        }
        return dl
    }

    private func speedLimitText(speed: Int64, limit: Int) -> String {
        let current = DesignSystem.Format.speed(speed)
        if limit > 0 {
            return "\(current) (cap \(DesignSystem.Format.speed(Int64(limit))))"
        }
        return current
    }

    private var connectionsText: String {
        "\(general.connections) (\(general.seedsConnected)/\(general.seedsTotal) seeds · \(general.peersConnected)/\(general.peersTotal) peers)"
    }

    private var sizeText: String {
        let total = DesignSystem.Format.size(torrent.size)
        let remaining = max(0, general.totalWanted - general.totalWantedDone)
        if remaining > 0 {
            return "\(total) (\(DesignSystem.Format.size(remaining)) left)"
        }
        return total
    }

    private var piecesText: String {
        guard general.piecesTotal > 0 else { return "Awaiting metadata" }
        let base = "\(general.piecesHave) / \(general.piecesTotal)"
        if general.pieceLength > 0 {
            return "\(base) (\(DesignSystem.Format.size(general.pieceLength)))"
        }
        return base
    }
}
