// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import Combine

struct TrackersTabView: View {
    @Bindable var model: ListViewModel
    let torrentID: String
    let rows: [TrackerRow]

    @State private var history = [String: TrackerHistory]()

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

                    TableColumn("Health") { row in
                        let samples = history[row.url] ?? TrackerHistory()
                        Text(samples.score.map { "\($0)%" } ?? "—")
                            .monospacedDigit()
                            .help("Working status across \(samples.samples.count) observations, sampled every 10 seconds while open. " +
                                  samples.samples.map { $0 ? "✓" : "×" }.joined())
                    }.width(min: 50, ideal: 62)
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
        .onChange(of: torrentID, initial: true) { _, _ in
            history.removeAll()
            sample()
        }
        .onReceive(Timer.publish(every: 10, on: .main, in: .common).autoconnect()) { _ in sample() }
    }

    private func sample() {
        let current = Set(rows.map(\.url))
        history = history.filter { current.contains($0.key) }
        for row in rows { history[row.url, default: TrackerHistory()].record(row.status) }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "Working": DesignSystem.Palette.connectionOK
        case "Not working": DesignSystem.Palette.connectionDown
        default: .secondary
        }
    }
}
