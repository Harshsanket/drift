// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct TrackersTabView: View {
    @Bindable var model: ListViewModel
    let torrentID: String
    let rows: [TrackerRow]

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xs) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Button {
                    model.requestAddTracker()
                } label: {
                    Label("Add tracker…", systemImage: "plus")
                }
                .disabled(!model.isConnected || torrentID.isEmpty)

                Button {
                    model.reannounceTrackers()
                } label: {
                    Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(!model.isConnected || torrentID.isEmpty)

                Spacer()
            }

            if rows.isEmpty {
                DetailsEmptyState(title: "No trackers", systemImage: "antenna.radiowaves.left.and.right")
            } else {
                Table(rows) {
                    TableColumn("URL") { row in
                        Text(row.url)
                            .help(row.url)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .contextMenu {
                                Button("Edit…") {
                                    model.requestEditTracker(row.url)
                                }
                                .disabled(!model.isConnected)
                                Button("Remove", role: .destructive) {
                                    model.removeTrackers([row.url])
                                }
                                .disabled(!model.isConnected)
                            }
                    }
                    .width(min: 160, ideal: 250)

                    TableColumn("Status") { row in
                        Text(row.status == "Skipped" ? "Skipped · No route" : row.error ?? row.status)
                            .foregroundStyle(statusColor(row.status))
                            .lineLimit(1)
                            .help(row.error ?? row.status)
                    }
                    .width(min: 120, ideal: 164)

                    TableColumn("Peers") { row in
                        Text("\(row.peers)")
                            .monospacedDigit()
                    }
                    .width(min: 48, ideal: 60)

                    TableColumn("Seeds") { row in
                        Text("\(row.seeds)")
                            .monospacedDigit()
                    }
                    .width(min: 48, ideal: 60)

                    TableColumn("Leeches") { row in
                        Text("\(row.leeches)")
                            .monospacedDigit()
                    }
                    .width(min: 48, ideal: 70)

                    TableColumn("Downloaded") { row in
                        Text(DesignSystem.Format.size(row.downloaded))
                            .monospacedDigit()
                    }
                    .width(min: 66, ideal: 100)
                }
                .detailTableStyle()
            }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "Working": DesignSystem.Palette.connectionOK
        case "Not working": DesignSystem.Palette.connectionDown
        default: .secondary
        }
    }
}
