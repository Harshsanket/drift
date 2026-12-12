// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct GeneralTabView: View {
    let torrent: TorrentSummary
    let general: GeneralInfo

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                progressStrip

                HStack(alignment: .top, spacing: 12) {
                    sectionCard("Transfer") {
                        row("Time Active", value: timeActiveText)
                        row("ETA", value: DesignSystem.Format.eta(torrent.eta))
                        row("Downloaded", value: downloadedText)
                        row("Uploaded", value: DesignSystem.Format.size(general.uploaded))
                        row("DL Speed", value: speedLimitText(speed: torrent.downloadSpeed, limitKiB: torrent.downloadLimit))
                        row("UP Speed", value: speedLimitText(speed: torrent.uploadSpeed, limitKiB: torrent.uploadLimit))
                        row("Share Ratio", value: String(format: "%.2f", general.shareRatio))
                        row("Connections", value: connectionsText)
                        row("Reannounce", value: general.reannounceIn > 0 ? DesignSystem.Format.duration(general.reannounceIn) : "—")
                        row("Last Complete", value: general.lastSeenComplete?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                    }

                    sectionCard("Information") {
                        row("Total Size", value: sizeText)
                        row("Pieces", value: piecesText)
                        row("Availability", value: String(format: "%.2f", torrent.availability))
                        row("Save Path", value: general.savePath)
                        row("Info Hash v1", value: general.hash)
                        if !general.hashV2.isEmpty {
                            row("Info Hash v2", value: general.hashV2)
                        }
                        row("Torrent Type", value: general.isPrivate ? "Private (DHT/PeX disabled)" : "Public")
                        row("Added On", value: general.addedOn.formatted(date: .abbreviated, time: .shortened))
                        if let completedOn = general.completedOn {
                            row("Completed On", value: completedOn.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let createdOn = general.createdOn {
                            row("Created On", value: createdOn.formatted(date: .abbreviated, time: .shortened))
                        }
                        if !general.createdBy.isEmpty {
                            row("Created By", value: general.createdBy)
                        }
                        if !general.comment.isEmpty {
                            row("Comment", value: general.comment)
                        }
                    }
                }
            }
            .padding(.bottom, 4)
        }
        .frame(maxHeight: .infinity)
    }

    private var progressStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("Progress")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                ProgressView(value: min(1, max(0, torrent.progress)))
                    .progressViewStyle(.linear)
                    .tint(torrent.status.tint)
                Text(DesignSystem.Format.percent(torrent.progress))
                    .font(.caption.weight(.semibold).monospacedDigit())
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(torrent.status.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(torrent.status.tint)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func sectionCard<Content: View>(
        _ title: String,
        @ViewBuilder rows: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                rows()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func row(_ label: String, value: String) -> some View {
        GridRow {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .leading)
            Text(value)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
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

    private func speedLimitText(speed: Int64, limitKiB: Int) -> String {
        let current = DesignSystem.Format.speed(speed)
        if limitKiB > 0 {
            return "\(current) (cap \(DesignSystem.Format.speed(Int64(limitKiB) * 1024)))"
        }
        return "\(current) (∞)"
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
        let base = "\(general.piecesHave) / \(general.piecesTotal)"
        if general.pieceLength > 0 {
            return "\(base) (\(DesignSystem.Format.size(general.pieceLength)))"
        }
        return base
    }
}
