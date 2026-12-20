import AppKit
import Foundation
import Testing
import SwiftUI
@testable import Drift

/// Minimal in-memory engine so the model can be exercised without a network.
private final class StubEngine: TorrentEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [TorrentSummary]

    init(_ torrents: [TorrentSummary]) {
        store = torrents
    }

    func loadTorrents() -> [TorrentSummary] {
        lock.withLock { store }
    }

    func loadDetails(for id: String) -> TorrentDetails {
        let summary = lock.withLock { store.first { $0.id == id } }
            ?? TorrentSummary(
                id: id, name: id, status: .downloading, progress: 0, size: 0,
                downloadSpeed: 0, uploadSpeed: 0, eta: nil, category: nil, tags: []
            )
        return TorrentDetails(
            general: GeneralInfo(
                hash: summary.id,
                savePath: "/tmp",
                addedOn: Date(),
                completedOn: nil,
                comment: "",
                downloaded: 0,
                uploaded: 0,
                piecesTotal: 0,
                piecesHave: 0
            ),
            trackers: [],
            peers: [],
            webSeeds: [],
            files: [
                FileRow(
                    name: summary.name, size: summary.size,
                    progress: summary.progress, priority: .normal
                )
            ]
        )
    }

    func fetchDetails(for id: String) async -> TorrentDetails {
        loadDetails(for: id)
    }

    func setFilePriority(id: String, fileIndex: Int, priority: FilePriority) {}

    func addTorrent(source: AddSource, options: AddOptions) -> TorrentSummary {
        let summary = TorrentSummary(
            id: "stub-\(UUID().uuidString.prefix(8))", name: "Stub Added",
            status: .downloading, progress: 0, size: 0,
            downloadSpeed: 0, uploadSpeed: 0, eta: nil, category: options.category, tags: options.tags
        )
        lock.withLock { store.insert(summary, at: 0) }
        return summary
    }

    func start(ids: [String]) {
        lock.withLock {
            for index in store.indices
            where ids.contains(store[index].id) && store[index].status == .stopped {
                store[index].status = .downloading
                store[index].downloadSpeed = 1_000
            }
        }
    }

    func stop(ids: [String]) {
        lock.withLock {
            for index in store.indices
            where ids.contains(store[index].id) && store[index].status != .stopped {
                store[index].status = .stopped
                store[index].downloadSpeed = 0
            }
        }
    }

    func addTags(ids: [String], tags: [String]) {
        lock.withLock {
            for i in store.indices where ids.contains(store[i].id) { store[i].tags += tags }
        }
    }

    func setTorrentLimits(ids: [String], downloadBytesPerSec: Int, uploadBytesPerSec: Int) {
        lock.withLock {
            for i in store.indices where ids.contains(store[i].id) {
                store[i].downloadLimit = downloadBytesPerSec
                store[i].uploadLimit = uploadBytesPerSec
            }
        }
    }

    func setSuperSeeding(ids: [String], enabled: Bool) {
        lock.withLock {
            for i in store.indices where ids.contains(store[i].id) { store[i].superSeeding = enabled }
        }
    }

    func undoRemoval(token: String) {}
    func remove(ids: [String], deleteFiles: Bool, onUndo: @escaping @MainActor @Sendable (String) -> Void) {
        lock.withLock { store.removeAll { ids.contains($0.id) } }
        if !deleteFiles && ids.count == 1 {
            Task { @MainActor in onUndo("test-token") }
        }
    }
}

private func summary(
    _ id: String,
    _ name: String,
    _ status: TorrentStatus,
    progress: Double = 0,
    size: Int64 = 1_000,
    downloadSpeed: Int64 = 0,
    uploadSpeed: Int64 = 0
) -> TorrentSummary {
    TorrentSummary(
        id: id, name: name, status: status, progress: progress, size: size,
        downloadSpeed: downloadSpeed, uploadSpeed: uploadSpeed, eta: nil,
        category: nil, tags: []
    )
}

