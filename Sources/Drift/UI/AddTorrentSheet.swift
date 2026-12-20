// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers

struct AddTorrentSheet: View {
    @Bindable var model: ListViewModel
    var closesOnComplete = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @FocusState private var sourceFocused: Bool
    @State private var directChunkedDownload = false

    @State private var sourceText = ""
    @State private var sourceFile: URL?
    @AppStorage("addTorrent.destination") private var destination = "~/Downloads"
    @AppStorage("addTorrent.trashSourceFile") private var trashSourceFile = false
    @State private var showFileImporter = false
    @State private var showDestinationImporter = false

    @State private var startTorrent = true
    @State private var schedule = false
    @State private var checkedSize: String?
    @State private var localHash: String?
    @State private var localName: String?
    @State private var localExtension = ""
    @State private var readingFile = false

    private var directURL: URL? {
        guard directChunkedDownload, sourceFile == nil, textIsValid, let url = URL(string: trimmed),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private var duplicateTorrent: TorrentSummary? {
        if sourceFile != nil {
            guard let localHash else { return nil }
            return model.torrents.first { $0.id.lowercased() == localHash }
        }
        return model.existingMagnet(trimmed)
    }

    private var existingFile: DirectDownload? {
        guard let directURL else { return nil }
        return DownloadCenter.shared.existing(url: directURL, folder: destinationDisplay)
    }

    @ViewBuilder private var review: some View {
        if let torrent = duplicateTorrent {
            HStack {
                Text("Already in Drift · " + torrent.name).lineLimit(1)
                Spacer()
                Button("Show in Home") {
                    model.clearTorrentFilters()
                    model.selectedIDs = [torrent.id]
                    dismiss()
                }
            }
        } else if let url = directURL {
            HStack {
                Text(url.host ?? "Direct download").lineLimit(1)
                Spacer()
                if let checkedSize { Text(checkedSize).foregroundStyle(.secondary) }
                Button("Check size") {
                    Task {
                        let size = try? await DownloadCenter.remoteSize(url)
                        if directURL == url { checkedSize = size.map { DesignSystem.Format.size($0) } ?? "Size unavailable" }
                    }
                }
            }
            if let existingFile {
                HStack {
                    Text("Already added here. Choose another folder for a copy.").font(.caption)
                    Button("Show") { openWindow(id: "downloads"); dismiss() }
                    if existingFile.status == .paused || existingFile.status == .failed {
                        Button("Resume") { existingFile.start(); openWindow(id: "downloads"); dismiss() }
                    }
                }
            } else if DownloadCenter.shared.destinationExists(url: url, folder: destinationDisplay) {
                Text("This filename exists. Drift will save a numbered copy.").font(.caption).foregroundStyle(.orange)
            }
        }
    }
    @State private var sequentialDownload = false
    @State private var firstLastPiecePriority = false
    @State private var autoManaged = true
    @State private var contentLayout: ContentLayout = .original
    @State private var selectedCategory: String?
    @State private var tagsText = ""

    private static var torrentType: UTType {
        UTType(filenameExtension: "torrent") ?? .data
    }

    private var trimmed: String {
        sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var textIsValid: Bool {
        guard !trimmed.contains(where: \.isNewline),
              let url = URL(string: trimmed), let scheme = url.scheme?.lowercased()
        else { return false }
        if scheme == "magnet" {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                $0.name.lowercased() == "xt" && $0.value?.isEmpty == false
            } == true
        }
        return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
    }

    private var supportsContentLayout: Bool {
        sourceFile != nil || (textIsValid && !trimmed.lowercased().hasPrefix("magnet:"))
    }

    private var showValidationError: Bool {
        !trimmed.isEmpty && !textIsValid && sourceFile == nil
    }

    private var canAdd: Bool {
        (sourceFile != nil || textIsValid) && !readingFile && existingFile == nil && duplicateTorrent == nil
    }

    @State private var manualDestination = false
    @State private var selectedPreset: UUID?
    private var presets: [SmartFolder] {
        let url = URL(string: trimmed)
        let displayName = URLComponents(string: trimmed)?.queryItems?.first { $0.name == "dn" }?.value
        let fileName = localName ?? sourceFile?.deletingPathExtension().lastPathComponent
        let name = fileName ?? displayName ?? url?.lastPathComponent ?? ""
        let tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return TransferLibrary.shared.activeFolders.filter {
            $0.valid && !$0.destination.isEmpty && $0.matches(name: name, tags: tags, primary: localExtension)
        }
    }
    private var destinationDisplay: String {
        if let selectedPreset, let preset = presets.first(where: { $0.id == selectedPreset }) { return preset.destination }
        if !manualDestination {
            let paths = Set(presets.filter { $0.filters.routing == "On add" }.map(\.destination))
            if paths.count == 1, let path = paths.first { return path }
        }
        return NSString(string: destination).expandingTildeInPath
    }

    private var availableFreeSpaceText: String? {
        let url = URL(fileURLWithPath: destinationDisplay)
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage,
              bytes > 0 else {
            return nil
        }
        return DesignSystem.Format.size(bytes) + " free"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Download")
                .font(.headline)

            TextField("Magnet link or URL", text: $sourceText, prompt: Text("magnet:?xt=… or https://…"))
                .textFieldStyle(.roundedBorder)
                .focused($sourceFocused)
                .disabled(sourceFile != nil)

            Text("Or choose a .torrent file")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: "doc")
                    .foregroundStyle(.secondary)
                Text(sourceFile?.lastPathComponent ?? "No file selected")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(sourceFile == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                Spacer()
                if sourceFile != nil {
                    Button("Clear File") { sourceFile = nil }
                }
                Button("Choose Torrent…") { showFileImporter = true }
            }

            Text("Destination")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(destinationDisplay)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let free = availableFreeSpaceText {
                    Text(free)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if !presets.isEmpty {
                    Menu("Matching Folders") {
                        Button("Default folder") { selectedPreset = nil; manualDestination = true }
                        ForEach(presets) { folder in
                            Button(folder.name) { selectedPreset = folder.id }
                        }
                    }.fixedSize()
                }
                Button("Choose Folder…") { showDestinationImporter = true }
            }

            if sourceFile != nil {
                Toggle("Move .torrent file to Trash after adding", isOn: $trashSourceFile)
                    .font(.caption)
            }

            review
            Text("Options")
                .font(.caption)
                .foregroundStyle(.secondary)

            optionsGrid
            if showValidationError {
                Label("Enter a valid magnet link or HTTP(S) URL.", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(schedule ? "Continue to Schedule" : "Add") {
                    let source: AddSource = sourceFile.map { .torrentFile($0) }
                        ?? .magnetOrURL(trimmed)
                    let tags = tagsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let fileToTrash = trashSourceFile ? sourceFile : nil
                    if let url = directURL {
                        let file = DownloadCenter.shared.startDirectDownload(url: url, destinationFolder: destinationDisplay,
                                                                            startImmediately: startTorrent && !schedule)
                        if schedule { model.openSchedule(for: "direct:" + file.id) }
                        else { openWindow(id: "downloads") }
                        dismiss()
                        return
                    }
                    model.confirmAdd(
                        source: source,
                        options: AddOptions(
                            savePath: destinationDisplay,
                            category: selectedCategory,
                            tags: tags,
                            startAutomatically: startTorrent && !schedule,
                            sequentialDownload: sequentialDownload,
                            firstLastPiecePriority: firstLastPiecePriority,
                            contentLayout: supportsContentLayout ? contentLayout : .original,
                            autoManaged: autoManaged
                        )
                    )
                    if let fileToTrash {
                        try? FileManager.default.trashItem(at: fileToTrash, resultingItemURL: nil)
                    }
                    if closesOnComplete {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canAdd)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task(id: sourceFile) {
            localHash = nil
            localName = nil
            localExtension = ""
            readingFile = sourceFile != nil
            if let file = sourceFile {
                let metadata = await DownloadCenter.localMetadata(file)
                guard !Task.isCancelled else { return }
                localHash = metadata.hash
                localName = metadata.name
                localExtension = metadata.primary
            }
            readingFile = false
        }
        .onChange(of: sourceText) { checkedSize = nil }
        .onAppear {
            if let handoff = model.pendingAddHandoff {
                switch handoff {
                case .magnetOrURL(let text):
                    sourceText = text
                    if let url = URL(string: text), ["http","https"].contains(url.scheme?.lowercased() ?? ""),
                       url.pathExtension.lowercased() != "torrent" { directChunkedDownload = true }
                case .torrentFile(let url):
                    sourceFile = url
                }
                model.pendingAddHandoff = nil
            } else {
                populateFromClipboardIfNeeded()
            }
            sourceFocused = sourceFile == nil
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [Self.torrentType],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                sourceFile = url
            }
        }
        .fileImporter(
            isPresented: $showDestinationImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                selectedPreset = nil
                manualDestination = true
                destination = url.path
            }
        }
    }

    private var optionsGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                Text("Category")
                    .foregroundStyle(.secondary)
                HStack {
                    Picker("Category", selection: $selectedCategory) {
                        Text("—").tag(String?.none)
                        ForEach(model.categories) { category in
                            Text(category.name).tag(String?.some(category.name))
                        }
                    }
                    .labelsHidden()
                    Spacer()
                }
            }
            GridRow {
                Text("Tags")
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("comma, separated", text: $tagsText)
                        .textFieldStyle(.roundedBorder)
                    Spacer()
                }
            }
            if supportsContentLayout {
                GridRow {
                    Text("Layout")
                        .foregroundStyle(.secondary)
                    HStack {
                        Picker("Content layout", selection: $contentLayout) {
                            ForEach(ContentLayout.allCases, id: \.self) { layout in
                                Text(layout.label).tag(layout)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Spacer()
                    }
                }
            }
            GridRow(alignment: .top) {
                Text("Toggles")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    if textIsValid,
                       !trimmed.lowercased().hasPrefix("magnet:"),
                       !trimmed.lowercased().hasSuffix(".torrent") {
                        Toggle("Download directly with parallel chunks (Booster)", isOn: $directChunkedDownload)
                    }
                    Toggle("Schedule in Downloads", isOn: $schedule)
                    if !schedule { Toggle("Start immediately", isOn: $startTorrent) }
                    if !startTorrent && !schedule {
                        Text("Schedule it later in Settings → Downloads.").font(.caption).foregroundStyle(.secondary)
                    }
                    if directURL == nil {
                        Toggle("Automatic torrent management", isOn: $autoManaged)
                        Toggle("Sequential download", isOn: $sequentialDownload)
                        Toggle("First & last piece priority", isOn: $firstLastPiecePriority)
                    }
                }
            }
        }
    }

    private func populateFromClipboardIfNeeded() {
        guard sourceFile == nil, sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           let torrentFile = urls.first(where: { $0.isFileURL && $0.pathExtension.lowercased() == "torrent" }) {
            sourceFile = torrentFile
            return
        }
        guard let raw = pasteboard.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains(where: \.isNewline) else {
            return
        }
        if raw.lowercased().hasSuffix(".torrent"),
           FileManager.default.fileExists(atPath: raw) {
            sourceFile = URL(fileURLWithPath: raw)
            return
        }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return }
        if scheme == "magnet" {
            let hasXT = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                $0.name.lowercased() == "xt" && $0.value?.isEmpty == false
            } == true
            if hasXT { sourceText = raw }
        } else if (scheme == "http" || scheme == "https"), url.host?.isEmpty == false {
            sourceText = raw
        }
    }
}

extension ContentLayout {
    var label: String {
        switch self {
        case .original: "Automatic"
        case .subfolder: "Create subfolder"
        case .noSubfolder: "No subfolder"
        }
    }
}
