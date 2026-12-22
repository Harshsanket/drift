// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct SetupDetailSheet: View {
    let destination: SetupDestination
    let model: ListViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var backupFolder = ""
    @State private var filesFolder = AppSettings.shared.defaultSavePath
    @State private var searchURL = ExternalSearchSettings.shared.baseURL
    @State private var searchKey = ""
    @State private var status: String?
    @State private var working = false
    @Bindable private var plugins = PluginsManager.shared
    @Bindable private var booster = BoosterSettings.shared
    @Bindable private var app = AppSettings.shared
    @Bindable private var externalSearch = ExternalSearchSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(destination.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            switch destination {
            case .migration: migration
            case .search: search
            case .plugins: recommendedPlugins
            case .booster: boosterSetup
            case .protection:
                Text("Use System VPN to require an existing VPN, or import a WireGuard profile for Drift’s private tunnel. Both modes pause transfers when the VPN is unavailable.")
                Text("Peer Protection applies rules to torrent peer connections.")
                Button("Open Tunnel & Peer Settings…") { settings(.protection) }
            }
            if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(working)
            }
        }
        .padding(22).frame(width: 490)
        .interactiveDismissDisabled(working)
    }

    private var migration: some View {
        Group {
            Text("Choose your qBittorrent backup and the folder containing the downloaded files. Imported torrents start paused.")
            HStack {
                TextField("Backup folder", text: $backupFolder)
                Button("Find Backup") {
                    working = true
                    Task {
                        let found = await Task.detached(priority: .userInitiated) { QBitBackup.locate() }.value
                        if let found { backupFolder = found.path }
                        status = found == nil ? "No backup found. Choose the BT_backup folder manually." : nil
                        working = false
                    }
                }
                Button("Choose…") {
                    backupFolder = chooseSetupFolder(prompt: "Choose Backup Folder", currentPath: backupFolder)?.path ?? backupFolder
                }
            }
            HStack {
                TextField("Existing downloads folder", text: $filesFolder)
                Button("Choose…") {
                    filesFolder = chooseSetupFolder(prompt: "Choose Existing Downloads Folder", currentPath: filesFolder)?.path ?? filesFolder
                }
            }
            Button(working ? "Working…" : "Import Paused") { Task { await importBackup() } }
                .disabled(working || !model.isConnected
                    || backupFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || filesFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !model.isConnected {
                Text("Waiting for the torrent engine. You can also import later from Settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(working)
    }

    private var search: some View {
        Group {
            Text("Add indexers in Jackett or Prowlarr, then enter its URL and API key.")
            TextField("Jackett or Prowlarr URL", text: $searchURL)
            SecureField(ExternalSearchSettings.shared.isConfigured ? "API key saved · enter to replace" : "API key",
                        text: $searchKey)
            Button("Save Connection") {
                do {
                    try ExternalSearchSettings.shared.save(baseURL: searchURL, apiKey: searchKey)
                    searchURL = ExternalSearchSettings.shared.baseURL
                    searchKey = ""
                    status = "Search connection saved."
                } catch {
                    status = error.localizedDescription
                }
            }
        }
    }

    private var boosterSetup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { booster.enabled },
                set: { booster.enabled = $0; booster.save() }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Connection Booster").font(.headline)
                    Text("Accelerates torrents by pulling pieces in parallel from HTTP web seeds or direct mirrors.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 6) {
                Text("Requirements to work").font(.subheadline.weight(.semibold))
                Label("A torrent with an HTTP/HTTPS web seed (url-list) or a direct mirror URL to the exact same file.", systemImage: "link")
                Label("A mirror server that supports HTTP byte-range requests (Accept-Ranges: bytes).", systemImage: "arrow.left.arrow.right")
                Label("An active Wi-Fi, Ethernet, or USB-tethered connection (allow cellular in Settings for phone hotspots).", systemImage: "network")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            Toggle("Auto-boost torrents with web seeds", isOn: Binding(
                get: { booster.autoBoostWebSeeds },
                set: { booster.autoBoostWebSeeds = $0; booster.save() }
            ))
            .disabled(!booster.enabled)

            Button("Advanced Booster Settings…") { settings(.booster) }
                .font(.caption)
        }
    }

    private var recommendedPlugins: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recommended add-ons to improve torrent discovery, speed, and peer protection:")
                .font(.callout).foregroundStyle(.secondary)

            ForEach(plugins.plugins.filter { $0.id == "trackers-sync" || $0.id == "ip-blocklist" }) { plugin in
                let busy = plugins.busyPluginIDs.contains(plugin.id)
                HStack(alignment: .center, spacing: 10) {
                    Toggle("", isOn: Binding(
                        get: { plugin.enabled },
                        set: { model.setPluginEnabled($0, id: plugin.id) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(plugin.name).font(.headline)
                            if plugin.updateAvailable {
                                Text("Update available")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                            }
                        }
                        Text(plugin.summary).font(.caption).foregroundStyle(.secondary)
                        Text(plugin.statusText).font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button(busy ? "Installing…" : (plugin.lastUpdated == nil ? "Install & Sync" : "Sync")) {
                        Task { await model.runPluginAction(id: plugin.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(busy || !model.isConnected)
                }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(alignment: .center, spacing: 10) {
                Toggle("", isOn: $app.rssEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("RSS Feeds & Auto-Downloader").font(.headline)
                    Text("Automatically grab new torrent releases from RSS/Atom feeds.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(app.rssEnabled ? "Enabled" : "Off")
                    .font(.caption).foregroundStyle(app.rssEnabled ? Color.accentColor : .secondary)
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))

            let searchEnabled = plugins.plugins.first { $0.id == "external-search" }?.enabled ?? true
            HStack(alignment: .center, spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { searchEnabled },
                    set: { model.setPluginEnabled($0, id: "external-search") }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Jackett / Prowlarr Torrent Search").font(.headline)
                    Text("Search public and private torrent indexers directly inside Drift.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(searchEnabled ? (externalSearch.isConfigured ? "Connected" : "On") : "Off")
                    .font(.caption).foregroundStyle(searchEnabled ? Color.accentColor : .secondary)
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func importBackup() async {
        working = true
        defer { working = false }
        let backup = NSString(string: backupFolder.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
        let files = NSString(string: filesFolder.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
        let result = await EmbeddedEngine.shared.importQbittorrent(backupPath: backup, savePath: files, start: false)
        model.refresh()
        status = "Imported \(result.imported), skipped \(result.skipped)."
        if let error = result.errors.first { status?.append(" " + error) }
    }

    private func settings(_ destination: SetupDestination) {
        model.setupSettingsDestination = destination
        dismiss()
    }
}