private let stubTorrents: [TorrentSummary] = [
    summary("a", "ubuntu-26.04-desktop-amd64.iso", .downloading, progress: 0.42, downloadSpeed: 2_100_000, uploadSpeed: 120_000),
    summary("b", "fedora-workstation.iso", .downloading, progress: 0.67),
    summary("c", "opensuse-leap.iso", .downloading, progress: 0.90),
    summary("d", "linuxmint.iso", .seeding, progress: 1, uploadSpeed: 340_000),
    summary("e", "debian-netinst.iso", .seeding, progress: 1),
    summary("f", "archlinux.iso", .completed, progress: 1),
    summary("g", "gentoo-stage3.iso", .stopped, progress: 0.15),
    summary("h", "alpine-virt.iso", .stalled, progress: 0.33),
]

@MainActor
private func connectedModel() -> ListViewModel {
    ListViewModel(
        engine: StubEngine(stubTorrents),
        connectionState: .connected(version: "test"),
        completionMonitor: nil
    )
}

@MainActor
@Suite("ListViewModel")
struct ListViewModelTests {
    @Test func conditionalRemoval330() {
        let rows = (0..<4).map { i in
            TorrentSummary(id: UUID().uuidString, name: "Archive", status: i == 2 ? .seeding : .stopped,
                progress: i == 3 ? 0.5 : 1, size: 100, downloadSpeed: 0, uploadSpeed: 0, eta: nil, tags: [],
                completedOn: Date.now.timeIntervalSince1970 - 86400 * 8)
        }
        let engine = StubEngine(rows)
        let model = ListViewModel(engine: engine, connectionState: .connected(version: "test"), completionMonitor: nil)
        model.refresh()
        model.selectedIDs = [rows[1].id]
        var rule = SmartFolder(name: "Archive", contains: "Archive")
        rule.filters.cleanupDays = 7
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = TransferLibrary(defaults: defaults)
        #expect(model.cleanupCandidates(using: [rule]).map(\.id) == [rows[0].id])
        library.foldersEnabled = false
        model.cleanStoppedDownloads(using: [rule], library: library)
        #expect(engine.loadTorrents() == rows)
        #expect(library.events.isEmpty)
        model.activeFolder = rule.id
        model.libraryTool = .folders
        model.disableFolderActions()
        #expect(model.activeFolder == nil)
        #expect(model.libraryTool == nil)
        library.foldersEnabled = true
        model.cleanStoppedDownloads(using: [rule], library: library)
        #expect(library.events.map(\.name) == ["Requested cleanup · 1 transfer"])
        #expect(engine.loadTorrents() == Array(rows.dropFirst()))
    }

    @Test func recoveryRuleOnlyChangesMatchesAndKeepsUploadCaps() {
        var rows = stubTorrents
        rows[0].uploadLimit = 999
        rows[1].uploadLimit = 123
        rows[1].tags = ["images"]
        let engine = StubEngine(rows)
        let model = ListViewModel(engine: engine, connectionState: .connected(version: "test"), completionMonitor: nil)
        let rule = SmartFolder(name: "Images", contains: "desktop", addTag: "images", limit: 42, superSeed: true)
        model.applyFolder(rule, to: rows)
        let result = engine.loadTorrents()
        #expect(result[0].tags == ["images"])
        #expect(result[0].downloadLimit == 42 * 1024)
        #expect(result[0].uploadLimit == 999)
        #expect(result[0].superSeeding)
        #expect(result.dropFirst() == rows.dropFirst())
    }

    @Test func undoIsSingleUseAndInvalidatedByDeletion() async {
        let model = connectedModel()
        model.pendingRemoval = ["a"]
        model.confirmRemoval()
        for _ in 0..<100 where model.removalToken == nil { await Task.yield() }
        #expect(model.removalToken == "test-token")
        model.undoRemoval()
        #expect(model.removalToken == nil)
        model.pendingRemoval = ["b"]
        model.confirmRemoval()
        model.pendingRemoval = ["c"]
        model.confirmRemoval(deleteFiles: true)
        await Task.yield()
        #expect(model.removalToken == nil)
    }

