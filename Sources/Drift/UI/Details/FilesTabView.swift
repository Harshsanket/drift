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
                                    MediaPlayer.shared.open(id: torrentID, index: index, file: row, rows: rows)
                                }
                            } label: { Image(systemName: "play.circle") }
                            .buttonStyle(.borderless).help("Resume playback and play remaining selected files in name order").accessibilityLabel("Play " + row.name)
                            .contextMenu {
                                if let index = rows.firstIndex(of:row) {
                                    let key = MediaPlayer.bookmark(torrentID,index)
                                    let seconds = PlaybackPositions.shared.read(key)
                                    if seconds > 0 {
                                        Button("Continue at " + DesignSystem.Format.eta(seconds)) {
                                            MediaPlayer.shared.open(id:torrentID,index:index,file:row,rows:rows)
                                        }
                                    }
                                    Button("Play from beginning") {
                                        PlaybackPositions.shared.save(key,seconds:0)
                                        MediaPlayer.shared.open(id:torrentID,index:index,file:row,rows:rows)
                                    }
                                    Menu("Playlist") {
                                        ForEach(MediaPlayer.playlist(rows),id: \.self) { i in
                                            Button(rows[i].name) {
                                                MediaPlayer.shared.open(id:torrentID,index:i,file:rows[i],rows:rows)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if ["avi","mkv","webm","flac","wmv"].contains(MediaPlayer.ext(row.name)) {
                            Image(systemName:"info.circle").help("Drift previews MP4, MOV, M4V, M4A, MP3, WAV and AAC. Open this file with a compatible player after download.")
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
