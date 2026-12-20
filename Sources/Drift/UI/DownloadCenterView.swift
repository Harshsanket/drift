// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Downloads window: torrent piece-boost tasks plus any legacy direct-download
/// rows carried over from earlier sessions. Connection Booster configuration
/// lives entirely on the Settings page; this window only shows progress.
struct DownloadCenterView: View {
    @Bindable private var center = DownloadCenter.shared
    @State private var importing = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if center.boosts.isEmpty && center.downloads.isEmpty {
                ContentUnavailableView("No downloads", systemImage: "tray",
                                       description: Text("Boost activity and download progress will appear here."))
            } else {
                ScrollView {
                    VStack(spacing: DesignSystem.Spacing.sm) {
                        boostSection
                        legacySection
                    }
                    .padding(.bottom, DesignSystem.Spacing.lg)
                }
            }
        }
        .frame(minWidth: 410, idealWidth: 470, minHeight: 270, idealHeight: 400)
        .safeAreaInset(edge: .top) {
            if let issue = center.queueError { Text(issue).foregroundStyle(.orange) }
        }
        .toolbar {
            Button("Import URLs") { importing = true }
            Button("Retry failed") {
                for file in center.downloads.reversed() where file.status == .failed { file.start() }
            }.disabled(!center.downloads.contains { $0.status == .failed })
            Menu("Queue") {
                Picker("Maximum simultaneous downloads", selection: $center.admissionLimit) {
                    Text("Unlimited").tag(0)
                    ForEach([1,2,4,8], id: \.self) { Text("\($0)").tag($0) }
                }
                Text("Shared by torrents and direct files. Seeding is separate.")
            }
        }
        .sheet(isPresented: $importing) { BatchImport() }
        .preferredColorScheme(AppSettings.shared.appearance.colorScheme)
        .onAppear {
            WindowOpener.openDownloads = { openWindow(id: "downloads") }
        }
    }

    @ViewBuilder
    private var boostSection: some View {
        if !center.boosts.isEmpty {
            VStack(spacing: 8) {
                ForEach(center.boosts) { task in
                    BoostRow(task: task)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var legacySection: some View {
        if !center.downloads.isEmpty {
            Divider().padding(.horizontal, 14).padding(.top, 8)
            VStack(spacing: 8) {
                Text("Direct downloads")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(center.downloads, id: \.id) { download in
                    DownloadRow(download: download)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
        }
    }
}
private struct BoostRow: View {
    @Bindable var task: TorrentBoostTask

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon)
                .foregroundStyle(statusTint)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.torrentName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(task.torrentName)
                HStack(spacing: 6) {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if task.totalMissing > 0 {
                        Text("\(task.boostedPieces)/\(task.totalMissing) pieces")
                            .font(.caption)
                            .monospacedDigit()
                    }
                    if task.status == .boosting, task.liveSpeedBps > 0 {
                        Text(DesignSystem.Format.speed(Int64(task.liveSpeedBps)))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.orange)
                    }
                    if !task.message.isEmpty, task.status == .failed || task.status == .planning || task.status == .done {
                        Text(task.message)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer()
            if task.status == .boosting || task.status == .planning {
                Button {
                    task.cancel()
                } label: {
                    Label("Cancel Boost", systemImage: "stop.circle")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .help("Cancel boost")
            }
        }
        .padding(.vertical, 4)
    }

    private var statusIcon: String {
        switch task.status {
        case .done: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .boosting: "bolt.circle.fill"
        case .planning: "hourglass"
        }
    }

    private var statusTint: Color {
        switch task.status {
        case .done: .green
        case .failed: .red
        case .boosting: .orange
        case .planning: .secondary
        }
    }

    private var statusText: String {
        switch task.status {
        case .planning: "Planning…"
        case .boosting: "Boosting"
        case .done: "Done"
        case .failed: "Stopped"
        }
    }
}

private struct DownloadRow: View {
    let download: DirectDownload
    @State private var replacing = false
    @State private var link = ""
    @State private var rejected = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon)
                .foregroundStyle(statusTint)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(download.fileName)
                    .lineLimit(1)
                    .exportCompleted(download.status == .done ? URL(fileURLWithPath: download.destination).appendingPathComponent(download.fileName) : nil)
                if let rule = TorrentScheduleStore.shared.allSchedules["direct:" + download.id] {
                    TimelineView(.everyMinute) { tick in
                        if let label = rule.status(at: tick.date, paused: download.status == .paused) {
                            Label(label, systemImage: "clock").font(.caption)
                        }
                    }
                }
                Text(rowStatusText)
                    .help(rowStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if download.status == .failed || download.status == .paused {
                Button("Replace link") { link = ""; replacing = true }
                    .alert("Replace download link", isPresented: $replacing) {
                        TextField("https://", text: $link)
                        Button("Cancel", role: .cancel) {}
                        Button("Resume") {
                            guard let url = DownloadCenter.httpURL(link), download.replaceLink(url) else {
                                rejected = true
                                return
                            }
                        }
                    }
                    .alert("Cannot reuse this partial file", isPresented: $rejected) {
                        Button("OK") {}
                    } message: { Text("Check the URL. Partial downloads require the same server, path and strong ETag. Import a new URL to start separately.") }
            }
            if download.status == .done {
                SpotlightButton(root: download.destination, name: download.fileName, size: download.totalBytes)
                Button("Show in Finder", systemImage: "folder") { LibraryActions.reveal(download) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).help("Show in Finder")
            }
            rowButton
        }
        .padding(.vertical, 4)
    }

    private var progressText: String {
        "\(Self.sizeText(download.writtenBytes))/\(download.totalBytes > 0 ? Self.sizeText(download.totalBytes) : "…")"
    }

    private static func sizeText(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 B" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private var rowStatusText: String {
        var parts = download.totalBytes > 0 || download.writtenBytes > 0 ? [progressText] : []
        if download.status == .running {
            parts.append(DesignSystem.Format.speed(Int64(download.liveSpeedBps)))
            if let eta = download.estimatedSeconds { parts.append(DesignSystem.Format.eta(eta) + " left") }
        }
        switch download.status {
        case .failed: parts.append(download.errorMessage)
        default:
            if download.phase == "paused" { parts.append("Paused") }
            else if !download.phase.isEmpty { parts.append(download.phase) }
        }
        return parts.joined(separator: "  ·  ")
    }

    private var statusIcon: String {
        switch download.status {
        case .done: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .running, .probing: "arrow.down.circle"
        case .paused: "pause.circle"
        case .idle: "circle"
        }
    }

    private var statusTint: Color {
        switch download.status {
        case .done: .green
        case .failed: .red
        case .paused: .secondary
        default: .orange
        }
    }

    @ViewBuilder
    private var rowButton: some View {
        switch download.status {
        case .running, .probing, .idle:
            Button {
                download.pause()
            } label: {
                Image(systemName: "pause")
            }
            .buttonStyle(.plain)
            .help("Pause")
        case .done:
            Button {
                DownloadCenter.shared.remove(download)
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.plain)
            .help("Remove from list and keep the file")
            .accessibilityLabel("Remove from list and keep the file")
        case .failed:
            Button {
                download.start()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .help("Restart")
        case .paused:
            Button {
                download.start()
            } label: {
                Image(systemName: "play")
            }
            .buttonStyle(.plain)
            .help("Resume")
        }
    }
}

private struct BatchImport: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("addTorrent.destination") private var destination = "~/Downloads"
    @State private var input = ""
    @State private var excludedRows = Set<Int>()

    var body: some View {
        let folder = NSString(string: destination).expandingTildeInPath
        let lines = input.split(whereSeparator: { $0.isNewline }).map(String.init)
        let links = lines.map { DownloadCenter.httpURL($0) }
        VStack(alignment: .leading) {
            Text("One HTTP or HTTPS URL per line").font(.headline)
            TextEditor(text: $input).frame(height: 115)
                .onChange(of: input) { excludedRows = [] }
            Text("Save to " + folder).lineLimit(1)
            List(lines.indices, id: \.self) { i in
                if let url = links[i] {
                    let duplicate = links.firstIndex(of: url) != i || DownloadCenter.shared.existing(url: url, folder: folder) != nil
                    Toggle((duplicate ? "Duplicate · " : "") + url.lastPathComponent + " · " + (url.host ?? ""), isOn: Binding(
                        get: { !duplicate && !excludedRows.contains(i) },
                        set: { if $0 { excludedRows.remove(i) } else { excludedRows.insert(i) } }
                    )).disabled(duplicate)
                } else { Text("Line \(i + 1) · Invalid URL").foregroundStyle(.orange) }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add selected") {
                    for i in links.indices where !excludedRows.contains(i) {
                        guard let url = links[i], DownloadCenter.shared.existing(url: url, folder: folder) == nil else { continue }
                        _ = DownloadCenter.shared.startDirectDownload(url: url, destinationFolder: folder)
                    }
                    dismiss()
                }.disabled(!links.contains { $0 != nil })
            }
        }.padding().frame(width: 520, height: 420)
    }
}