    @Test func detailsRequireASelectedTorrent() {
        let model = connectedModel()
        model.openDetails()
        #expect(model.detailsCollapsed)
        model.selectedIDs = ["a"]
        model.openDetails()
        #expect(!model.detailsCollapsed)
        model.selectedIDs = []
        #expect(!model.canExpandDetails)
    }

    @Test func ratesAndETARespectTransferState() {
        var active: [String: Any] = ["downloadSpeed": 215_040, "uploadSpeed": 100, "eta": 300]
        active["status"] = "downloading"
        let downloading = EmbeddedStore.summary(id: "a", active)
        #expect(downloading.downloadSpeed == 215_040)
        #expect(downloading.eta == 300)
        active["status"] = "stopped"
        let stopped = EmbeddedStore.summary(id: "a", active)
        #expect(stopped.downloadSpeed == 0)
        #expect(stopped.uploadSpeed == 0)
        #expect(stopped.eta == nil)
        #expect(stopped.etaText == "—")
    }

    @Test func boostUsesRemainingWantedBytesAndCannotRestartAStoppedTorrent() {
        var torrent = EmbeddedStore.summary(id: "a", [
            "status": "stalled", "completedBytes": 1024, "remainingBytes": 4096
        ])
        torrent.includeBoostRate(512)
        #expect(torrent.completedBytes == 1024)
        #expect(torrent.status == .downloading)
        #expect(torrent.downloadSpeed == 512)
        #expect(torrent.eta == 8)
        var paused = EmbeddedStore.summary(id: "a", ["status": "stopped"])
        paused.includeBoostRate(512)
        #expect(paused.status == .stopped)
        #expect(paused.downloadSpeed == 0)
        #expect(paused.eta == nil)
    }

    @Test func metadataDistinguishesUnknownFromPublicAndPrivate() {
        let pending = EmbeddedStore.details([:], fallback: nil)
        #expect(pending.general.isPrivate == nil)
        for isPrivate in [true, false] {
            let general: [String: Any] = ["isPrivate": isPrivate, "pieceAvailability": [0, 1, 2]]
            let details = EmbeddedStore.details(["general": general], fallback: nil)
            #expect(details.general.isPrivate == isPrivate)
            #expect(details.general.pieceAvailability == [0, 1, 2])
        }
    }

    @Test func schedulerTargetsFilesOutsideHomeSelection() async throws {
        let model = connectedModel()
        model.selectedIDs = ["a"]
        let rows = await model.schedulerFiles(for: "b")
        let file = try #require(rows.first)
        model.setFilePriority(file: file, priority: .ignored, torrentID: "b")
        #expect(model.details(for: "b")?.files.first?.priority == .ignored)
        #expect(model.details(for: "a")?.files.first?.priority == .normal)
        #expect(model.selectedIDs == ["a"])
    }

    @Test func untilFinishedStartsPausedDownloadButLeavesSeedingAlone() throws {
        let suite = "drift.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TorrentScheduleStore(defaults: defaults)
        let midnight = Calendar.current.startOfDay(for: .now)
        let rule = TorrentSchedule(enabled: true, startMinutes: 60, durationMinutes: 0, scheduledFrom: midnight)
        for id in ["paused", "seed", "finished"] { store.setSchedule(rule, for: id) }
        let rows = [summary("paused", "partial", .stopped, progress: 0.4),
                    summary("seed", "seeding", .seeding, progress: 1),
                    summary("finished", "complete", .stopped, progress: 1)]
        var started: [String] = []
        for offset in [0.0, 3600, 3700] {
            store.evaluate(torrents: rows, at: midnight.addingTimeInterval(offset),
                           start: { started += $0 }, stop: { _ in Issue.record("Unexpected stop") })
            #expect(started == (offset == 0 ? [] : ["paused"]))
        }
    }

