// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import Combine

struct PeersTabView: View {
    let rows: [PeerRow]
    var torrentID = ""
    @State private var contribution = ""
    var ban: ([PeerRow]) -> Void = { _ in }

    @State private var selection = Set<String>()

    private var selectedRows: [PeerRow] {
        rows.filter { selection.contains($0.id) }
    }

    var body: some View {
        if rows.isEmpty {
            DetailsEmptyState(title: "No peers connected", systemImage: "person.2.slash")
        } else {
            let stats = PeerSummary(rows)
            Text("\(stats.sources) sending data · \(stats.idle) idle · Largest peer share \(stats.largestShare)%\(contribution)")
                .onChange(of:torrentID, initial:true) { _,_ in contribution = ObservationHistory.shared.peers(torrentID,rows:rows) }
                .onReceive(Timer.publish(every:10,on:.main,in:.common).autoconnect()) { _ in contribution = ObservationHistory.shared.peers(torrentID,rows:rows) }
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Table(rows, selection: $selection) {
                TableColumn("IP") { row in
                    Text(row.ip)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .width(min: 88, ideal: 115)

                TableColumn("Client") { row in
                    Text(row.client)
                        .help(row.client)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .width(min: 65, ideal: 100)

                TableColumn("Country") { row in
                    Text(row.country.isEmpty
                         ? "—"
                         : row.countryCode.isEmpty ? row.country : row.countryCode)
                        .foregroundStyle(.secondary)
                }
                .width(min: 48, ideal: 70)

                TableColumn("Flags") { row in
                    Text(row.flags)
                        .monospaced()
                        .foregroundStyle(.secondary)
                }
                .width(min: 48, ideal: 55)

                TableColumn("Progress") { row in
                    Text(DesignSystem.Format.percent(row.progress))
                        .monospacedDigit()
                }
                .width(min: 50, ideal: 75)

                TableColumn("DL") { row in
                    Text(DesignSystem.Format.speed(row.downSpeed))
                        .monospacedDigit()
                        .foregroundStyle(
                            row.downSpeed > 0 ? DesignSystem.Palette.downloading : .secondary
                        )
                }
                .width(min: 56, ideal: 85)

                TableColumn("UP") { row in
                    Text(DesignSystem.Format.speed(row.upSpeed))
                        .monospacedDigit()
                        .foregroundStyle(
                            row.upSpeed > 0 ? DesignSystem.Palette.seeding : .secondary
                        )
                }
                .width(min: 56, ideal: 85)

                TableColumn("Link") { row in
                    Text(row.connection)
                        .foregroundStyle(.secondary)
                }
                .width(min: 48, ideal: 70)

                TableColumn("Local IP") { row in
                    Text(row.localAddress ?? "—")
                        .monospacedDigit()
                        .lineLimit(1)
                        .help(row.localAddress ?? "No local address reported")
                }
                .width(min: 75, ideal: 110)
            }
            .detailTableStyle()
            .contextMenu {
                Button("Ban Permanently", systemImage: "person.fill.xmark") {
                    ban(selectedRows)
                }
                .disabled(selectedRows.isEmpty)
            }
            .help("Right-click to ban selected peers (permanent IP ban)")
        }
    }
}
