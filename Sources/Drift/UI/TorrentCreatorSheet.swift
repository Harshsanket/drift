// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TorrentCreatorSheet: View {
    var model: ListViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var sourcePath = ""
    @State private var outputPath = ""
    @State private var pieceSize = 0
    @State private var isPrivate = false
    @State private var startSeeding = true
    @State private var trackersText = ""
    @State private var webSeedsText = ""
    @State private var comment = ""
    @State private var creating = false
    @State private var errorMessage: String?
    @State private var createdURL: URL?

    private static let pieceSizes: [(label: String, bytes: Int)] = [
        ("Auto", 0),
        ("16 KiB", 16 * 1024),
        ("32 KiB", 32 * 1024),
        ("64 KiB", 64 * 1024),
        ("128 KiB", 128 * 1024),
        ("256 KiB", 256 * 1024),
        ("512 KiB", 512 * 1024),
        ("1 MiB", 1024 * 1024),
        ("2 MiB", 2 * 1024 * 1024),
        ("4 MiB", 4 * 1024 * 1024),
        ("8 MiB", 8 * 1024 * 1024),
        ("16 MiB", 16 * 1024 * 1024),
    ]

    private var canCreate: Bool {
        !sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !creating
            && model.isConnected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Create Torrent")
                .font(.headline)

            Form {
                Section("Source & Destination") {
                    HStack {
                        TextField("File or folder to share", text: $sourcePath)
                        Button("File…") { chooseSource(directory: false) }
                        Button("Folder…") { chooseSource(directory: true) }
                    }
                    HStack {
                        TextField("Save .torrent as", text: $outputPath)
                        Button("Choose…") { chooseOutput() }
                    }
                }

                Section("Options") {
                    Picker("Piece size", selection: $pieceSize) {
                        ForEach(Self.pieceSizes, id: \.bytes) { option in
                            Text(option.label).tag(option.bytes)
                        }
                    }
                    Toggle("Private torrent (disables DHT, PeX, LSD)", isOn: $isPrivate)
                    Toggle("Start seeding immediately", isOn: $startSeeding)
                    TextField("Comment", text: $comment, prompt: Text("Optional"))
                        .textFieldStyle(.roundedBorder)
                }

                Section("Trackers & Web Seeds") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Trackers (one URL per line)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("", text: $trackersText, prompt: Text("udp://tracker.example.org:6969/announce"), axis: .vertical)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(3...4)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Web seeds (one URL per line)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("", text: $webSeedsText, prompt: Text("https://mirror.example.org/file"), axis: .vertical)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(2...3)
                    }
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let createdURL {
                HStack(spacing: 8) {
                    Label("Created \(createdURL.lastPathComponent)", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([createdURL])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(creating ? "Hashing & Creating…" : "Create Torrent") {
                    Task { await create() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
            }
        }
        .padding(18)
        .frame(width: 540, height: 670)
        .onAppear {
            if let url = model.creatorInput {
                sourcePath = url.path
                outputPath = url.deletingPathExtension().path + ".torrent"
                model.creatorInput = nil
            }
        }
    }

    private func chooseSource(directory: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directory
        panel.canChooseDirectories = directory
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            sourcePath = url.path
            if outputPath.isEmpty {
                outputPath = url.deletingPathExtension().path + ".torrent"
            }
        }
    }

    private func chooseOutput() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
        let defaultName = URL(fileURLWithPath: sourcePath).deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = (defaultName.isEmpty ? "archive" : defaultName) + ".torrent"
        if panel.runModal() == .OK, let url = panel.url {
            outputPath = url.path
        }
    }

    private func create() async {
        creating = true
        errorMessage = nil
        createdURL = nil
        defer { creating = false }

        let trackers = trackersText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let webSeeds = webSeedsText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        do {
            let result = try await model.createTorrent(CreateTorrentRequest(
                sourcePath: sourcePath,
                outputPath: outputPath,
                pieceSize: pieceSize,
                isPrivate: isPrivate,
                startSeeding: startSeeding,
                comment: comment,
                trackers: trackers,
                webSeeds: webSeeds
            ))
            createdURL = URL(fileURLWithPath: result.outputPath)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
