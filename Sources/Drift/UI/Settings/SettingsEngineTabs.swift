// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Apply Bar for Engine-Backed Settings Tabs

struct EngineSettingsApplyBar: View {
    var model: ListViewModel
    @Bindable var store: EngineSettingsStore

    var body: some View {
        VStack(spacing: 6) {
            if let error = store.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let status = store.statusMessage {
                Label(status, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Text(store.hasPendingChanges
                     ? "You have unsaved engine changes."
                     : "Changes apply to the embedded libtorrent session.")
                    .font(.caption)
                    .foregroundStyle(store.hasPendingChanges ? .primary : .secondary)
                Spacer()
                Button(store.saving ? "Applying…" : "Apply Engine Settings") {
                    Task { await model.applyEngineSettings() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.saving)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(DesignSystem.Palette.windowSurface)
        .overlay(alignment: .top) { Divider().opacity(0.45) }
    }
}

// MARK: - Downloads Tab

struct DownloadsSettingsTab: View {
    var model: ListViewModel
    @Bindable private var app = AppSettings.shared
    @Bindable private var store = EngineSettingsStore.shared
    @Bindable private var watched = WatchedFolderMonitor.shared

    @AppStorage("mac.autoAdd") private var automatic = false
    @AppStorage("mac.askDestination") private var askDestination = false
    @AppStorage("mac.notifyAdd") private var notify = true
    @AppStorage("mac.finderTags") private var finderTags = false
    @State private var showingAddWatch = false

    var body: some View {
        Form {
            Section("macOS Integration") {
                Toggle("Start incoming downloads without asking", isOn: $automatic)
                    .onChange(of: automatic) { _, enabled in if enabled && notify { CompletionMonitor.shared.requestPermission() } }
                Text("Applies to links and torrent files opened from other apps, Spotlight and Finder. Uses the last Add destination and any enabled Smart Folder rules.")
                    .font(.caption).foregroundStyle(.secondary)
                if automatic {
                    Toggle("Ask for a destination when no folder rule matches", isOn: $askDestination)
                    Toggle("Notify when a download is submitted", isOn: $notify)
                        .onChange(of: notify) { _, enabled in if enabled { CompletionMonitor.shared.requestPermission() } }
                }
                Toggle("Copy torrent tags to Finder on completion", isOn: $finderTags)
                Text("Use Download with Drift in Services or the Share menu. Enable the sharing extension in System Settings if needed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            DownloadSchedulerSection(model: model)
            Section("Files & Incomplete Transfers") {
                Toggle("Pre-allocate disk space for all files", isOn: $store.draft.preallocateDisk)
                Toggle("Append .!drift extension to incomplete files", isOn: $store.draft.appendIncompleteExtension)
                Toggle("Automatic torrent management (move on category change)", isOn: $store.draft.autoTorrentManagement)

                Toggle("Keep incomplete torrents in a temporary folder", isOn: $store.draft.incompleteTempDirEnabled)
                if store.draft.incompleteTempDirEnabled {
                    HStack {
                        TextField("Incomplete folder", text: $store.draft.incompleteTempDir)
                            .textFieldStyle(.roundedBorder)
                        Button("Choose…") {
                            if let path = chooseDirectory(initial: store.draft.incompleteTempDir) {
                                store.draft.incompleteTempDir = path
                            }
                        }
                    }
                }
            }

            Section("Watched Folders (Monitored Directories)") {
                if watched.rules.isEmpty {
                    Text("No watched folders configured. Drop .torrent files into a watched folder to add them automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(watched.rules) { rule in
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { rule.enabled },
                                set: { enabled in
                                    var copy = rule
                                    copy.enabled = enabled
                                    watched.updateRule(copy)
                                }
                            ))
                            .labelsHidden()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.folderPath)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(watchRuleSubtitle(rule))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                watched.removeRule(id: rule.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                HStack {
                    Button("Scan Now") { watched.scanNow() }
                        .disabled(watched.rules.isEmpty)
                    Spacer()
                    Button("Add Watched Folder…") { showingAddWatch = true }
                }
            }

            Section("Run External Program on Completion") {
                Toggle("Run external program when a torrent finishes", isOn: $app.runExternalProgramEnabled)
                if app.runExternalProgramEnabled {
                    TextField(
                        "Command",
                        text: $app.externalProgramCommand,
                        prompt: Text("/path/to/script.sh %N %F")
                    )
                    .textFieldStyle(.roundedBorder)
                    Text("Placeholders: %N (name), %F (content path), %R (root path), %L (category), %G (tags), %I (hash), %Z (size bytes).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingAddWatch) {
            AddWatchedFolderSheet(categories: model.categories) { rule in
                watched.addRule(rule)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineSettingsApplyBar(model: model, store: store)
        }
    }

    private func watchRuleSubtitle(_ rule: WatchedFolderRule) -> String {
        var parts: [String] = []
        parts.append(rule.savePath.isEmpty ? "Default save path" : rule.savePath)
        if !rule.category.isEmpty { parts.append("Category: \(rule.category)") }
        parts.append(rule.startAutomatically ? "Auto-start" : "Paused")
        if rule.deleteAfterAdd { parts.append("Delete .torrent") }
        return parts.joined(separator: " · ")
    }
}

private struct AddWatchedFolderSheet: View {
    let categories: [TorrentCategory]
    let onAdd: (WatchedFolderRule) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var folderPath = ""
    @State private var savePath = ""
    @State private var category = ""
    @State private var tagsText = ""
    @State private var startAutomatically = true
    @State private var deleteAfterAdd = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Watched Folder")
                .font(.headline)
            Form {
                HStack {
                    TextField("Folder to monitor", text: $folderPath)
                    Button("Choose…") {
                        if let path = chooseDirectory(initial: folderPath) { folderPath = path }
                    }
                }
                HStack {
                    TextField("Save path override (optional)", text: $savePath)
                    Button("Choose…") {
                        if let path = chooseDirectory(initial: savePath) { savePath = path }
                    }
                }
                Picker("Category", selection: $category) {
                    Text("None").tag("")
                    ForEach(categories) { cat in
                        Text(cat.name).tag(cat.name)
                    }
                }
                TextField("Tags (comma-separated)", text: $tagsText)
                Toggle("Start torrent automatically", isOn: $startAutomatically)
                Toggle("Delete .torrent file after adding", isOn: $deleteAfterAdd)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add Folder") {
                    let tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    onAdd(WatchedFolderRule(
                        folderPath: folderPath,
                        savePath: savePath,
                        category: category,
                        tags: tags,
                        startAutomatically: startAutomatically,
                        deleteAfterAdd: deleteAfterAdd
                    ))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(folderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

// MARK: - Connection Tab

struct NetworkConnectionTab: View {
    var model: ListViewModel
    @Bindable private var store = EngineSettingsStore.shared
    @Bindable private var tunnel = TunnelService.shared
    @State private var interfaces: [String] = []
    @State private var interfaceLabels: [String: String] = [:]

    private func peerRate(_ name: String, _ index: Int) -> Binding<Int> {
        Binding<Int>(
            get: {
                guard let pair = store.draft.peerRates?[name], pair.count == 2 else { return 0 }
                return pair[index]
            },
            set: { value in
                var rates = store.draft.peerRates ?? [:]
                var pair = rates[name] ?? [0, 0]
                if pair.count != 2 { pair = [0, 0] }
                pair[index] = min(1000000, max(0, value))
                rates[name] = pair == [0, 0] ? nil : pair
                store.draft.peerRates = rates
            })
    }

    private var rateInterfaces: [String] {
        let saved = Array((store.draft.peerRates ?? [:]).keys)
        return Set(interfaces + saved).sorted()
    }

    private var outgoingInterfaces: [String] {
        store.draft.outgoingInterface.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            Section("Listening Port & Protocols") {
                Picker("Enabled protocols", selection: $store.draft.protocolMode) {
                    Text("TCP and μTP").tag("both")
                    Text("TCP only").tag("tcp")
                    Text("μTP only").tag("utp")
                }

                Toggle("Use random port on each launch", isOn: $store.draft.randomPort)
                if !store.draft.randomPort {
                    HStack {
                        Text("Listening port")
                        Spacer()
                        TextField("Port", value: $store.draft.listenPort, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 100)
                            .multilineTextAlignment(.trailing)
                    }
                }

                Toggle("Use UPnP / NAT-PMP port forwarding", isOn: Binding(
                    get: { store.draft.enableUPnP || store.draft.enableNATPMP },
                    set: { enabled in
                        store.draft.enableUPnP = enabled
                        store.draft.enableNATPMP = enabled
                    }
                ))
                .disabled(tunnel.enabled || VPNProtection.shared.mode == .system || store.draft.vpnInterface != nil)

                if store.draft.vpnInterface != nil {
                    Text("Port forwarding and local peer discovery are suspended while bound to a VPN.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if tunnel.enabled {
                    Label("UPnP / NAT-PMP is disabled while the WireGuard tunnel is active to prevent IP leaks.", systemImage: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if tunnel.enabled || VPNProtection.shared.mode == .system {
                Section("Network Interface Binding") {
                    Text("Security → Tunnel controls incoming and outgoing connections. Manual network selections are suspended.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
            Section("Network Interface Binding") {
                Picker("Listen interface", selection: Binding(
                    get: { store.draft.listenInterface },
                    set: { store.draft.selectListener($0) }
                )) {
                    Text("Automatic").tag("")
                    if !store.draft.listenInterface.isEmpty && !interfaces.contains(store.draft.listenInterface) {
                        Text("\(store.draft.listenInterface) — unavailable").tag(store.draft.listenInterface)
                    }
                    ForEach(interfaces, id: \.self) { iface in
                        Text(iface).tag(iface)
                    }
                }
                DisclosureGroup("Outgoing peer networks") {
                    ForEach(interfaces + outgoingInterfaces.filter { !interfaces.contains($0) }, id: \.self) { iface in
                        Toggle(outgoingNetworkLabel(iface), isOn: Binding(
                            get: { outgoingInterfaces.contains(iface) },
                            set: { enabled in
                                if SessionSettingsPayload.isVPNAdapter(iface) {
                                    store.draft.selectListener(enabled ? iface : "")
                                    return
                                }
                                var selected = outgoingInterfaces.filter { $0 != iface }
                                if enabled { selected.append(iface) }
                                store.draft.outgoingInterface = selected.joined(separator: ",")
                            }
                        ))
                        .disabled(store.draft.vpnInterface != nil && !SessionSettingsPayload.isVPNAdapter(iface))
                    }
                }
                if let tunnel = store.draft.vpnInterface {
                    if store.draft.proxyType != "none" {
                        Label("Torrent traffic is blocked. Disable the proxy to use interface binding.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else if !interfaces.contains(tunnel) || (!store.hasPendingChanges && model.statistics?.bindingBlocked == true) {
                        Label("Waiting for \(tunnel). Torrent traffic stays paused until this interface returns.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Text("Incoming and outgoing torrent traffic uses only \(tunnel). Check the adapter name after reconnecting. Disconnect the VPN before choosing Automatic to clear the binding. Privacy Shield handles HTTP separately.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(outgoingInterfaces.isEmpty
                        ? "Automatic pins the active IPv4 VPN for incoming and outgoing torrents. If it disconnects, transfers wait for that adapter. Select split tunnels manually."
                        : "New TCP peers use the selected networks. Clear the selection to restore macOS routing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            }

            Section("Torrent bandwidth by network") {
                ForEach(rateInterfaces, id: \.self) { name in
                    HStack {
                        Text(outgoingNetworkLabel(name))
                        Spacer()
                        ForEach(0..<2, id: \.self) { index in
                            Text(index == 0 ? "Down" : "Up")
                            TextField("KiB/s", value: peerRate(name, index), format: .number.grouping(.never))
                                .frame(width: 82)
                        }
                    }
                }
                Text("KiB/s across all peers on each local adapter. Zero means unlimited. Global limits still apply. These settings do not enable additional networks.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Connection Limits") {
                intField("Global maximum connections", value: $store.draft.connectionsLimit)
                intField("Maximum connections per torrent", value: $store.draft.maxConnectionsPerTorrent)
                intField("Global maximum upload slots", value: $store.draft.uploadSlotsLimit)
                intField("Maximum upload slots per torrent", value: $store.draft.maxUploadsPerTorrent)
            }

            Section("Proxy Server") {
                Picker("Proxy type", selection: $store.draft.proxyType) {
                    Text("None").tag("none")
                    Text("SOCKS4").tag("socks4")
                    Text("SOCKS5").tag("socks5")
                    Text("HTTP").tag("http")
                }
                if store.draft.proxyType != "none" {
                    TextField("Host", text: $store.draft.proxyHost, prompt: Text("127.0.0.1"))
                    portField("Port", value: $store.draft.proxyPort)
                    TextField("Username (optional)", text: $store.draft.proxyUsername)
                    SecureField("Password (optional)", text: $store.draft.proxyPassword)
                    Toggle("Use proxy for peer connections", isOn: $store.draft.proxyPeerConnections)
                    Toggle("Use proxy for tracker connections", isOn: $store.draft.proxyTrackerConnections)
                    Toggle("Use proxy for hostname lookups", isOn: $store.draft.proxyHostnames)
                }
            }

            Section("IP Filtering (Blocklists)") {
                Toggle("Enable IP filter (.dat / .p2p blocklist)", isOn: $store.draft.ipFilterEnabled)
                if store.draft.ipFilterEnabled {
                    HStack {
                        TextField("Blocklist file", text: $store.draft.ipFilterPath)
                            .textFieldStyle(.roundedBorder)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            if panel.runModal() == .OK, let url = panel.url {
                                store.draft.ipFilterPath = url.path
                            }
                        }
                    }
                }
                Toggle("Apply IP filter to trackers", isOn: $store.draft.applyIPFilterToTrackers)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineSettingsApplyBar(model: model, store: store)
        }
        .task {
            while !Task.isCancelled {
                interfaces = NetworkInterfaces.localNames()
                interfaceLabels = NetworkInterfaces.friendlyNamesByBSD()
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
            }
        }
    }

    private func outgoingNetworkLabel(_ iface: String) -> String {
        let name = interfaceLabels[iface].map { "\($0) (\(iface))" } ?? iface
        return interfaces.contains(iface) ? name : "\(name) — unavailable"
    }
}

// MARK: - BitTorrent Tab

struct BitTorrentSettingsTab: View {
    var model: ListViewModel
    @Bindable private var store = EngineSettingsStore.shared

    private var trackersBinding: Binding<String> {
        Binding(
            get: { store.draft.defaultTrackers.joined(separator: "\n") },
            set: { text in
                store.draft.defaultTrackers = text
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
        )
    }

    var body: some View {
        Form {
            Section("Privacy & Peer Discovery") {
                Toggle("Enable DHT (decentralized network)", isOn: $store.draft.enableDHT)
                Toggle("Enable PeX (Peer Exchange)", isOn: $store.draft.enablePeX)
                Toggle("Enable Local Peer Discovery (LSD)", isOn: $store.draft.enableLSD)

                Picker("Encryption mode", selection: $store.draft.encryptionMode) {
                    Text("Prefer encryption").tag("prefer")
                    Text("Require encryption").tag("require")
                    Text("Disable encryption").tag("disable")
                }

                Toggle("Enable Anonymous Mode", isOn: $store.draft.anonymousMode)
                Text("Anonymous Mode hides Drift's client fingerprint and disables LSD, UPnP, and NAT-PMP.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Torrent Queueing") {
                intField("Maximum active downloads", value: $store.draft.activeDownloads)
                intField("Maximum active uploads (seeds)", value: $store.draft.activeSeeds)
                intField("Maximum active torrents", value: $store.draft.activeLimit)
                Toggle("Do not count slow torrents in these limits", isOn: $store.draft.dontCountSlowTorrents)
                if store.draft.dontCountSlowTorrents {
                    intField("Download rate threshold (B/s)", value: $store.draft.inactiveDownRate)
                    intField("Upload rate threshold (B/s)", value: $store.draft.inactiveUpRate)
                    intField("Torrent inactivity timer (seconds)", value: $store.draft.autoManageStartup)
                }
            }

            Section("Seeding Limits") {
                Toggle("Seed until share ratio reaches", isOn: Binding(
                    get: { store.draft.seedingRatioLimit >= 0 },
                    set: { store.draft.seedingRatioLimit = $0 ? 2.0 : -1 }
                ))
                if store.draft.seedingRatioLimit >= 0 {
                    HStack {
                        Text("Target ratio")
                        Spacer()
                        TextField("Ratio", value: $store.draft.seedingRatioLimit, format: .number.precision(.fractionLength(2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                            .multilineTextAlignment(.trailing)
                    }
                }

                Toggle("Seed until total seeding time reaches", isOn: Binding(
                    get: { store.draft.seedingTimeLimit >= 0 },
                    set: { store.draft.seedingTimeLimit = $0 ? 1440 : -1 }
                ))
                if store.draft.seedingTimeLimit >= 0 {
                    intField("Max seeding time (minutes)", value: $store.draft.seedingTimeLimit)
                }

                Toggle("Stop seeding when inactive for", isOn: Binding(
                    get: { store.draft.inactiveSeedingTimeLimit >= 0 },
                    set: { store.draft.inactiveSeedingTimeLimit = $0 ? 60 : -1 }
                ))
                if store.draft.inactiveSeedingTimeLimit >= 0 {
                    intField("Inactive seeding limit (minutes)", value: $store.draft.inactiveSeedingTimeLimit)
                }

                Picker("When seeding limit is reached", selection: $store.draft.seedingLimitAction) {
                    Text("Pause / Stop torrent").tag("stop")
                    Text("Remove torrent").tag("remove")
                    Text("Remove torrent and delete files").tag("removeWithFiles")
                }
            }

            Section("Automatically Append Trackers") {
                TextField("", text: trackersBinding, prompt: Text("One tracker URL per line"), axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(3...6)
                    .font(.caption.monospaced())
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineSettingsApplyBar(model: model, store: store)
        }
    }
}

// MARK: - Shared Connection Booster Section

struct ConnectionBoosterSectionView: View {
    let showConnectionTab: () -> Void
    @Bindable private var booster = BoosterSettings.shared
    @State private var tether: NetworkInterfaceChoice?
    @State private var boosterNetworks: [NetworkInterfaceChoice] = []
    @State private var androidDeviceName: String?
    @State private var showingSetup = false

    private var boosterEnabledBinding: Binding<Bool> {
        Binding(
            get: { booster.enabled },
            set: { booster.enabled = $0; TunnelProxy.cancelPinned(); booster.save() }
        )
    }

    var body: some View {
        Toggle("Enable Connection Booster", isOn: boosterEnabledBinding)
        HStack {
            tetherStatus
            Spacer()
            Button("Setup…") { showingSetup = true }
        }
        .sheet(isPresented: $showingSetup) {
            setupSheet
        }
        .task {
            while !Task.isCancelled {
                boosterNetworks = await NetworkInterfaces.activeChoices()
                tether = boosterNetworks.first(where: \.isTetherOrCellular)
                androidDeviceName = tether == nil ? NetworkInterfaces.connectedAndroidUSBDeviceName() : nil
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
            }
        }
        if let androidDeviceName, tether == nil {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "candybarphone")
                    .foregroundStyle(.orange)
                Text("\(androidDeviceName) detected over USB. Install TetherKit to enable Android USB tethering on macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Link("Get TetherKit…", destination: NetworkInterfaces.tetherKitURL)
                    .font(.caption)
            }
            .padding(8)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        if booster.enabled { BoosterNetworkRows(choices: boosterNetworks) }
        Picker("Parallel streams", selection: Binding(
            get: { booster.mode == .auto ? 0 : booster.fixedStreams },
            set: { value in
                booster.mode = value == 0 ? .auto : .fixed
                if value > 0 { booster.fixedStreams = value }
                booster.save()
            }
        )) {
            Text("Auto").tag(0)
            ForEach([1, 2, 4, 8], id: \.self) { Text("\($0)×").tag($0) }
            if booster.mode == .fixed && ![1, 2, 4, 8].contains(booster.fixedStreams) {
                Text("\(booster.fixedStreams)×").tag(booster.fixedStreams)
            }
        }
        .pickerStyle(.segmented)
        Text("Applies to new direct downloads and torrent web seeds. Servers without range support use one stream.")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("Use cellular-dependent interfaces", isOn: $booster.allowCellular)
        Toggle("Auto-boost torrents with web seeds", isOn: $booster.autoBoostWebSeeds)
        Text("Auto adjusts parallel requests as the server and disk respond. Regular torrent peers use Connection settings.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .onChange(of: booster.mode) { booster.save() }
            .onChange(of: booster.fixedStreams) { booster.save() }
            .onChange(of: booster.allowCellular) { TunnelProxy.cancelPinned(); booster.save() }
            .onChange(of: booster.autoBoostWebSeeds) { booster.save() }
        HStack {
            Text("Using an Android phone via USB? Some Android devices require TetherKit drivers on macOS.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Link("TetherKit…", destination: NetworkInterfaces.tetherKitURL)
                .font(.caption)
        }

    }

    private var tetherStatus: some View {
        Label(
            tether.map { "Tether detected: \($0.displayName)" } ?? "No active phone tether detected",
            systemImage: tether == nil ? "iphone.slash" : "iphone"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var setupSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connection Booster Setup")
                .font(.title2.weight(.semibold))
            tetherStatus

            VStack(alignment: .leading, spacing: 12) {
                Text("1. Connect your iPhone or Android phone by USB. Turn on Personal Hotspot / USB Tethering, tap **Trust** if prompted, and leave your Mac connected to Wi-Fi.")
                Text("2. On iPhone: open **System Settings → Network → iPhone USB → Details**, turn off **Disable Unless Needed**, and wait for **Connected**. On Android: if macOS doesn't show a USB tether network, install **TetherKit** (github.com/XiaoMiku01/TetherKit).")
                Text("3. In Drift, open **Connection → Outgoing peer networks**, select **Wi-Fi** and your USB tether interface, then click **Apply Engine Settings**.")
            }
            Text("This applies to new TCP torrent peers. In the Peers tab, check the Local IP column to see which route each peer uses. VPN protection takes precedence over booster routes.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button("Open Drift Connection Settings") {
                    showingSetup = false
                    showConnectionTab()
                }
                Spacer()
                Button("Done") { showingSetup = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 490, alignment: .leading)
    }
}

// MARK: - Speed & Scheduler Tab

struct SpeedSettingsTab: View {
    var model: ListViewModel
    let showConnectionTab: () -> Void
    @Bindable private var speed = SpeedSettings.shared
    @Bindable private var store = EngineSettingsStore.shared

    @State private var scheduleDraft = SpeedSettings.ScheduleConfig()

    private static let weekdays: [(id: Int, short: String)] = [
        (1, "Sun"), (2, "Mon"), (3, "Tue"), (4, "Wed"), (5, "Thu"), (6, "Fri"), (7, "Sat")
    ]

    var body: some View {
        Form {
            Section("Connection Booster") {
                ConnectionBoosterSectionView(showConnectionTab: showConnectionTab)
            }

            Section("Global Transfer Limits") {
                Group {
                    speedRow("Download limit (KiB/s)", value: $speed.downloadLimit)
                    speedRow("Upload limit (KiB/s)", value: $speed.uploadLimit)
                    speedRow("Alternative download limit (KiB/s)", value: $speed.alternativeDownloadLimit)
                    speedRow("Alternative upload limit (KiB/s)", value: $speed.alternativeUploadLimit)
                    Menu(speed.temporaryUntil.map { "Alt Speed until " + $0.formatted(date: .omitted, time: .shortened) } ?? "Temporary Alt Speed") {
                        ForEach([15, 30, 60, 0], id: \.self) { minutes in
                            Button(minutes == 0 ? "End timer" : "\(minutes) minutes") {
                                speed.temporaryAlternative(seconds: minutes * 60) { model.synchronizeSpeedLimits() }
                            }
                        }
                    }
                    Picker("Automatic alternative limits", selection: $speed.networkMode) {
                        Text("Off").tag("Off")
                        Text("Metered networks").tag("Metered")
                        Text("Low Data Mode").tag("Low Data")
                        Text("Either condition").tag("Either")
                    }.onChange(of: speed.networkMode) { model.synchronizeSpeedLimits() }
                    if speed.networkAlternative {
                        Text("This network is using alternative limits. Your regular profile returns when the condition clears.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if speed.powerThrottled {
                        Text("Power saving is using alternative limits until the power condition clears.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Use alternative speed limits", isOn: Binding(
                        get: { speed.alternativeEnabled },
                        set: { if $0 != speed.alternativeEnabled { model.toggleAlternativeSpeed() } }
                    ))
                    HStack {
                        Text("Enter 0 for unlimited.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Apply Speed Limits", action: model.saveSpeedLimits)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .disabled(!speed.loaded)
            }

            Section("Alternative Speed Limits Scheduler") {
                Toggle("Schedule alternative speed limits", isOn: $scheduleDraft.enabled)
                if scheduleDraft.enabled {
                    Picker("Network",selection: $scheduleDraft.condition) {
                        Text("Any network").tag(String?.none)
                        ForEach(["Metered","Low Data","Unrestricted"],id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    DatePicker("From", selection: timeBinding(\.startMinutes), displayedComponents: .hourAndMinute)
                    DatePicker("To", selection: timeBinding(\.endMinutes), displayedComponents: .hourAndMinute)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Active days")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            ForEach(Self.weekdays, id: \.id) { day in
                                let active = scheduleDraft.weekdays.contains(day.id)
                                Button(day.short) {
                                    if active { scheduleDraft.weekdays.remove(day.id) }
                                    else { scheduleDraft.weekdays.insert(day.id) }
                                }
                                .buttonStyle(.bordered)
                                .tint(active ? DesignSystem.Palette.accent : .secondary)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Save Schedule") {
                        speed.saveSchedule(scheduleDraft)
                        if speed.evaluateSchedule() {
                            model.synchronizeSpeedLimits()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section("Rate Limiting Behavior") {
                Toggle("Apply rate limit to transport overhead", isOn: $store.draft.rateLimitIPOverhead)
                Picker("μTP-TCP mixed mode algorithm", selection: $store.draft.mixedModeAlgorithm) {
                    Text("Peer proportional").tag("peer_proportional")
                    Text("Prefer TCP (default)").tag("prefer_tcp")
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineSettingsApplyBar(model: model, store: store)
        }
        .onAppear { scheduleDraft = speed.schedule }
    }

    private func speedRow(_ label: String, value: Binding<Int64>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 110)
                .multilineTextAlignment(.trailing)
        }
    }

    private func timeBinding(_ keyPath: WritableKeyPath<SpeedSettings.ScheduleConfig, Int>) -> Binding<Date> {
        Binding(
            get: {
                let mins = scheduleDraft[keyPath: keyPath]
                var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                comps.hour = mins / 60
                comps.minute = mins % 60
                return Calendar.current.date(from: comps) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                scheduleDraft[keyPath: keyPath] = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            }
        )
    }
}

// MARK: - RSS Settings Tab

struct RSSSettingsTab: View {
    var model: ListViewModel
    @Bindable private var app = AppSettings.shared
    @Bindable private var rss = RSSManager.shared

    @State private var newCookieDomain = ""
    @State private var newCookieHeader = ""

    var body: some View {
        Form {
            Section("RSS Reader") {
                Toggle("Show RSS Feeds in sidebar", isOn: $app.rssEnabled)
                Toggle("Enable fetching RSS feeds periodically", isOn: $rss.fetchingEnabled)
                Stepper("Refresh interval: \(rss.refreshIntervalMinutes) min", value: $rss.refreshIntervalMinutes, in: 1...1440)
                Stepper("Max articles per feed: \(rss.maxArticlesPerFeed)", value: $rss.maxArticlesPerFeed, in: 10...500, step: 10)
            }

            Section("RSS Torrent Auto-Downloader") {
                Toggle("Enable automated downloading of RSS torrents", isOn: $rss.autoDownloadingEnabled)
                HStack {
                    Text("\(rss.feeds.count) feed(s) · \(rss.rules.count) rule(s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open RSS Feeds") {
                        model.toggleRSSPane(true)
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section("Per-Domain Feed Cookies") {
                if rss.cookies.isEmpty {
                    Text("Optional cookies sent when fetching private tracker RSS feeds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(rss.cookies) { cookie in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cookie.domain)
                                    .font(.callout.weight(.medium))
                                Text(cookie.cookieHeader)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                rss.removeCookie(id: cookie.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("", text: $newCookieDomain, prompt: Text("Domain (e.g. tracker.org)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    TextField("", text: $newCookieHeader, prompt: Text("Cookie header (uid=123; pass=abc)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        rss.addCookie(domain: newCookieDomain, header: newCookieHeader)
                        newCookieDomain = ""
                        newCookieHeader = ""
                    }
                    .disabled(newCookieDomain.isEmpty || newCookieHeader.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Advanced Tab

struct AdvancedSettingsTab: View {
    var model: ListViewModel
    @Bindable private var store = EngineSettingsStore.shared
    @State private var searchQuery = ""

    private func matches(_ title: String) -> Bool {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || title.localizedCaseInsensitiveContains(q)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("", text: $searchQuery, prompt: Text("Filter advanced libtorrent settings…"))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            let showNetwork = matches("allow multiple connections per ip")
                || matches("validate https tracker certificates")
                || matches("ssrf mitigation")
                || matches("always announce to all trackers")
                || matches("always announce to all tiers")
                || matches("outgoing port")
                || matches("peer tos dscp")
                || matches("peer turnover")
                || matches("connection speed announces timeout")
                || matches("dht bootstrap nodes")

            if showNetwork {
                Section("Network & Trackers") {
                    if matches("allow multiple connections per ip") {
                        Toggle("Allow multiple connections from the same IP", isOn: $store.draft.allowMultipleConnectionsPerIP)
                    }
                    if matches("validate https tracker certificates") {
                        Toggle("Validate HTTPS tracker certificates", isOn: $store.draft.validateHTTPSTrackers)
                    }
                    if matches("ssrf mitigation") {
                        Toggle("Enable SSRF mitigation", isOn: $store.draft.ssrfMitigation)
                    }
                    if matches("always announce to all trackers") {
                        Toggle("Always announce to all trackers in a tier", isOn: $store.draft.announceToAllTrackers)
                    }
                    if matches("always announce to all tiers") {
                        Toggle("Always announce to all tiers", isOn: $store.draft.announceToAllTiers)
                    }
                    if matches("outgoing port") {
                        portField("Outgoing port (min, 0 = OS default)", value: $store.draft.outgoingPort)
                        intField("Number of outgoing ports", value: $store.draft.numOutgoingPorts)
                    }
                    if matches("peer tos dscp") {
                        intField("Peer ToS / DSCP byte (0-255)", value: $store.draft.peerTOS)
                    }
                    if matches("peer turnover") {
                        intField("Peer turnover percentage", value: $store.draft.peerTurnover)
                        intField("Peer turnover cutoff percentage", value: $store.draft.peerTurnoverCutoff)
                        intField("Peer turnover interval (seconds)", value: $store.draft.peerTurnoverInterval)
                    }
                    if matches("connection speed announces timeout") {
                        intField("Connection speed (attempts/sec)", value: $store.draft.connectionSpeed)
                        intField("Max concurrent HTTP announces", value: $store.draft.maxConcurrentHTTPAnnounces)
                        intField("Tracker completion timeout (s)", value: $store.draft.trackerCompletionTimeout)
                        intField("Peer connect timeout (s)", value: $store.draft.peerConnectTimeout)
                        intField("Piece request timeout (s)", value: $store.draft.requestTimeout)
                    }
                    if matches("dht bootstrap nodes") {
                        TextField("DHT bootstrap nodes", text: $store.draft.dhtBootstrapNodes)
                            .font(.caption.monospaced())
                    }
                }
            }

            let showDisk = matches("aio threads hashing file pool")
                || matches("disk io read write mode cache")
                || matches("checking memory outstanding queued send buffer")

            if showDisk {
                Section("Disk I/O & Buffers") {
                    if matches("aio threads hashing file pool") {
                        intField("Asynchronous I/O threads", value: $store.draft.aioThreads)
                        intField("Hashing threads", value: $store.draft.hashingThreads)
                        intField("File pool size", value: $store.draft.filePoolSize)
                    }
                    if matches("disk io read write mode cache") {
                        Picker("Disk IO read mode", selection: $store.draft.diskIOReadMode) {
                            Text("Enable OS cache").tag("enable_os_cache")
                            Text("Disable OS cache").tag("disable_os_cache")
                        }
                        Picker("Disk IO write mode", selection: $store.draft.diskIOWriteMode) {
                            Text("Enable OS cache").tag("enable_os_cache")
                            Text("Disable OS cache").tag("disable_os_cache")
                            Text("Write-through").tag("write_through")
                        }
                    }
                    if matches("checking memory outstanding queued send buffer") {
                        intField("Checking memory usage (MiB blocks)", value: $store.draft.checkingMemUsage)
                        intField("Max queued disk write bytes", value: $store.draft.maxQueuedDiskBytes)
                        intField("Send buffer watermark (bytes)", value: $store.draft.sendBufferWatermark)
                        intField("Send buffer low watermark (bytes)", value: $store.draft.sendBufferLowWatermark)
                        intField("Send buffer watermark factor (%)", value: $store.draft.sendBufferWatermarkFactor)
                        intField("Max outgoing request queue", value: $store.draft.maxOutRequestQueue)
                        intField("Max allowed incoming request queue", value: $store.draft.maxAllowedInRequestQueue)
                    }
                }
            }

            let showChoking = matches("upload choking algorithm")
                || matches("seed choking algorithm")
                || matches("suggest mode piece")
                || matches("recheck completion resume interval")

            if showChoking {
                Section("Choking & Session Behavior") {
                    if matches("upload choking algorithm") {
                        Picker("Upload slots behavior", selection: $store.draft.chokingAlgorithm) {
                            Text("Fixed slots").tag("fixed_slots")
                            Text("Upload rate based").tag("rate_based")
                        }
                    }
                    if matches("seed choking algorithm") {
                        Picker("Upload choking algorithm (seeding)", selection: $store.draft.seedChokingAlgorithm) {
                            Text("Round-robin").tag("round_robin")
                            Text("Fastest upload").tag("fastest_upload")
                            Text("Anti-leech").tag("anti_leech")
                        }
                    }
                    if matches("suggest mode piece") {
                        Picker("Send upload piece suggestions", selection: $store.draft.suggestMode) {
                            Text("Off").tag("no_piece_suggestions")
                            Text("Suggest read cache").tag("suggest_read_cache")
                        }
                    }
                    if matches("recheck completion resume interval") {
                        Toggle("Recheck torrents on completion", isOn: $store.draft.autoRecheckOnCompletion)
                        intField("Save resume data interval (seconds)", value: $store.draft.resumeSaveInterval)
                    }
                }
            }

            Section {
                HStack {
                    Button("Reset Advanced Defaults") {
                        store.resetAdvancedToDefaults()
                    }
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineSettingsApplyBar(model: model, store: store)
        }
    }
}

// MARK: - Helpers

private func intField(_ label: String, value: Binding<Int>) -> some View {
    HStack {
        Text(label)
        Spacer()
        TextField("", value: value, format: .number)
            .textFieldStyle(.roundedBorder)
            .frame(width: 110)
            .multilineTextAlignment(.trailing)
    }
}

private func portField(_ label: String, value: Binding<Int>) -> some View {
    HStack {
        Text(label)
        Spacer()
        TextField("", value: value, format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder)
            .frame(width: 110)
            .multilineTextAlignment(.trailing)
    }
}

@MainActor
private func chooseDirectory(initial: String) -> String? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    let expanded = NSString(string: initial).expandingTildeInPath
    if !expanded.isEmpty {
        panel.directoryURL = URL(fileURLWithPath: expanded)
    }
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    return url.path
}

private struct BoosterNetworkRows: View {
    let choices: [NetworkInterfaceChoice]
    @Bindable private var routes = BoosterRoutes.shared
    @Bindable private var booster = BoosterSettings.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 10) {
                Text("Download networks").font(.headline)
                if choices.isEmpty && routes.selected.isEmpty {
                    Text("No active download networks detected.").foregroundStyle(.secondary)
                }
                ForEach(choices) { choice in
                    let blocked = choice.isTetherOrCellular && !booster.allowCellular
                    HStack {
                        Toggle(choice.displayName, isOn: Binding(
                            get: { routes.selected.contains(choice.id) },
                            set: { if $0 { routes.selected.insert(choice.id) } else { routes.selected.remove(choice.id) } }
                        ))
                        .toggleStyle(.checkbox)
                        .disabled(blocked && !routes.selected.contains(choice.id))
                        Spacer()
                        if blocked {
                            Text("Metered · disabled").foregroundStyle(.secondary)
                        } else if routes.selected.contains(choice.id) {
                            let id = choice.id
                            let bytes = routes.used(id, at: context.date)
                            let budget = routes.budgets[id, default: 0]
                            Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) + " today")
                                .font(.caption)
                                .foregroundStyle(budget > 0 && bytes / 900000 >= budget ? Color.orange : Color.secondary)
                            TextField("Daily budget", value: Binding(
                                get: { routes.budgets[id] ?? 0 },
                                set: { routes.budgets[id] = max(0, $0) }
                            ), format: .number)
                            .labelsHidden().multilineTextAlignment(.trailing).frame(width: 72)
                            Text("MB/day").fixedSize()
                        }
                    }
                }
                ForEach(routes.selected.subtracting(choices.map(\.id)).sorted(), id: \.self) { id in
                    HStack {
                        Text("\(id) · Offline").foregroundStyle(.orange)
                        Spacer()
                        Button("Forget") { routes.selected.remove(id) }
                    }
                }
                Text(TunnelProxy.isRequired ? "Privacy Shield controls routing. Network selection is suspended." :
                    "Select networks for direct downloads and web seeds. Clear all for default routing. Daily budgets reset at midnight. Set 0 for unlimited.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