    @Test func settingsEditingLeavesFieldsOnOutsideClick() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextField(string: "example")
        let time = NSDatePicker()
        time.datePickerElements = .hourMinute
        window.contentView?.addSubview(field)
        window.contentView?.addSubview(time)
        for control: NSControl in [field, time] {
            control.sizeToFit()
            try #require(window.makeFirstResponder(control))
            #expect(!SettingsView.finishEditing(in: window, unlessInside: control))
            #expect(SettingsView.finishEditing(in: window, unlessInside: window.contentView))
            #expect(!SettingsView.finishEditing(in: window))
        }
        #expect(field.stringValue == "example")
    }

    @Test func scheduleStopsOnlySelectedDownloadsAtEnd() throws {
        let suite = "drift.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TorrentScheduleStore(defaults: defaults)
        store.setSchedule(TorrentSchedule(enabled: true, startMinutes: 0, durationMinutes: 1), for: "a")
        let midnight = Calendar.current.startOfDay(for: .now)
        var stopped: [String] = []
        for seconds in [0.0, 60, 61] {
            store.evaluate(torrents: stubTorrents, at: midnight.addingTimeInterval(seconds),
                           start: { _ in Issue.record("Already running") }, stop: { stopped += $0 })
            #expect(stopped == (seconds == 0 ? [] : ["a"]))
        }
    }

    @Test func scheduleHonorsManualStopUntilNextWindow() throws {
        let suite = "drift.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var store = TorrentScheduleStore(defaults: defaults)
        store.setSchedule(TorrentSchedule(enabled: true, startMinutes: 0, durationMinutes: 60), for: "a")
        let midnight = Calendar.current.startOfDay(for: Date())
        let stopped = summary("a", "example", .stopped)
        var starts = 0
        func evaluate(_ date: Date) {
            store.evaluate(torrents: [stopped], at: date, start: { starts += $0.count }, stop: { _ in })
        }
        evaluate(midnight)
        evaluate(midnight.addingTimeInterval(30))
        #expect(starts == 1)
        store = TorrentScheduleStore(defaults: defaults)
        evaluate(midnight.addingTimeInterval(60))
        #expect(starts == 1)
        evaluate(try #require(Calendar.current.date(byAdding: .day, value: 1, to: midnight)))
        #expect(starts == 2)
    }

    @Test func homeAndContentTablesResizeIndependentlyOfDockClearance() throws {
        _ = NSApplication.shared
        let model = connectedModel()
        let files = try #require(model.details(for: "a")).files
        let fixture = ZStack(alignment: .bottom) {
            TorrentListView(model: model, dockClearance: 150)
            FilesTabView(rows: files).frame(width: 760, height: 130)
        }
        .frame(width: 890, height: 600)
        let host = NSHostingView(rootView: fixture)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 890, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        func probes(in view: NSView) -> [TorrentTableProbe] {
            if let probe = view as? TorrentTableProbe { return [probe] }
            return view.subviews.flatMap { probes(in: $0) }
        }
        let tables = probes(in: host)
        try #require(tables.count == 2)
        for probe in tables {
            let scroll = try #require(probe.tableScrollView())
            let table = try #require(scroll.documentView as? NSTableView)
            probe.targetRowHeight = 42
            probe.configureTable()
            #expect(table.rowHeight == 42)
            #expect(scroll.contentView.contentInsets.top > 0)
            #expect(scroll.contentView.contentInsets.bottom == (probe.model == nil ? 0 : 150))
            #expect(table.tableColumns.allSatisfy {
                $0.minWidth < $0.maxWidth && $0.resizingMask.contains(.userResizingMask)
            })
            if probe.model != nil {
                let download = try #require(table.tableColumns.first { $0.title == "DL" })
                #expect(!download.isHidden)
                #expect(download.width >= 62 && download.width < 96)
            }
        }
    }

    @Test(arguments: [nil, false, true] as [Bool?])
    func tableExpandsBackWhenBottomDockCloses(legacy: Bool?) throws {
        _ = NSApplication.shared
        let oneTorrent = [summary("a", "ubuntu-26.04.1-desktop-arm64.iso", .downloading, progress: 0.34, size: 3_870_000_000, downloadSpeed: 10_400_000)]
        let model = ListViewModel(engine: StubEngine(oneTorrent), connectionState: .connected(version: "test"), completionMonitor: nil)
        model.reduceDetailsMotion = true
        model.selectedIDs = ["a"]
        let host = NSHostingView(rootView: ContentView(model: model).frame(width: 1100, height: 700))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        window.contentView = host

        func probes(in view: NSView) -> [TorrentTableProbe] {
            if let probe = view as? TorrentTableProbe { return [probe] }
            return view.subviews.flatMap { probes(in: $0) }
        }
        func settledTableAndProbe() throws -> (TorrentTableProbe, NSScrollView, NSTableView) {
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            let probe = try #require(probes(in: host).first(where: { $0.model != nil }))
            let sv = try #require(probe.tableScrollView())
            let table = try #require(sv.documentView as? NSTableView)
            if let legacy {
                sv.scrollerStyle = legacy ? .legacy : .overlay
                sv.hasHorizontalScroller = true
                sv.autohidesScrollers = false
                sv.tile()
                table.tile()
            }
            probe.configureTable()
            return (probe, sv, table)
        }

        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let (_, _, initialTable) = try settledTableAndProbe()
        let initialHeight = initialTable.frame.height
        #expect(initialHeight > 500)

        model.openDetails()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let (openProbe, sv, openTable) = try settledTableAndProbe()
        let back = try #require(openProbe.viewportBackdrop)
        let document = back.convert(openTable.bounds, from: openTable)
        #expect(!back.exposedArea.intersects(document))
        #expect(back.exposedArea.height > 300)
        // Legacy scrollbars reserve space outside the clip view. The backdrop must
        // reach the viewport edge without painting over the scrollbars.
        let viewport = back.convert(sv.contentView.bounds, from: sv.contentView)
        #expect(back.exposedArea.maxY == viewport.maxY)
        #expect(back.exposedArea.minX == viewport.minX)
        #expect(back.exposedArea.maxX == viewport.maxX)
        #expect(back.exposedArea.minY == document.maxY)
        if legacy == true { #expect(viewport.maxY < sv.bounds.maxY) }
        #expect(back.hitTest(NSPoint(x: 10, y: 10)) == nil)
        openTable.tile()
        let openHeight = openTable.frame.height
        #expect(openHeight < initialHeight - 200)

        model.collapseDetailsFromOutsideClick()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let (closedProbe, closedScroll, closedTable) = try settledTableAndProbe()
        #expect(abs(closedTable.frame.height - initialHeight) < 2)
        #expect(abs((closedProbe.zebraView?.frame.height ?? 0) - closedTable.bounds.height) < 1)
        let backdrop = try #require(closedProbe.viewportBackdrop)
        #expect(backdrop.exposedArea.height == closedScroll.contentView.contentInsets.bottom)
        #expect(!backdrop.exposedArea.intersects(backdrop.convert(closedTable.bounds, from: closedTable)))
    }

    @Test func selectedRowStyleUsesPrimaryAndRestoresTintWhenUnselected() throws {
        _ = NSApplication.shared
        func renderedAlpha(style: AnyShapeStyle) throws -> Int {
            let host = NSHostingView(
                rootView: Rectangle().fill(style).frame(width: 20, height: 20)
            )
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let color = try #require(rep.colorAt(x: 10, y: 10))
            return Int(round(color.alphaComponent * 255))
        }

        let primaryAlpha = try renderedAlpha(style: AnyShapeStyle(.primary))
        let secondaryAlpha = try renderedAlpha(style: AnyShapeStyle(.secondary))
        #expect(primaryAlpha > secondaryAlpha)

        let selectedMutedAlpha = try renderedAlpha(style: rowForegroundStyle(.secondary, selected: true))
        let unselectedMutedAlpha = try renderedAlpha(style: rowForegroundStyle(.secondary, selected: false))
        #expect(selectedMutedAlpha == primaryAlpha)
        #expect(unselectedMutedAlpha == secondaryAlpha)
    }

    @Test func completionTransitionTriggersOnlyOnIncompleteToDone() {
        let finishedSeeding = summary("a", "ubuntu.iso", .seeding, progress: 1.0)
        let finishedCompleted = summary("a", "ubuntu.iso", .completed, progress: 1.0)
        let pausedIncomplete = summary("a", "ubuntu.iso", .stopped, progress: 0.4)

        #expect(CompletionMonitor.isTransitionToComplete(previous: .downloading, current: finishedSeeding))
        #expect(CompletionMonitor.isTransitionToComplete(previous: .stalled, current: finishedCompleted))
        #expect(!CompletionMonitor.isTransitionToComplete(previous: nil, current: finishedSeeding))
        #expect(!CompletionMonitor.isTransitionToComplete(previous: .seeding, current: finishedSeeding))
        #expect(!CompletionMonitor.isTransitionToComplete(previous: .downloading, current: pausedIncomplete))
    }

    @Test func menuBarOpenMenuUpdatesInPlaceWithoutDestroyingItems() async throws {
        _ = NSApplication.shared
        let torrent = summary("a", "ubuntu.iso", .downloading, progress: 0.25, downloadSpeed: 1_000_000)
        let engine = StubEngine([torrent])
        let model = ListViewModel(engine: engine, connectionState: .connected(version: "test"), completionMonitor: nil)
        let controller = StatusItemController()
        controller.bindModel(model)

        controller.menuNeedsUpdate(controller.menu)
        controller.menuWillOpen(controller.menu)

        let itemBefore = try #require(controller.menu.items.first { $0.title.contains("ubuntu.iso") })
        let submenuBefore = try #require(itemBefore.submenu)
        #expect(itemBefore.title.contains("25%"))

        model.torrents[0].progress = 0.60
        model.torrents[0].downloadSpeed = 5_000_000
        NotificationCenter.default.post(name: .driftRefreshed, object: model)
        try await Task.sleep(for: .milliseconds(50))

        let itemDuring = try #require(controller.menu.items.first { $0.title.contains("ubuntu.iso") })
        #expect(itemDuring === itemBefore)
        #expect(itemDuring.submenu === submenuBefore)
        #expect(itemDuring.title.contains("60%"))

        model.torrents[0].progress = 1.0
        model.torrents[0].status = .seeding
        NotificationCenter.default.post(name: .driftRefreshed, object: model)
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.menu.items.contains { $0 === itemBefore })

        controller.menuDidClose(controller.menu)
        #expect(!controller.menu.items.contains { $0 === itemBefore })
        #expect(controller.menu.items.contains { $0.title == "No downloading files" })
    }

    @Test func menuBarTunnelMenuPresentationAndMissingSetup() async {
        let setupRequired = StatusItemController.tunnelMenuPresentation(isConfigured: false, phase: .disabled, isStarting: false)
        #expect(setupRequired.title == "Tunnel: Setup Required")
        #expect(setupRequired.state == .off)

        let configuredOff = StatusItemController.tunnelMenuPresentation(isConfigured: true, phase: .disabled, isStarting: false)
        #expect(configuredOff.title == "Tunnel: Off")
        #expect(configuredOff.state == .off)

        let starting = StatusItemController.tunnelMenuPresentation(isConfigured: true, phase: .starting, isStarting: true)
        #expect(starting.title == "Tunnel: Starting…")
        #expect(starting.state == .mixed)

        let connected = StatusItemController.tunnelMenuPresentation(isConfigured: true, phase: .up, isStarting: false)
        #expect(connected.title == "Tunnel: On")
        #expect(connected.state == .on)

        if !TunnelService.shared.isConfigured {
            var openedSetup = false
            await TunnelService.shared.toggleFromUserAction {
                openedSetup = true
            }
            #expect(openedSetup)
        }
    }

    @Test func torrentShortcutsRequireTableFocus() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        let model = connectedModel()
        let probe = TorrentTableProbe()
        let table = NSTableView(frame: CGRect(x: 0, y: 30, width: 300, height: 170))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 150, height: 25))
        content.addSubview(probe)
        content.addSubview(table)
        content.addSubview(field)
        probe.model = model
        probe.observedTable = table
        model.selectedIDs = ["a"]

        func key(_ text: String, code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
            ))
        }

        let space = try key(" ", code: 49)
        let delete = try key("\u{7F}", code: 51)
        try #require(space.window === window)
        try #require(window.makeFirstResponder(field))
        #expect(!probe.handleTableShortcut(space))
        #expect(!probe.handleTableShortcut(delete))
        #expect(model.pendingRemoval == nil)

        try #require(window.makeFirstResponder(table))
        try #require(window.firstResponder === table)
        #expect(probe.handleTableShortcut(space))
        #expect(model.torrents.first(where: { $0.id == "a" })?.status == .stopped)
        #expect(probe.handleTableShortcut(delete))
        #expect(model.pendingRemoval == ["a"])
    }

    @Test func disconnectedModelHasNoTorrentsAndNoActions() {
        let model = ListViewModel(completionMonitor: nil)
        #expect(model.torrents.isEmpty)
        #expect(!model.isConnected)
        #expect(!model.canPauseAll)
        #expect(!model.canResumeAll)
        model.pauseAll()
        #expect(model.torrents.isEmpty)
    }

    @Test func countsAndStatusFilters() {
        let model = connectedModel()
        let torrents = model.torrents
        #expect(torrents.count == stubTorrents.count)
        #expect(model.count(for: .all) == torrents.count)
        #expect(model.count(for: .downloading) == 3)
        #expect(model.count(for: .seeding) == 2)
        #expect(model.count(for: .stopped) == 1)
        #expect(model.count(for: .stalled) == 1)
        #expect(model.count(for: .completed) == 1)

        model.statusFilter = .downloading
        #expect(model.filtered.allSatisfy { $0.status == .downloading })
        #expect(model.filtered.count == 3)
        model.statusFilter = .all
        #expect(model.filtered.count == torrents.count)
    }

    @Test func selectingTheCurrentStatusDismissesSearchAndKeepsTheDraft() {
        let model = connectedModel()
        model.searchDraft = "unfinished query"
        model.toggleSearchPane(true)

        model.selectStatus(.all)

        #expect(model.statusFilter == .all)
        #expect(!model.showSearchPane)
        #expect(model.searchDraft == "unfinished query")
    }

    @Test func pauseResumeEligibility() {
        let model = connectedModel()
        #expect(model.canPauseAll)
        #expect(model.canResumeAll)
    }

    @Test func transferStatsMatch() {
        let model = connectedModel()
        let stats = model.transferStats()
        let expectedDownloading = model.torrents.filter { $0.status == .downloading }.count
        let expectedSeeding = model.torrents.filter { $0.status == .seeding }.count
        let expectedProgress =
            model.torrents.reduce(0.0) { $0 + $1.progress } / Double(model.torrents.count)
        #expect(stats.downloading == expectedDownloading)
        #expect(stats.seeding == expectedSeeding)
        #expect(abs(stats.progress - expectedProgress) < 1e-9)
        #expect(model.globalDownloadSpeed == model.torrents.reduce(0) { $0 + $1.downloadSpeed })
        #expect(model.globalUploadSpeed == model.torrents.reduce(0) { $0 + $1.uploadSpeed })
    }

    @Test func searchNarrowsResults() {
        let model = connectedModel()
        model.searchText = "ubuntu-26.04"
        #expect(model.filtered.count == 1)
        model.searchText = "zzz-not-present-zzz"
        #expect(model.filtered.isEmpty)
        model.searchText = ""
        #expect(model.filtered.count == model.torrents.count)
    }

    @Test func pauseAllAndResumeAllRoundTrip() {
        let model = connectedModel()
        model.pauseAll()
        #expect(model.torrents.allSatisfy { $0.status == .stopped })
        #expect(!model.canPauseAll)
        model.resumeAll()
        #expect(model.canPauseAll)
        #expect(!model.canResumeAll)
    }

    @Test func categoryFilterToggleAndApply() {
        let model = connectedModel()
        model.toggleCategoryFilter(.named("linux"))
        #expect(model.filtered.isEmpty) // stub torrents are uncategorized
        model.toggleCategoryFilter(.named("linux"))
        #expect(model.filtered.count == model.torrents.count)
        model.toggleCategoryFilter(.uncategorized)
        #expect(model.filtered.count == model.torrents.count)
        secondToggleOnlyClears(model)
        #expect(model.filtered.count == model.torrents.count)
    }

    private func secondToggleOnlyClears(_ model: ListViewModel) {
        model.toggleCategoryFilter(.uncategorized)
    }

    @Test func tagFilterToggleAndApply() {
        let model = connectedModel()
        model.toggleTagFilter("iso")
        #expect(model.filtered.isEmpty)
        model.toggleTagFilter("iso")
        #expect(model.activeTags.isEmpty)
        #expect(model.filtered.count == model.torrents.count)
        model.toggleTagFilter("iso")
        model.toggleTagFilter("cloud")
        #expect(model.activeTags == ["iso", "cloud"])
    }
    @Test func boostWithoutWebSeedsAsksForMirror() {
        let settings = BoosterSettings.shared
        let previous = settings.enabled
        settings.enabled = true
        defer { settings.enabled = previous }
        let model = connectedModel()
        let torrent = model.torrents[0]
        model.requestBoost(for: torrent)
        #expect(model.showBoostSheet)
        #expect(model.boostTarget?.id == torrent.id)
        model.boostMirrorText = "not a url"
        model.confirmBoostMirror()
        #expect(model.showBoostSheet, "invalid mirror must not start a boost")
        model.cancelBoostMirror()
        #expect(!model.showBoostSheet)
    }

    @Test func telemetryConfigAndPackagingPreserveSharingEndpoints() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DriftTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let plistURL = root.appendingPathComponent("Support/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        let telemetryString = plist?["DriftTelemetryURL"] as? String
        let url = telemetryString.flatMap(URL.init(string:))
        #expect(url?.scheme == "https")
        #expect(url?.host != nil)
        #expect(url?.path == "/telemetry")
        #expect(url?.query == nil && url?.fragment == nil)

        let releaseScript = try String(
            contentsOf: root.appendingPathComponent("Scripts/package-release-app.sh"),
            encoding: .utf8
        )
        #expect(releaseScript.contains("cp Support/Info.plist"))
        #expect(releaseScript.contains("DriftTelemetryURL"))
    }

}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"] != nil))
func dashboardRendering331() throws {
    _ = NSApplication.shared
    let dir = try #require(ProcessInfo.processInfo.environment["DRIFT_UI_OUTPUT"])
    let model = connectedModel()
    model.refresh()
    let screens: [(String, AnyView, CGFloat, CGFloat)] = [
        ("mac-settings", AnyView(DownloadsSettingsTab(model: model)), 600, 820),
        ("scheduler", AnyView(Form { DownloadSchedulerSection(model: model) }.formStyle(.grouped)), 600, 780),
        ("speed", AnyView(SpeedSettingsTab(model: model, showConnectionTab: {})), 650, 900),
        ("statistics", AnyView(StatisticsPaneView(model: model, dockClearance: 0)), 900, 890)
    ]
    for (name, view, width, height) in screens {
        let host = NSHostingView(rootView: view.frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: 200))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            host.layoutSubtreeIfNeeded()
            #expect(host.bounds.width == width)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            #expect(data.count > 5000)
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(appearance.rawValue).png"))
        }
    }
}

@MainActor @Test func transferCommands332() async throws {
    let model = connectedModel()
    model.refresh()
    let service = MacIntegration()
    service.model = model
    let names = try await service.perform(.active)
    #expect(names.contains("ubuntu-26.04-desktop-amd64.iso"))
    #expect(!names.contains("archlinux.iso"))
    let progress = try await service.perform(.progress("a"))
    #expect(progress == "42.0")
    await #expect(throws: DriftIntentError.self) { try await service.perform(.progress("missing")) }
    await #expect(throws: DriftIntentError.self) { try await service.perform(.limits(-1, 0)) }
    let sample = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("Drift".utf8).write(to: sample)
    defer { try? FileManager.default.removeItem(at: sample) }
    let digest = try FileIntegrity.digest(sample)
    let good = try await service.perform(.verify(sample, digest))
    let bad = try await service.perform(.verify(sample, String(repeating: "0", count: 64)))
    #expect(good == "true")
    #expect(bad == "false")
    model.statusFilter = .stopped
    model.searchText = "unrelated"
    model.showTransfer("a")
    #expect(model.selectedIDs == ["a"])
    #expect(model.filtered.contains { $0.id == "a" })
}
