// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

@MainActor enum LibraryActions {
    static func reveal(_ download: DirectDownload) {
        let file = URL(fileURLWithPath: download.destination).appendingPathComponent(download.fileName)
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
    static func reveal(_ torrent: TorrentSummary) {
        guard torrent.savePath.hasPrefix("/") else { return }
        let folder = URL(fileURLWithPath: torrent.savePath)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct LibraryTools: View {
    let model: ListViewModel
    @State var tool: LibraryTool
    @Environment(\.dismiss) private var dismiss
    @Bindable private var library = TransferLibrary.shared
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var clear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(tool.rawValue).font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            switch tool {
            case .commands: palette
            case .verify: DigestView()
            case .history: history
            case .folders: FolderEditor(model: model)
            }
        }
        .padding(22)
        .frame(width: 590, height: tool == .folders ? 460 : 398, alignment: .topLeading)
    }

    private var history: some View {
        VStack(alignment: .leading) {
            HStack {
                Picker("Keep history", selection: $library.days) {
                    Text("Off").tag(0)
                    ForEach([7, 30, 90], id: \.self) { Text("\($0) days").tag($0) }
                }.fixedSize()
                Spacer()
                Button("Clear All…") { clear = true }.disabled(library.history.isEmpty)
                    .confirmationDialog("Delete local history?", isPresented: $clear) {
                        Button("Delete History", role: .destructive) { library.delete() }
                    }
            }
            Text("Stores up to 500 completed download names and dates on this Mac. Turning it off clears history.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search history", text: $query).textFieldStyle(.roundedBorder)
            List(library.history.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { item in
                HStack {
                    Text(item.name).lineLimit(1)
                    Spacer()
                    Text(item.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    Button("Forget", systemImage: "trash") { library.delete(item.id) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }.overlay { if library.history.isEmpty { Text("No recorded downloads").foregroundStyle(.secondary) } }
        }.onAppear { library.prune() }
    }

    private var palette: some View {
        let actions = commands.filter { query.isEmpty || $0.0.localizedCaseInsensitiveContains(query) }
        return VStack(alignment: .leading) {
            TextField("Find a command", text: $query).textFieldStyle(.roundedBorder)
                .focused($focused).onSubmit { actions.first?.1() }.onAppear { focused = true }
            List(actions.indices, id: \.self) { i in
                Button(action: actions[i].1) {
                    HStack {
                        Text(actions[i].0)
                        Spacer()
                        if i == 0 { Image(systemName: "return").foregroundStyle(.secondary) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.overlay { if actions.isEmpty { Text("No matching commands").foregroundStyle(.secondary) } }
        }
    }

    private var commands: [(String, () -> Void)] {
        var items: [(String, () -> Void)] = [
            ("Verify file checksum", { tool = .verify }),
            ("Download history", { query = ""; tool = .history }),
            ("Smart folders", { tool = .folders }),
            ("Clear torrent filters", { model.clearTorrentFilters(); dismiss() }),
            ("Show statistics", { model.toggleStatsPane(true); dismiss() })
        ]
        if model.isConnected {
            items.append(("Pause all torrents", { model.pauseAll(); dismiss() }))
            items.append(("Resume all torrents", { model.resumeAll(); dismiss() }))
            items.append(("Toggle alternative speed", { model.toggleAlternativeSpeed(); dismiss() }))
            if let row = model.selectedTorrent {
                items.append(("Show download folder in Finder", { LibraryActions.reveal(row); dismiss() }))
                items.append(("Recheck selected torrents", { model.recheckTorrents(Array(model.selectedIDs)); dismiss() }))
            }
        }
        return items
    }
}

private struct DigestView: View {
    @State private var file: URL?
    @State private var verificationID = UUID()
    @State private var expected = ""
    @State private var digest = ""
    @State private var failure = ""
    @State private var running = false
    private var target: String { expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Compare a file with the SHA-256 checksum from its publisher. The file stays on your Mac.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Choose File…") {
                    let panel = NSOpenPanel()
                    if panel.runModal() == .OK {
                        file = panel.url
                        verificationID = UUID()
                    }
                }
                Text(file?.lastPathComponent ?? "No file selected").lineLimit(1)
            }
            TextField("Expected SHA-256 (optional)", text: $expected).textFieldStyle(.roundedBorder)
            if running { ProgressView().controlSize(.small) }
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            if !digest.isEmpty {
                Text(digest).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Button("Copy SHA-256") { LibraryActions.copy(digest) }
                if !target.isEmpty {
                    if !FileIntegrity.valid(target) { Text("Enter 64 hexadecimal characters.") }
                    else if target == digest { Label("Checksums match", systemImage: "checkmark.circle").foregroundStyle(.green) }
                    else { Label("Checksums differ", systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }
            }
        }.task(id: verificationID) {
            guard let file else { return }
            digest = ""; failure = ""; running = true
            let worker = Task.detached(priority: .utility) { try FileIntegrity.digest(file) }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            running = false
            do { digest = try result.get() } catch { failure = error.localizedDescription }
        }
    }
}

private struct FolderEditor: View {
    let model: ListViewModel
    @Bindable private var library = TransferLibrary.shared
    @State private var rule = SmartFolder()
    @State private var review = false
    @State private var reviewedIDs = Set<String>()
    @State private var notice = ""
    private var matches: [TorrentSummary] { rule.valid ? model.torrents.filter(rule.matches) : [] }
    private var existing: Bool { library.folders.contains { $0.id == rule.id } }
    private var duplicate: Bool {
        library.folders.contains { $0.id != rule.id && $0.name.localizedCaseInsensitiveCompare(rule.name) == .orderedSame }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu(existing ? rule.name : "New folder") {
                    Button("New folder") { rule = SmartFolder() }
                    ForEach(library.folders) { item in Button(item.name) { rule = item } }
                }.frame(width: 170)
                TextField("Folder name", text: $rule.name)
                if existing {
                    Button("Delete", role: .destructive) {
                        library.folders.removeAll { $0.id == rule.id }
                        if model.activeFolder == rule.id { model.activeFolder = nil }
                        rule = SmartFolder()
                    }
                }
            }
            if review {
                preview
            } else {
                Text("Match by name, tag or both").font(.headline)
                HStack {
                    TextField("Name contains", text: $rule.contains)
                    TextField("Has tag", text: $rule.requiredTag)
                }
                Divider()
                HStack {
                    TextField("Tag to add", text: $rule.addTag)
                    Toggle("Auto-tag new matches", isOn: $rule.automatic)
                }
                HStack {
                    Text("Download cap")
                    TextField("0", value: $rule.limit, format: .number.grouping(.never)).frame(width: 85)
                    Text("KiB/s · 0 keeps current limit").foregroundStyle(.secondary)
                }
                Toggle("Enable super seeding for matches", isOn: $rule.superSeed)
                HStack {
                    Button("Destination…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let url = panel.url { rule.destination = url.path }
                    }
                    Text(rule.destination.isEmpty ? "Keep current folder" : rule.destination)
                        .truncationMode(.middle).lineLimit(1)
                    if !rule.destination.isEmpty { Button("Clear") { rule.destination = "" } }
                }
                Text("Choose the destination when adding a download. Existing files stay in place. Review changes before applying tags, speed or seeding to existing torrents.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if duplicate { Text("Choose a unique folder name.").foregroundStyle(.orange) }
                if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
                HStack {
                    Button("Review \(matches.count) Matches") {
                        reviewedIDs = Set(matches.map(\.id))
                        review = true
                    }
                        .disabled(matches.isEmpty)
                    Spacer()
                    Button("Save Folder") {
                        if let i = library.folders.firstIndex(where: { $0.id == rule.id }) { library.folders[i] = rule }
                        else { library.folders.append(rule) }
                        notice = "Saved to the sidebar."
                    }.disabled(!rule.valid || duplicate)
                }
            }
        }.textFieldStyle(.roundedBorder).onChange(of: rule) { notice = "" }
    }

    private var preview: some View {
        let rows = matches.filter { reviewedIDs.contains($0.id) }
        let conflicts = library.folders.filter { other in
            rule.conflicts(with: other) && rows.contains(where: other.matches)
        }
        return VStack(alignment: .leading) {
            Text("Review \(rows.count) matches").font(.headline)
            if !conflicts.isEmpty {
                Text("Overlaps with \(conflicts.map(\.name).joined(separator: ", ")). Applying uses this rule’s settings for this batch.")
                    .foregroundStyle(.orange)
            }
            Text("Tag \(rule.addTag.isEmpty ? "unchanged" : rule.addTag) · Speed \(rule.limit == 0 ? "unchanged" : "\(rule.limit) KiB/s") · Super seeding \(rule.superSeed ? "on" : "unchanged")")
            List(rows) { Text($0.name).lineLimit(1) }
            HStack {
                Button("Back") { review = false }
                Spacer()
                Button(conflicts.isEmpty ? "Apply to Matches" : "Use This Rule") {
                    model.applyFolder(rule, to: rows)
                    notice = "Sent changes for \(rows.count) torrents."
                    review = false
                }.disabled(!model.isConnected || rows.isEmpty || (rule.addTag.isEmpty && rule.limit == 0 && !rule.superSeed))
            }
        }
    }
}
