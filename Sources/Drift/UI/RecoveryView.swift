// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct RecoveryView: View {
    let model: ListViewModel
    private let engine = EmbeddedEngine.shared
    @State private var versions = [URL]()
    @State private var password = ""
    @State private var message = ""
    @State private var busy = false
    @State private var preview: LibraryArchive?
    @State private var sharedReview = false
    @State private var selected = Set<String>()
    @State private var settings = false
    @State private var folders = true
    @State private var schedules = false
    @State private var tags = true
    @State private var destination: String?
    private let sync = SettingsSync.shared
    @State private var scope = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.recoveryReport.isEmpty { Text(model.recoveryReport).foregroundStyle(.orange) }
            let missing = model.torrents.filter(\.driveMissing)
            if let first = missing.first {
                let count = missing.count == 1 ? "1 transfer" : "\(missing.count) transfers"
                Label("Waiting for drive · \(count) · \(first.savePath)", systemImage:"externaldrive.badge.exclamationmark")
                    .lineLimit(2).foregroundStyle(.orange)
            }
            if let preview { review(preview) } else { browser }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message).lineLimit(3).textSelection(.enabled)
            }.font(.callout)
        }.disabled(busy).task { versions = await engine.vault.versions() }
    }

    private var browser: some View {
        VStack(alignment:.leading, spacing:12) {
            HStack {
                Text("On this Mac").font(.headline)
                Spacer()
                Button("Save snapshot") { run {
                    try await engine.vault.save(capture(0), kind:"Snapshot")
                    message = "Saved locally."
                } }.keyboardShortcut("s",modifiers:.command)
            }
            Text("The last 25 snapshots and removals include torrent metadata, not downloaded files.").font(.callout)
            List(versions, id: \.self) { url in
                HStack {
                    let parts = url.lastPathComponent.split(separator:"-")
                    Text(parts.dropFirst().first.map(String.init) ?? "Backup")
                    Spacer()
                    Text(Date(timeIntervalSince1970:(Double(parts.first ?? "") ?? 0)/1000).formatted())
                    Button("Review") { run { show(try await engine.vault.read(url)) } }
                }
            }.overlay { if versions.isEmpty { Text("No recovery history yet").foregroundStyle(.secondary) } }
            Text("Encrypted transfer").font(.headline)
            Picker("Export",selection:$scope) {
                Text("Library").tag(0)
                Text("Selection").tag(3)
                Text("Settings & rules").tag(1)
                Text("Rule presets").tag(2)
            }.pickerStyle(.segmented)
            HStack {
                if let pending = sync.pending {
                    Button("Review shared changes") { show(pending,shared:true) }
                    Button("Dismiss") { sync.stop() }
                } else if sync.active {
                    Button("Stop sharing") { sync.stop() }
                } else {
                    Button("Sync via iCloud Drive…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.message = "Choose a private iCloud Drive folder. Drift shares encrypted settings and rules until quit. Incoming changes pause sync for review."
                        if panel.runModal() == .OK, let url = panel.url {
                            sync.connect(url,password:password)
                            password = ""
                        }
                    }.disabled(password.count < 12)
                }
                Text(sync.status.isEmpty ? "Share encrypted settings and rules for this session." : sync.status).font(.callout)
            }
            HStack {
                SecureField("Password · 12+ characters",text:$password).accessibilityLabel("Backup password, at least 12 characters")
                Button("Export…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = ["Library","Settings","Rules","Selection"][scope] + ".driftbackup"
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    run {
                        try await engine.vault.write(capture(scope),to:url,password:password)
                        password = ""
                        message = "Encrypted backup saved."
                    }
                }.disabled(password.count < 12 || (scope == 3 && model.selectedIDs.isEmpty))
                Button("Import…") {
                    let panel = NSOpenPanel()
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    run { show(try await engine.vault.read(url,password:password)) }
                }.disabled(password.count < 12)
            }
        }
    }

    private func capture(_ scope: Int) async throws -> LibraryArchive {
        var archive = LibraryArchive(folders: TransferLibrary.shared.folders)
        if scope != 2 { archive.settings = .init() }
        if scope == 0 || scope == 3 {
            guard model.isConnected else { throw VaultError.missing }
            let rows = scope == 0 ? model.torrents : model.torrents.filter { model.selectedIDs.contains($0.id) }
            if scope == 3 {
                guard !rows.isEmpty else { throw VaultError.missing }
                archive = LibraryArchive()
            }
            let ids = Set(rows.map(\.id))
            archive.tags = scope == 0 ? model.tags : Set(rows.flatMap(\.tags)).sorted()
            archive.schedules = TorrentScheduleStore.shared.allSchedules.filter { ids.contains($0.key) }
            archive.items = try await engine.snapshot(rows)
        }
        return archive
    }

    private func show(_ archive: LibraryArchive,shared:Bool = false) {
        sharedReview = shared
        preview = archive
        selected = Set(archive.items.map(\.id)).subtracting(model.torrents.map(\.id))
        settings = false
        folders = true
        tags = true
        schedules = false
        destination = nil
        password = ""
    }

    private func review(_ archive: LibraryArchive) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Text(archive.date.formatted()).font(.headline)
            Text("Existing torrents are skipped. New torrents start paused unless you enable schedules. Imported rules require manual activation.").font(.callout)
            HStack {
                if archive.settings != nil { Toggle("Replace preferences",isOn:$settings) }
                if !archive.folders.isEmpty { Toggle("Merge \(archive.folders.count) rules",isOn:$folders) }
                if !archive.tags.isEmpty { Toggle("Add tags",isOn:$tags) }
            }
            if !archive.schedules.isEmpty { Toggle("Enable schedules for restored torrents",isOn:$schedules) }
            if !archive.items.isEmpty {
                HStack {
                    Text("\(selected.count) selected")
                    Button("All") { selected = Set(archive.items.map(\.id)).subtracting(model.torrents.map(\.id)) }
                    Button("None") { selected.removeAll() }
                    Spacer()
                    Button("Change folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        if panel.runModal() == .OK { destination = panel.url?.path }
                    }
                }
                Text(destination ?? "Use original locations").lineLimit(1)
                let existing = Set(model.torrents.map(\.id))
                List(archive.items) { item in
                    Toggle(item.name,isOn:Binding(get:{selected.contains(item.id)},set:{ on in
                        if on { selected.insert(item.id) } else { selected.remove(item.id) }
                    })).disabled(existing.contains(item.id)).help(item.path)
                }
            } else { Spacer() }
            let hasChanges = archive.hasRestoreSelection(selected: selected, settings: settings, folders: folders, tags: tags)
            HStack {
                Button("Back") { preview = nil }
                Spacer()
                Button("Restore selection") { run { try await restore(archive) } }.disabled(!model.isConnected || !hasChanges)
            }
        }
    }

    private func restore(_ archive: LibraryArchive) async throws {
        guard archive.hasRestoreSelection(selected: selected, settings: settings, folders: folders, tags: tags) else { return }
        if settings || (sharedReview && folders && !archive.folders.isEmpty) {
            try await engine.vault.save(capture(1),kind:"Preferences")
        }
        if settings, let preferences = archive.settings {
            preferences.apply(to:model)
        }
        if folders && !archive.folders.isEmpty {
            let library = TransferLibrary.shared
            var merged = library.folders
            let indices = Dictionary(merged.enumerated().map { ($1.id,$0) },uniquingKeysWith:{ first,_ in first })
            for rule in archive.folders {
                var safe = rule
                safe.automatic = false
                safe.filters.routing = "Manual"
                safe.filters.cleanupDays = 0
                if let index = indices[rule.id] {
                    if sharedReview && merged[index] != rule { merged[index] = safe }
                } else { merged.append(safe) }
            }
            library.folders = merged
        }
        if tags && !archive.tags.isEmpty { engine.createTags(archive.tags) }
        var count = 0
        var failures = [String]()
        for item in archive.items where selected.contains(item.id) {
            do {
                try await engine.restore(item,destination:destination)
                if schedules, let schedule = archive.schedules[item.id] {
                    TorrentScheduleStore.shared.setSchedule(schedule,for:item.id)
                }
                count += 1
            } catch { failures.append(item.name + " · " + error.localizedDescription) }
        }
        let restored = count == 1 ? "1 torrent" : "\(count) torrents"
        if let failure = failures.first {
            message = "Restored \(restored). \(failures.count) incomplete. " + failure
        } else {
            message = count == 0 ? "Applied selected library changes." : "Restored \(restored)."
        }
        if sharedReview { sync.reviewed() }
        preview = nil
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do { try await operation() } catch { message = error.localizedDescription }
            versions = await engine.vault.versions()
        }
    }
}
