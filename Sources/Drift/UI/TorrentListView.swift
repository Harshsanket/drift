// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import QuickLookUI
import SwiftUI

struct TorrentListView: View {
    @Bindable var model: ListViewModel
    let dockClearance: CGFloat

    var body: some View {
        Table(
            model.filtered,
            selection: $model.selectedIDs,
            sortOrder: $model.sortOrder,
            columnCustomization: $model.columnCustomization
        ) {
            baseColumns(model)

            midColumns(model)
            tailColumns(model)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let torrent = model.filtered.first(where: { ids.contains($0.id) }) {
                TorrentRowMenu(model: model, torrent: torrent, targets: Array(ids))
            }
        }
        .tableStyle(.inset)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectHidden(true, for: .bottom)
        // Selection clicks trigger a SwiftUI re-render of the table whose
        // implicit animation eased every row/cell from its un-padded
        // mid-render geometry to the final one — a visible ~5pt/10pt shift
        // for a few hundred ms after every click. Table updates never need
        // animation, so strip it from the whole update transaction.
        .transaction { $0.animation = nil }
        // SwiftUI draws its own alternating background at the default 24pt row
        // metric behind the AppKit table; the probe stripes the actual rows,
        // but SwiftUI's pattern used to leak into the empty area below the last
        // row at the wrong pitch. Disable it and let the probe own striping.
        .alternatingRowBackgrounds(.disabled)
        .background {
            TorrentTableProbeView(model: model, dockClearance: dockClearance)
        }
        .overlay {
            if model.filtered.isEmpty {
                GeometryReader { proxy in
                    let available = max(0, proxy.size.height - dockClearance - 28)
                    Group {
                        if available >= 200 {
                            emptyState
                        } else if model.isConnected {
                            VStack(spacing: 8) {
                                Text(model.torrents.isEmpty ? "No Torrents" : "No Matching Torrents")
                                    .font(.headline)
                                if model.torrents.isEmpty {
                                    Button("Add Torrent…") { model.showAddSheet = true }
                                } else {
                                    Button("Clear Filters", action: model.clearTorrentFilters)
                                }
                            }
                        } else {
                            Text(model.connectionState.label)
                        }
                    }
                    .frame(width: proxy.size.width, height: available)
                    .clipped()
                    .offset(y: 28)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if model.removalToken != nil && model.isConnected {
                HStack(spacing: 12) {
                    Text("Torrent removed. Files kept.")
                    Button("Undo", action: model.undoRemoval)
                        .help("Restore paused and check files on resume")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, dockClearance + 12)
            }
        }
        .alert(
            model.pendingRemovalDeletesFiles ? "Delete Files?" : "Remove Torrent?",
            isPresented: Binding(
                get: { model.pendingRemoval != nil },
                set: { if !$0 { model.cancelRemoval() } }
            )
        ) {
            if model.pendingRemovalDeletesFiles {
                Button("Delete Files", role: .destructive) {
                    model.confirmRemoval(deleteFiles: true)
                }
                Button("Remove Torrent Only", role: .destructive) {
                    model.confirmRemoval()
                }
            } else {
                Button("Remove", role: .destructive) {
                    model.confirmRemoval()
                }
                Button("Remove + Delete Files", role: .destructive) {
                    model.confirmRemoval(deleteFiles: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
        .alert(
            dialogTitle,
            isPresented: Binding(
                get: { model.activeDialog != nil },
                set: { if !$0 { model.cancelDialog() } }
            )
        ) {
            switch model.activeDialog {
            case .createCategory, .editCategory:
                TextField("Category", text: $model.pendingText)
                TextField("Save path (optional)", text: $model.pendingText2)
            default:
                TextField(dialogPrompt, text: $model.pendingText)
            }
            Button("OK") {
                model.confirmDialog()
            }
            Button("Cancel", role: .cancel) {
                model.cancelDialog()
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.isConnected {
            if model.torrents.isEmpty {
                ContentUnavailableView {
                    Label("No Torrents", systemImage: "tray")
                } description: {
                    Text("Add a magnet link or .torrent file to get started.")
                } actions: {
                    Button("Add Torrent…") { model.showAddSheet = true }
                }
            } else {
                ContentUnavailableView {
                    Label("No Matching Torrents", systemImage: "line.3.horizontal.decrease")
                } description: {
                    Text("Try a different search or clear the active filters.")
                } actions: {
                    Button("Clear Filters", action: model.clearTorrentFilters)
                }
            }
        } else if model.connectionState == .connecting {
            ProgressView("Starting the torrent engine…")
        } else {
            ContentUnavailableView {
                Label("Engine Unavailable", systemImage: "bolt.horizontal.circle")
            } description: {
                Text(model.connectionState.label)
            } actions: {
                Button("Open Settings…") { WindowOpener.openSettings?() }
            }
        }
    }

    private var dialogTitle: String {
        switch model.activeDialog {
        case .rename: "Rename Torrent"
        case .setLocation: "Set Save Location"
        case .createCategory: "New Category"
        case .editCategory(let name): "Edit Category — \(name)"
        case .newTag: "New Tag"
        case .addTracker, .addWebSeed: "Add Tracker"
        case .editTracker, .editWebSeed: "Edit Tracker"
        case nil: ""
        }
    }

    private var dialogPrompt: String {
        switch model.activeDialog {
        case .rename: "Name"
        case .setLocation: "Location"
        case .createCategory: "Category"
        case .editCategory: "Save path (optional)"
        case .newTag: "Tag"
        case .addTracker, .addWebSeed: "URLs (separate multiple by spaces or lines)"
        case .editTracker, .editWebSeed: "URL"
        case nil: ""
        }
    }

    private var removalMessage: String {
        guard let ids = model.pendingRemoval else { return "" }
        let deletes = model.pendingRemovalDeletesFiles
        let files = deletes
            ? (ids.count == 1
                ? " and its downloaded files will be deleted"
                : " and their downloaded files will be deleted")
            : ""
        if ids.count == 1, let id = ids.first,
           let torrent = model.torrents.first(where: { $0.id == id }) {
            return "“\(torrent.name)” will be removed\(files)."
        }
        return ids.count == 1
            ? "1 torrent will be removed\(files)."
            : "\(ids.count) torrents will be removed\(files)."
    }
}

struct RowHeightMenu: View {
    @AppStorage("drift.tableRowHeight") private var height = Double(DesignSystem.Metrics.tableRowHeight)

    var body: some View {
        Menu("Row Height") {
            Picker("Row Height", selection: $height) {
                Text("Compact").tag(28.0)
                Text("Standard").tag(34.0)
                Text("Large").tag(42.0)
                Text("Extra Large").tag(52.0)
            }
            .pickerStyle(.inline)
        }
    }
}

private extension View {
    /// The native table controls vertical spacing.
    func tableCell(_ alignment: Alignment = .leading) -> some View {
        self
            .padding(.horizontal, DesignSystem.Metrics.tableCellHPad)
            .frame(maxWidth: .infinity, alignment: alignment)
            .lineLimit(1)
    }
}

@TableColumnBuilder<TorrentSummary, KeyPathComparator<TorrentSummary>>
@MainActor private func midColumns(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    seedsColumn(model)
    peersColumn(model)
    ratioColumn(model)
}

@TableColumnBuilder<TorrentSummary, KeyPathComparator<TorrentSummary>>
@MainActor private func tailColumns(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    addedColumn(model)
    categoryColumn(model)
    tagsColumn(model)
}

func rowForegroundStyle(_ style: some ShapeStyle, selected: Bool) -> AnyShapeStyle {
    selected ? AnyShapeStyle(.primary) : AnyShapeStyle(style)
}

// Extraction keeps the Table's column closure small enough to type-check.
@TableColumnBuilder<TorrentSummary, KeyPathComparator<TorrentSummary>>
@MainActor private func baseColumns(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn("Name", sortUsing: KeyPathComparator(\TorrentSummary.name)) { torrent in
        let selected = model.selectedIDs.contains(torrent.id)
        HStack(spacing: DesignSystem.Spacing.sm) {
            Image(systemName: torrent.status.systemImage)
                .foregroundStyle(rowForegroundStyle(torrent.status.tint, selected: selected))
            Text(torrent.name)
                .lineLimit(1)
                .truncationMode(.tail)
            if let health = torrent.swarmHealth {
                Image(systemName: health.symbol)
                    .font(.caption)
                    .foregroundStyle(rowForegroundStyle(health.tint, selected: selected))
                    .accessibilityLabel(health.rawValue)
                    .help(torrent.swarmExplanation(globalLimit: SpeedSettings.shared.activeLimits?.download ?? 0))
            }
            if DownloadCenter.shared.eligibility(for: torrent.id)?.boostable == true {
                Image(systemName: "bolt.horizontal.fill")
                    .foregroundStyle(rowForegroundStyle(Color.orange, selected: selected))
                    .font(.caption2)
                    .help("Boostable — this torrent reports HTTP web seeds (use its context menu)")
            }
        }
        .tableCell(.leading)
        .exportCompleted(MacInput.target(torrent))
    }
    .width(min: 140, ideal: 230)

    TableColumn("Status", sortUsing: KeyPathComparator(\TorrentSummary.status)) { torrent in
        let selected = model.selectedIDs.contains(torrent.id)
        TransferStatusLabel(torrent: torrent)
            .foregroundStyle(rowForegroundStyle(torrent.status.tint, selected: selected))
            .tableCell(.leading)
    }
    .width(min: 94, ideal: 132)
    .customizationID("status")

    TableColumn("Progress", sortUsing: KeyPathComparator(\TorrentSummary.progress)) { torrent in
        let selected = model.selectedIDs.contains(torrent.id)
        HStack(spacing: DesignSystem.Spacing.sm) {
            ProgressView(value: torrent.progress)
                .progressViewStyle(.linear)
                .tint(selected ? Color.white : torrent.status.tint)
            Text(DesignSystem.Format.percent(torrent.progress))
                .monospacedDigit()
                .foregroundStyle(rowForegroundStyle(.secondary, selected: selected))
                .fixedSize()
        }
        .tableCell(.leading)
    }
    .width(min: 100, ideal: 112)
    .customizationID("progress")

    TableColumn("Size", sortUsing: KeyPathComparator(\TorrentSummary.size)) { torrent in
        Text(DesignSystem.Format.size(torrent.size))
            .minimumScaleFactor(0.85)
            .monospacedDigit()
            .tableCell(.trailing)
    }
    .width(min: 64, ideal: 86)
    .customizationID("size")

    TableColumn("DL", sortUsing: KeyPathComparator(\TorrentSummary.downloadSpeed)) { torrent in
        let selected = model.selectedIDs.contains(torrent.id)
        let style: AnyShapeStyle = torrent.downloadSpeed > 0
            ? AnyShapeStyle(DesignSystem.Palette.downloading)
            : AnyShapeStyle(.secondary)
        Text(DesignSystem.Format.speed(torrent.downloadSpeed))
            .minimumScaleFactor(0.85)
            .help(DesignSystem.Format.speed(torrent.downloadSpeed))
            .monospacedDigit()
            .foregroundStyle(rowForegroundStyle(style, selected: selected))
            .tableCell(.trailing)
    }
    .width(min: 62, ideal: 76, max: 320)
    .customizationID("downloadSpeed")

    TableColumn("UP", sortUsing: KeyPathComparator(\TorrentSummary.uploadSpeed)) { torrent in
        let selected = model.selectedIDs.contains(torrent.id)
        let style: AnyShapeStyle = torrent.uploadSpeed > 0
            ? AnyShapeStyle(DesignSystem.Palette.seeding)
            : AnyShapeStyle(.secondary)
        Text(DesignSystem.Format.speed(torrent.uploadSpeed))
            .minimumScaleFactor(0.85)
            .help(DesignSystem.Format.speed(torrent.uploadSpeed))
            .monospacedDigit()
            .foregroundStyle(rowForegroundStyle(style, selected: selected))
            .tableCell(.trailing)
    }
    .width(min: 62, ideal: 76, max: 320)
    .customizationID("uploadSpeed")

    TableColumn("ETA", sortUsing: KeyPathComparator(\TorrentSummary.etaSortKey)) { torrent in
        Text(torrent.etaText)
            .monospacedDigit()
            .tableCell(.trailing)
    }
    .width(min: 54, ideal: 70)
    .customizationID("eta")
}

// Extraction keeps the Table's column closure small enough to type-check.
// Secondary columns share one concrete cell view so the helper functions can
// name TableColumn's four generics directly.
private struct TorrentCellView: View {
    let alignment: HorizontalAlignment
    let text: Text
    var truncates = false
    var tint: Color?
    var isSelected = false

    var body: some View {
        text
            .monospacedDigit()
            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : (tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary)))
            .lineLimit(1)
            .truncationMode(truncates ? .middle : .tail)
            .padding(.horizontal, DesignSystem.Metrics.tableCellHPad)
            .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }
}

@MainActor private func categoryColumn(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn(
        "Category",
        sortUsing: KeyPathComparator(\TorrentSummary.categorySortKey)
    ) { torrent in
        TorrentCellView(
            alignment: .leading,
            text: Text(torrent.category ?? "—"),
            isSelected: model.selectedIDs.contains(torrent.id)
        )
    }
    .width(min: 66, ideal: 100)
    .customizationID("category")
    .defaultVisibility(.hidden)
}

@MainActor private func tagsColumn(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn(
        "Tags",
        sortUsing: KeyPathComparator(\TorrentSummary.tagsSortKey)
    ) { torrent in
        TorrentCellView(
            alignment: .leading,
            text: Text(torrent.tags.isEmpty ? "—" : torrent.tags.joined(separator: ", ")),
            isSelected: model.selectedIDs.contains(torrent.id)
        )
    }
    .width(min: 66, ideal: 100)
    .customizationID("tags")
    .defaultVisibility(.hidden)
}

@MainActor private func ratioColumn(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn(
        "Ratio",
        sortUsing: KeyPathComparator(\TorrentSummary.ratio)
    ) { torrent in
        TorrentCellView(
            alignment: .trailing,
            text: Text(String(format: "%.2f", torrent.ratio)),
            isSelected: model.selectedIDs.contains(torrent.id)
        )
    }
    .width(min: 48, ideal: 70)
    .customizationID("ratio")
    .defaultVisibility(.hidden)
}

@MainActor private func addedColumn(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn(
        "Added",
        sortUsing: KeyPathComparator(\TorrentSummary.addedOn)
    ) { torrent in
        TorrentCellView(
            alignment: .trailing,
            text: Text(addedDisplay(torrent)),
            tint: .secondary,
            isSelected: model.selectedIDs.contains(torrent.id)
        )
    }
    .width(min: 73, ideal: 110)
    .customizationID("addedOn")
    .defaultVisibility(.hidden)
}

@MainActor private func addedDisplay(_ torrent: TorrentSummary) -> String {
    guard torrent.addedOn > 0 else { return "—" }
    return Date(timeIntervalSince1970: torrent.addedOn).formatted(
        date: .abbreviated, time: .omitted
    )
}

@MainActor private func seedsColumn(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn(
        "Seeds",
        sortUsing: KeyPathComparator(\TorrentSummary.seeds)
    ) { torrent in
        TorrentCellView(
            alignment: .trailing,
            text: Text("\(torrent.seeds)"),
            tint: torrent.seeds > 0 ? DesignSystem.Palette.seeding : .secondary,
            isSelected: model.selectedIDs.contains(torrent.id)
        )
    }
    .width(min: 48, ideal: 60)
    .customizationID("seeds")
    .defaultVisibility(.hidden)
}

@MainActor private func peersColumn(_ model: ListViewModel)
    -> some TableColumnContent<TorrentSummary, KeyPathComparator<TorrentSummary>> {
    TableColumn(
        "Peers",
        sortUsing: KeyPathComparator(\TorrentSummary.peers)
    ) { torrent in
        TorrentCellView(
            alignment: .trailing,
            text: Text("\(torrent.peers)"),
            isSelected: model.selectedIDs.contains(torrent.id)
        )
    }
    .width(min: 48, ideal: 60)
    .customizationID("peers")
    .defaultVisibility(.hidden)
}

/// Boost section of the torrent row context menu. Shows eligibility
/// (qB-reported HTTP web seeds) and hands off to the Connection Booster.
private struct TorrentBoostMenu: View {
    let model: ListViewModel
    let torrent: TorrentSummary

    private var eligibility: BoostEligibility? {
        DownloadCenter.shared.eligibility(for: torrent.id)
    }

    private var menuLabel: String {
        eligibility?.boostable == true ? "Boost Download" : "Boost from Mirror…"
    }

    var body: some View {
        Button {
            model.requestBoost(for: torrent)
        } label: {
            Label(menuLabel, systemImage: "bolt.horizontal")
        }
        .disabled(
            !model.isConnected
                || torrent.status == .stopped || torrent.progress >= 1
        )
        Button {
            model.requestBoostMirrorPrompt(for: torrent)
        } label: {
            Label("Add Web Seed / Mirror…", systemImage: "link.badge.plus")
        }
        .disabled(
            !model.isConnected
                || torrent.status == .stopped || torrent.progress >= 1
        )

    }
}

private struct TorrentRowMenu: View {
    let model: ListViewModel
    let torrent: TorrentSummary

    let targets: [String]

    var body: some View {
        Button {
            if !model.selectedIDs.contains(torrent.id) { model.selectedIDs = [torrent.id] }
            model.openDetails()
        } label: {
            Label("Show Details", systemImage: "rectangle.bottomthird.inset.filled")
        }
        Divider()

        if targets.count == 1 {
            Button("Show Download Folder in Finder") { LibraryActions.reveal(torrent) }
            Button("Copy Download Folder Path") { LibraryActions.copy(torrent.savePath) }
            Button("Relink Existing Files…") { model.relink(torrent) }
                .disabled(torrent.status != .stopped && torrent.status != .error)
                .help("Stop the torrent before relinking")
            Divider()
        }
        Button {
            model.startTorrents(targets)
        } label: {
            Label("Resume", systemImage: "play.fill")
        }
        .disabled(actionUnavailable(torrent.status != .stopped))

        Button {
            model.forceStartTorrents(targets)
        } label: {
            Label("Force Resume", systemImage: "play.circle.fill")
        }
        .disabled(actionUnavailable(torrent.status == .seeding))

        Button {
            model.stopTorrents(targets)
        } label: {
            Label("Stop", systemImage: "pause.fill")
        }
        .disabled(actionUnavailable(torrent.status == .stopped))

        Menu("Seeding limit") {
            Button("Custom ratio or duration…") {
                let alert = NSAlert()
                alert.messageText = "Seeding limit"
                alert.informativeText = "Enter a ratio from 0.01 to 1000, or a duration from 2 to 525600 minutes."
                let field = NSTextField(frame:NSRect(x:0,y:0,width:260,height:24))
                field.stringValue = torrent.seedPolicy < -1 ? String(-torrent.seedPolicy) : String(Double(max(1,torrent.seedPolicy))/100)
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                alert.addButton(withTitle:"Set ratio")
                alert.addButton(withTitle:"Set minutes")
                alert.addButton(withTitle:"Cancel")
                let choice = alert.runModal()
                guard choice != .alertThirdButtonReturn else { return }
                if let value = Double(field.stringValue), value.isFinite {
                    if choice == .alertFirstButtonReturn && (0.01...1000).contains(value) {
                        EmbeddedEngine.shared.customSeedPolicy(Int((value * 100).rounded()),ids:targets)
                        return
                    }
                    if choice == .alertSecondButtonReturn && (2...525600).contains(value) && value.rounded() == value {
                        EmbeddedEngine.shared.customSeedPolicy(-Int(value),ids:targets)
                        return
                    }
                }
                NSSound.beep()
            }
            ForEach(SeedPolicy.allCases, id: \.rawValue) { policy in
                Button {
                    EmbeddedEngine.shared.setSeedPolicy(policy, ids: targets)
                } label: {
                    if targets.count == 1 && torrent.seedPolicy == policy.rawValue {
                        Label(policy.title, systemImage: "checkmark")
                    } else { Text(policy.title) }
                }
            }
        }.disabled(!model.isConnected)

        Button {
            model.requestRemoval(targets)
        } label: {
            Label("Remove…", systemImage: "trash")
        }
        .disabled(!model.isConnected)

        if torrent.status == .error {
            Button(role: .destructive) {
                model.requestRemoval(targets, deleteFiles: true)
            } label: {
                Label("Delete Corrupted Data & Remove…", systemImage: "exclamationmark.triangle")
            }
            .disabled(!model.isConnected)
        }

        Divider()

        Menu("Files") {
            Button {
                model.recheckTorrents(targets)
            } label: {
                Label("Recheck", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(actionUnavailable(false))

            Button {
                if model.selectedIDs.contains(torrent.id) {
                    model.requestSetLocation(targets)
                } else {
                    model.requestSetLocation([torrent.id])
                }
            } label: {
                Label("Location…", systemImage: "folder")
            }
            .disabled(!model.isConnected)

            Button {
                model.requestRename(torrent.id)
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            .disabled(!model.isConnected)

            Button {
                let contentPath = (NSString(string: torrent.savePath).expandingTildeInPath as NSString)
                    .appendingPathComponent(torrent.name)
                QuickLookPreviewController.shared.preview(path: contentPath)
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
            .disabled(torrent.savePath.isEmpty)

            Button {
                let expanded = NSString(string: torrent.savePath).expandingTildeInPath
                guard FileManager.default.isReadableFile(atPath: expanded) else {
                    writeProbeLog("[ui] open destination skipped (unreadable) \(expanded)")
                    return
                }
                let root = DownloadCenter.shared.openDestinationFolder(expanded)
                if root { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded) }
            } label: {
                Label("Open Destination Folder", systemImage: "arrow.up.right.folder")
            }
            .disabled(torrent.savePath.isEmpty)
        }

        Divider()

        Menu("Speed & Boost") {
            TorrentBoostMenu(model: model, torrent: torrent)

            Button {
                model.scheduleControlsTargets = targets
                WindowOpener.openSettings?()
            } label: {
                Label("Schedule Downloads…", systemImage: "timer")
            }
            .disabled(!model.isConnected)

            Menu {
                speedLimitButton("Unlimited", bytes: 0, torrent: torrent, targets: targets)
                speedLimitButton("512 KB/s", bytes: 512 * 1024, torrent: torrent, targets: targets)
                speedLimitButton("1 MB/s", bytes: 1024 * 1024, torrent: torrent, targets: targets)
                speedLimitButton("5 MB/s", bytes: 5 * 1024 * 1024, torrent: torrent, targets: targets)
                speedLimitButton("10 MB/s", bytes: 10 * 1024 * 1024, torrent: torrent, targets: targets)
            } label: {
                Label("Download Speed Limit", systemImage: "speedometer")
            }
            .disabled(!model.isConnected)
        }

        Menu {
            Button {
                model.queueTorrents(targets, move: .top)
            } label: {
                Label("Top", systemImage: "arrow.up.to.line")
            }
            .disabled(actionUnavailable(false))
            Button {
                model.queueTorrents(targets, move: .up)
            } label: {
                Label("Up", systemImage: "arrow.up")
            }
            .disabled(actionUnavailable(false))
            Button {
                model.queueTorrents(targets, move: .down)
            } label: {
                Label("Down", systemImage: "arrow.down")
            }
            .disabled(actionUnavailable(false))
            Button {
                model.queueTorrents(targets, move: .bottom)
            } label: {
                Label("Bottom", systemImage: "arrow.down.to.line")
            }
            .disabled(actionUnavailable(false))
        } label: {
            Label("Queue", systemImage: "list.number")
        }

        Divider()

        Menu("Options") {
            RowHeightMenu()
            Toggle(isOn: Binding(
                get: { torrent.sequential },
                set: { _ in model.toggleSequentialDownload(targets) }
            )) {
                Label("Sequential Download", systemImage: "arrow.down.number")
            }

            Toggle(isOn: Binding(
                get: { torrent.firstLastPiecePriority },
                set: { _ in model.toggleFirstLastPiecePriority(targets) }
            )) {
                Label("First & Last Piece Priority", systemImage: "rectangle.split.2x1")
            }

            Toggle(isOn: Binding(
                get: { torrent.superSeeding },
                set: { model.setSuperSeeding(targets, enabled: $0) }
            )) {
                Label("Super Seeding", systemImage: "arrow.up.circle")
            }

            Divider()

            Toggle(isOn: Binding(
                get: { torrent.autoManaged },
                set: { model.setTorrentAutoManagement(targets, enabled: $0) }
            )) {
                Label("Automatic Torrent Management", systemImage: "automatic")
            }
        }

        Divider()

        Menu {
            if model.categories.isEmpty {
                Text("No categories")
            }
            ForEach(model.categories) { category in
                Button {
                    model.setTorrentCategory(targets, category: category.name)
                } label: {
                    if torrent.category == category.name {
                        Label("\(category.name)", systemImage: "checkmark")
                    } else {
                        Text(category.name)
                    }
                }
            }
            Divider()
            Button(role: .destructive) {
                model.setTorrentCategory(targets, category: nil)
            } label: {
                Label("Uncategorized", systemImage: "minus.circle")
            }
            if torrent.category != nil {
                Button {
                    model.setTorrentCategory(targets, category: nil)
                } label: {
                    Label("Clear", systemImage: "xmark.circle")
                }
            }
            Divider()
            Button {
                model.createOrganizer(dialog: .createCategory)
            } label: {
                Label("New Category…", systemImage: "plus")
            }
            .disabled(!model.isConnected)
        } label: {
            Label("Category", systemImage: "folder.badge.gearshape")
        }
        .disabled(!model.isConnected)

        Menu {
            if model.tags.isEmpty {
                Text("No tags")
            }
            ForEach(model.tags, id: \.self) { tag in
                Button {
                    model.assignTag(targets, tag: tag)
                } label: {
                    if torrent.tags.contains(tag) {
                        Label("\(tag)", systemImage: "checkmark")
                    } else {
                        Text(tag)
                    }
                }
            }
            Divider()
            Button {
                model.createOrganizer(dialog: .newTag)
            } label: {
                Label("New Tag…", systemImage: "plus")
            }
            .disabled(!model.isConnected)
        } label: {
            Label("Tags", systemImage: "tag")
        }

        Divider()

        Menu("Copy") {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(torrent.name, forType: .string)
            } label: {
                Label("Name", systemImage: "doc.on.doc")
            }

            Button {
                var comps = URLComponents()
                comps.scheme = "magnet"
                var items = [
                    URLQueryItem(name: "xt", value: "urn:btih:\(torrent.id)"),
                    URLQueryItem(name: "dn", value: torrent.name),
                ]
                if let trackers = model.details(for: torrent.id)?.trackers {
                    for tracker in trackers where tracker.url.hasPrefix("http") || tracker.url.hasPrefix("udp") || tracker.url.hasPrefix("wss") {
                        items.append(URLQueryItem(name: "tr", value: tracker.url))
                    }
                }
                comps.queryItems = items
                let magnet = comps.string ?? "magnet:?xt=urn:btih:\(torrent.id)"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(magnet, forType: .string)
            } label: {
                Label("Magnet Link", systemImage: "link")
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(torrent.id, forType: .string)
            } label: {
                Label("Info Hash", systemImage: "number")
            }
        }
    }

    private func actionUnavailable(_ specialCase: Bool) -> Bool {
        specialCase || !model.isConnected
    }

    private func speedLimitButton(_ label: String, bytes: Int, torrent: TorrentSummary, targets: [String]) -> some View {
        Button {
            model.setTorrentLimits(ids: targets, downloadBytesPerSec: bytes, uploadBytesPerSec: torrent.uploadLimit)
        } label: {
            if torrent.downloadLimit == bytes {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }
}

@MainActor
private final class QuickLookPreviewController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPreviewController()
    private var previewURL: URL?

    func preview(path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        if panel.isVisible {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }
}

private struct TransferStatusLabel: View {
    let torrent: TorrentSummary
    var body: some View {
        if let rule = TorrentScheduleStore.shared.allSchedules[torrent.id], torrent.progress < 1 {
            TimelineView(.everyMinute) { tick in
                let text = rule.status(at: tick.date, paused: torrent.status == .stopped)
                Text(text ?? torrent.status.label).lineLimit(1)
                    .help([torrent.status.label, text, stallHint].compactMap { $0 }.joined(separator: " · "))
            }
        } else if let stallHint {
            Label("Stalled", systemImage: "info.circle").help(stallHint)
        } else { Text(torrent.status.label) }
    }

    private var stallHint: String? {
        guard torrent.status == .stalled else { return nil }
        return torrent.swarmExplanation(globalLimit: SpeedSettings.shared.activeLimits?.download ?? 0)
    }
}
