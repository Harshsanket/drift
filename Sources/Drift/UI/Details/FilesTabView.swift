// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct FilesTabView: View {
    let rows: [FileRow]
    var root = ""
    var torrentID = ""
    var onPriority: (FileRow, FilePriority) -> Void = { _, _ in }

    var body: some View {
        if rows.isEmpty {
            DetailsEmptyState(title: "No files", systemImage: "folder")
        } else {
            Table(rows) {
                TableColumn("Name") { row in
                    HStack {
                        if row.priority != .ignored && MediaPlayer.supports(row.name) && !torrentID.isEmpty {
                            Button {
                                if let index = rows.firstIndex(of: row) {
                                    MediaPlayer.shared.open(id: torrentID, index: index, file: row)
                                }
                            } label: { Image(systemName: "play.circle") }
                            .buttonStyle(.borderless).help("Play verified pieces").accessibilityLabel("Play " + row.name)
                        }
                        if row.progress >= 1 { SpotlightButton(root: root, name: row.name, size: row.size) }
                        Text(row.name)
                        .help(row.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                }
                .width(min: 200, ideal: 300)

                TableColumn("Size") { row in
                    Text(DesignSystem.Format.size(row.size))
                        .monospacedDigit()
                }
                .width(min: 60, ideal: 90)

                TableColumn("Progress") { row in
                    Text(DesignSystem.Format.percent(row.progress))
                        .monospacedDigit()
                }
                .width(min: 53, ideal: 80)

                TableColumn("Priority") { row in
                    Menu {
                        ForEach(FilePriority.allCases, id: \.self) { priority in
                            Button {
                                onPriority(row, priority)
                            } label: {
                                if priority == row.priority {
                                    Label(priority.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(priority.rawValue)
                                }
                            }
                        }
                    } label: {
                        Text(row.priority.rawValue)
                    }
                    .accessibilityLabel("Priority for \(row.name)")
                    .accessibilityValue(row.priority.rawValue)
                    .controlSize(.regular)
                }
                .width(min: 110, ideal: 130)
            }
            .detailTableStyle()
        }
    }
}
