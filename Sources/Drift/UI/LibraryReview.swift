// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct DuplicateReview: View {
    let model: ListViewModel
    @State private var groups = [[TorrentSummary]]()
    @State private var status = "Comparing torrent metadata…"

    var body: some View {
        VStack(alignment: .leading) {
            Text("Compares equal-size torrents with identical v1 piece hashes and piece sizes. Files stay in place.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(groups, id: \.first?.id) { group in
                    Section(DesignSystem.Format.size(group[0].size)) {
                        ForEach(group) { item in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.name).lineLimit(1)
                                    Text(item.savePath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Button("Show Folder") { LibraryActions.reveal(item) }
                            }
                        }
                    }
                }
            }
            Text(status).font(.callout)
        }
        .task {
            guard model.isConnected else { status = "Connect to the torrent service to compare downloads."; return }
            do {
                let result = try await ContentKey.scan(model.torrents, engine: .shared)
                groups = result.0
                status = "\(groups.count) matching groups · \(result.1) unavailable or unsupported"
            } catch { status = "Comparison stopped." }
        }
    }
}
