// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SwiftUI
import Observation

enum StatusFilter: String, CaseIterable, Hashable, Identifiable {
    case all
    case downloading
    case seeding
    case completed
    case stopped
    case checking
    case moving
    case queued
    case stalled
    case error

    var id: String { rawValue }

    /// Rows the sidebar renders. Checking/moving are excluded: they are
    /// in-progress states no torrent rests in, so they surface as live chips
    /// in the status bar instead of permanently reserved filter rows.
    static var sidebarCases: [StatusFilter] {
        allCases.filter { $0 != .checking && $0 != .moving }
    }

    var label: String {
        switch self {
        case .all: "All"
        case .downloading: TorrentStatus.downloading.label
        case .seeding: TorrentStatus.seeding.label
        case .completed: TorrentStatus.completed.label
        case .stopped: TorrentStatus.stopped.label
        case .checking: TorrentStatus.checking.label
        case .moving: TorrentStatus.moving.label
        case .queued: TorrentStatus.queued.label
        case .stalled: TorrentStatus.stalled.label
        case .error: TorrentStatus.error.label
        }
    }

    var systemImage: String {
        switch self {
        case .all: "tray.full"
        default: TorrentStatus(rawValue: rawValue)?.systemImage ?? "circle"
        }
    }

    var tint: Color {
        TorrentStatus(rawValue: rawValue)?.tint ?? DesignSystem.Palette.accent
    }

    func matches(_ torrent: TorrentSummary) -> Bool {
        switch self {
        case .all: true
        default: torrent.status.rawValue == rawValue
        }
    }
}

enum CategoryFilter: Hashable {
    case uncategorized
    case named(String)
}

/// The live state of the embedded engine process.
enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(version: String)
    case failed(message: String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }

    var label: String {
        switch self {
        case .disconnected, .connecting: "Starting Drift…"
        case .connected: "Ready"
        case .failed: "Torrent service unavailable"
        }
    }
}

@MainActor
@Observable
final class ListViewModel {
    @ObservationIgnored private var estimates = RollingETA()
    private var engine: (any TorrentEngine)?
    private(set) var connectionState: ConnectionState = .disconnected
    var isConnected: Bool { connectionState.isConnected }

    var recoveryReport = ""
    private var checkedStartup = false
    var libraryTool: LibraryTool?
    var activeFolder: UUID?
    private var awaitingMetadata = Set<String>()

    func disableFolderActions() {
        activeFolder = nil
        awaitingMetadata.removeAll()
        if libraryTool == .folders { libraryTool = nil }
    }

    func applyFolder(_ folder: SmartFolder, to rows: [TorrentSummary]) {
        guard TransferLibrary.shared.foldersEnabled, isConnected, let engine, folder.valid, !rows.isEmpty else { return }
        let matches = rows.filter(folder.matches)
        if !folder.addTag.isEmpty {
            let ids = matches.filter { !$0.tags.contains(folder.addTag) }.map(\.id)
            if !ids.isEmpty { engine.addTags(ids: ids, tags: [folder.addTag]) }
        }
        if folder.limit > 0 {
            for (upload, group) in Dictionary(grouping: matches, by: \.uploadLimit) {
                engine.setTorrentLimits(ids: group.map(\.id), downloadBytesPerSec: folder.limit * 1024, uploadBytesPerSec: upload)
            }
        }
        if folder.superSeed { engine.setSuperSeeding(ids: matches.map(\.id), enabled: true) }
    }

    // Process additions once. Magnets may acquire their real name later.
    private func organize(_ row: TorrentSummary) {
        let candidates = TransferLibrary.shared.activeFolders.filter { ($0.automatic || $0.filters.routing == "On finish") && $0.valid }
        if row.size == 0 && !candidates.isEmpty { awaitingMetadata.insert(row.id); return }
        let destinations = Set(candidates.filter { $0.filters.routing == "On finish" && $0.matches(row) }.map(\.destination))
        if destinations.count == 1, let destination = destinations.first, destination != row.savePath {
            TransferLibrary.shared.log("Requested move on completion")
            (engine as? EmbeddedEngine)?.moveOnFinish(id: row.id, destination: destination)
        }
        let rules = candidates.filter(\.automatic)
        let tags = Set(rules.filter { $0.matches(row) }.map(\.addTag)).subtracting(row.tags)
        if !tags.isEmpty {
            TransferLibrary.shared.log("Requested automatic tags · \(tags.count)")
            engine?.addTags(ids: [row.id], tags: tags.sorted()) }
    }

    func relink(_ torrent: TorrentSummary) {
        guard let embedded = engine as? EmbeddedEngine, isConnected else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Relink"
        panel.message = "Choose the parent folder containing the original files. Drift will check them on resume without moving them."
        if panel.runModal() == .OK, let url = panel.url {
            embedded.relink(id: torrent.id, location: url.path)
        }
    }

    var torrents: [TorrentSummary] = []
    var selectedIDs: Set<String> = []
    var statusFilter: StatusFilter = .all
    private(set) var categories: [TorrentCategory] = []
    private(set) var tags: [String] = []
    private(set) var activeCategory: CategoryFilter?
    private(set) var activeTags: Set<String> = []
    private var lastOrganizersFetch = Date.distantPast
    var searchText = ""
    var detailsCollapsed = true
    /// The reveal progress for the floating details surface, between 0 and 1.
    var detailsProgress: CGFloat = 0
    var reduceDetailsMotion = false
    @ObservationIgnored weak var dockInteractionView: NSView?
    private var detailsAnimation: Task<Void, Never>?
    var sortOrder: [KeyPathComparator<TorrentSummary>] = []
    var columnCustomization = TableColumnCustomization<TorrentSummary>()
    var selectedTab: DetailTab = .general
    var showCategories = false
    var showTags = false
    var showAddSheet = false
    var creatorInput: URL?
    var digestInput: URL?
    var showTorrentCreatorSheet = false
    var commandError: String?
    private var pendingAddSelection: String?
    private var pendingScheduleIDs: Set<String> = []

    func openSchedule(for id: String) {
        scheduleControlsTargets = [id]
        WindowOpener.openSettings?()
    }

    func existingMagnet(_ raw: String) -> TorrentSummary? {
        guard let hash = Self.parseMagnetDuplicateInfo(raw)?.btih else { return nil }
        return torrents.first { $0.id.caseInsensitiveCompare(hash) == .orderedSame }
    }
    var showBoostSheet = false
    var boostTarget: TorrentSummary?
    var boostMirrorText = ""
    private(set) var storageShortfalls: [String:Int64] = [:]
    @ObservationIgnored private var checkingCapacity = false
    @ObservationIgnored private var lastCapacityCheck = Date.distantPast
    private(set) var pathOffline = false
    @ObservationIgnored private var recoveryClock: Task<Void, Never>?
    @ObservationIgnored private var scheduleClock: Task<Void, Never>?
    var scheduleControlsTargets: [String] = []
    /// Sources handed over from the OS (magnet URLs, dropped .torrent files)
    /// that the add sheet should present pre-filled.
    var pendingAddHandoff: AddSource?
    private var removalGeneration = UUID()
    private(set) var removalToken: String?

    func undoRemoval() {
        guard let token = removalToken, let engine, isConnected else { return }
        removalToken = nil
        engine.undoRemoval(token: token)
    }

    var pendingRemoval: Set<String>?
    /// Whether the confirmation was opened from a “delete files” affordance,
    /// so the alert leads with file deletion.
    var pendingRemovalDeletesFiles = false
    private var detailsCache: [String: TorrentDetails] = [:]
    private var detailsFetching = false
    private var probedCommentHashes: Set<String> = []
    private var lastAutoCollapse = Date.distantPast
    private(set) var windowVisible = true
    private let completionMonitor: CompletionMonitor?

    init(
        engine: (any TorrentEngine)? = nil,
        connectionState: ConnectionState = .disconnected,
        completionMonitor: CompletionMonitor? = .shared
    ) {
        self.engine = engine
        self.connectionState = connectionState
        self.completionMonitor = completionMonitor
        for optionalColumn in ["seeds", "peers", "ratio", "addedOn", "category", "tags"] {
            columnCustomization[visibility: optionalColumn] = .hidden
        }
        LeechGuard.shared.performBan = { [weak self] ips in
            await self?.banIPs(ips)
        }
        LeechGuard.shared.engineBans = { [weak self] in
            await self?.engineBannedIPs() ?? []
        }
        LeechGuard.shared.performUnban = { [weak self] ips in
            await self?.removeBannedIPs(ips)
        }
        DownloadCenter.shared.torrentCount = { [weak self] in
            self?.torrents.filter { [.downloading, .queued, .stalled].contains($0.status) }.count ?? 0
        }
        PowerManagementManager.shared.directDownloads = { DownloadCenter.shared.downloads }
        PowerManagementManager.shared.activeTorrentIDs = { [weak self] in
            guard let self, self.isConnected, let engine = self.engine else { return [] }
            return engine.loadTorrents().filter {
                $0.status != .stopped && $0.status != .error && $0.status != .moving
            }.map(\.id)
        }
        PowerManagementManager.shared.pauseTorrents = { [weak self] ids in
            self?.stopTorrents(ids, powerPause: true)
        }
        PowerManagementManager.shared.resumeTorrents = { [weak self] ids in
            self?.startTorrents(ids)
        }
        PowerManagementManager.shared.setThrottle = { [weak self] throttled in
            SpeedSettings.shared.powerThrottled = throttled
            self?.synchronizeSpeedLimits()
        }
        PowerManagementManager.shared.transferActivity = { [weak self] in
            let directActive = DownloadCenter.shared.downloads.contains {
                $0.status == .probing || $0.status == .running
            }
            return directActive || (self?.engine as? EmbeddedEngine)?.transferActivity() == true
        }
        PowerManagementManager.shared.settingsChanged()
        refresh()
    }

    deinit {
        recoveryClock?.cancel()
        scheduleClock?.cancel()
    }

    /// The supervisor owns reconnects. This wires callbacks and surfaces the first failure.
    func connectEngine() async {
        // A paused engine may deliver no deltas at a scheduled boundary.
        scheduleClock?.cancel()
        scheduleClock = Task { [weak self] in
            while !Task.isCancelled {
                let delay = 60 - Date.now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self else { return }
                TransferLibrary.shared.pruneIfDue()
                self.cleanStoppedDownloads(using: TransferLibrary.shared.activeFolders)
                SpotlightLibrary.shared.pruneIfDue()
                self.evaluateDownloadSchedules()
                if SpeedSettings.shared.evaluateSchedule() {
                    TransferLibrary.shared.log("Scheduled bandwidth profile changed")
                    self.synchronizeSpeedLimits()
                }
            }
        }
        connectionState = .connecting
        let embedded = EmbeddedEngine.shared
        engine = embedded
        recoveryClock?.cancel()
        recoveryClock = Task { [weak self, weak embedded] in
            let recovery = TransferRecovery(changed: { [weak self] available in
                self?.pathOffline = !available
            }, retry: { [weak embedded] in await embedded?.networkChanged() })
            await recovery.monitor { [weak self] expensive, constrained in
                if SpeedSettings.shared.updateNetwork(expensive: expensive, constrained: constrained) {
                    self?.synchronizeSpeedLimits()
                }
            }
        }
        embedded.onUpdate = { [weak self] in self?.refresh() }
        embedded.onCommandError = { [weak self] message in
            self?.pendingAddSelection = nil
            self?.commandError = message
        }
        embedded.onTorrentAdded = { [weak self] pendingID, id in
            guard let self else { return }
            if let row = self.engine?.loadTorrents().first(where: { $0.id == id }) {
                self.organize(row)
            }
            let schedule = self.pendingScheduleIDs.remove(pendingID) != nil
            guard self.pendingAddSelection == pendingID || schedule else { return }
            self.pendingAddSelection = nil
            self.refresh()
            self.selectedIDs = [id]
            if schedule { self.openSchedule(for: id) }
        }
        embedded.onConnectionLost = { [weak self, weak embedded] message in
            guard embedded?.isConnected == false else { return }
            self?.handleConnectionLost(message)
        }
        LeechGuard.shared.startReview(using: embedded)
        let engineStartedAt = ContinuousClock.now
        DriftTelemetry.shared.diagnostic("engine_start_attempt", failure: false)
        do {
            let version = try await embedded.start()
            let duration = engineStartedAt.duration(to: .now).components
            DriftTelemetry.shared.timing("engine_ready_seconds",
                seconds: Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
            guard embedded.isConnected else { return }
            detailsCache.removeAll()
            connectionState = .connected(version: version)
            refresh()
            if !checkedStartup {
                checkedStartup = true
                let dirty = UserDefaults.standard.bool(forKey: "checkpoint.pending")
                UserDefaults.standard.set(true, forKey: "checkpoint.pending")
                let failures = try? await embedded.failedResumes()
                if dirty || failures != 0 {
                    recoveryReport = (dirty ? "Drift closed unexpectedly. " : "") +
                        (failures.map { "Resume records that failed to load: \($0)." } ?? "Couldn’t check saved transfers.")
                    libraryTool = .recovery
                }
            }
            writeProbeLog("[sync] embedded connected")
        } catch {
            if !embedded.isConnected {
                connectionState = .failed(message: error.localizedDescription)
            }
            DriftTelemetry.shared.diagnostic("engine_start_failed")
            writeProbeLog("[sync] embedded connect failed: \(error.localizedDescription)")
        }
    }

    private func handleConnectionLost(_ message: String) {
        connectionState = .failed(message: message)
        writeProbeLog("[sync] connection lost: \(message)")
    }

    var canExpandDetails: Bool {
        !showSearchPane && !showStatsPane && !showRSSPane && selectedTorrent != nil
    }

    func toggleDetails() {
        guard canExpandDetails else {
            collapseDetailsIfOpen()
            return
        }
        guard Date().timeIntervalSince(lastAutoCollapse) > 0.3 else {
            writeProbeLog("[model] toggleDetails suppressed")
            return
        }
        setDetailsExpanded(detailsCollapsed)
        writeProbeLog("[model] toggleDetails -> collapsed=\(detailsCollapsed)")
    }

    /// Menu entry: opens the details panel for the selection without
    /// toggling (ignored when already expanded).
    func openDetails() {
        guard canExpandDetails else { return }
        guard detailsCollapsed else { return }
        setDetailsExpanded(true)
        writeProbeLog("[model] openDetails from row menu")
    }

    func collapseDetailsIfOpen() {
        guard !detailsCollapsed || detailsProgress > 0 else { return }
        setDetailsExpanded(false)
    }

    func collapseDetailsFromOutsideClick() {
        guard !detailsCollapsed else { return }
        lastAutoCollapse = Date()
        setDetailsExpanded(false)
        writeProbeLog("[model] collapsed from outside click")
    }

    private func setDetailsExpanded(_ expanded: Bool) {
        detailsCollapsed = !expanded
        detailsAnimation?.cancel()
        let target: CGFloat = expanded ? 1 : 0
        let start = detailsProgress
        guard !reduceDetailsMotion, start != target else {
            detailsProgress = target
            return
        }
        let duration: TimeInterval = ProcessInfo.processInfo.arguments.contains("--slow-anim")
            ? 1.0
            : 0.22
        detailsAnimation = Task { @MainActor [weak self] in
            let begin = Date()
            while !Task.isCancelled {
                let t = min(1, Date().timeIntervalSince(begin) / duration)
                let eased = 1 - pow(1 - t, 3)
                self?.detailsProgress = start + (target - start) * CGFloat(eased)
                if t >= 1 { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            if !Task.isCancelled {
                self?.detailsProgress = target
            }
        }
    }

    var filtered: [TorrentSummary] {
        let folder = activeFolder.flatMap { id in TransferLibrary.shared.activeFolders.first { $0.id == id } }
        return torrents
            .filter { torrent in
                statusFilter.matches(torrent)
                    && (folder?.matches(torrent) ?? true)
                    && matchesCategory(torrent)
                    && matchesTags(torrent)
                    && (searchText.isEmpty
                        || torrent.name.localizedCaseInsensitiveContains(searchText))
            }
            .sorted(using: sortOrder)
    }

    private func matchesCategory(_ torrent: TorrentSummary) -> Bool {
        switch activeCategory {
        case nil: true
        case .uncategorized: torrent.category == nil
        case .named(let name): torrent.category == name
        }
    }

    private func matchesTags(_ torrent: TorrentSummary) -> Bool {
        activeTags.isEmpty || !Set(torrent.tags).isDisjoint(with: activeTags)
    }

    var selectedTorrent: TorrentSummary? {
        guard let id = selectedIDs.first else { return nil }
        return torrents.first { $0.id == id }
    }

    var selectedDetails: TorrentDetails? {
        guard let id = selectedIDs.first else { return nil }
        return details(for: id)
    }

    func details(for id: String) -> TorrentDetails? {
        guard torrents.contains(where: { $0.id == id }) else { return nil }
        if let cached = detailsCache[id] { return cached }
        guard let engine else { return nil }
        scheduleDetailsFetch(for: id)
        let details = engine.loadDetails(for: id)
        cacheDetails(details, id: id)
        return details
    }

    func schedulerFiles(for id: String) async -> [FileRow] {
        guard let engine else { return [] }
        let details = await engine.fetchDetails(for: id)
        guard !Task.isCancelled, torrents.contains(where: { $0.id == id }) else { return [] }
        cacheDetails(details, id: id)
        return details.files
    }

    private func cacheDetails(_ details: TorrentDetails, id: String) {
        if detailsCache.count >= 12, detailsCache[id] == nil,
           let victim = detailsCache.keys.first(where: { $0 != selectedIDs.first }) {
            detailsCache.removeValue(forKey: victim)
        }
        if detailsCache[id] != details { detailsCache[id] = details }
    }

    private func scheduleDetailsRefresh() {
        guard windowVisible, !detailsCollapsed, let id = selectedIDs.first else { return }
        scheduleDetailsFetch(for: id)
    }

    private func scheduleDetailsFetch(for id: String) {
        guard !detailsFetching, let engine else { return }
        detailsFetching = true
        Task {
            let fetched = await engine.fetchDetails(for: id)
            detailsFetching = false
            if selectedIDs.contains(id) || detailsCache[id] != nil {
                cacheDetails(fetched, id: id)
            }
            if let selection = selectedIDs.first, selection != id, windowVisible, !detailsCollapsed {
                scheduleDetailsFetch(for: selection)
            }
            if !probedCommentHashes.contains(id) {
                let candidates = TorrentMirrorDiscovery.candidateWebSeeds(
                    sourceURL: nil,
                    comment: fetched.general.comment
                )
                if !candidates.isEmpty {
                    probedCommentHashes.insert(id)
                    await TorrentMirrorDiscovery.probeAndAttach(hash: id, candidates: candidates, engine: engine)
                }
            }
        }
    }

    func setFilePriority(file: FileRow, priority: FilePriority, torrentID: String? = nil) {
        guard let engine,
              let id = torrentID ?? selectedIDs.first,
              let position = detailsCache[id]?.files.firstIndex(where: { $0.id == file.id }),
              file.priority != priority
        else { return }
        engine.setFilePriority(id: id, fileIndex: position, priority: priority)
        detailsCache[id]?.files[position].priority = priority
        writeProbeLog("[details] set prio file=\(file.name) -> \(priority.rawValue)")
    }

    // MARK: - Per-torrent toggles (A1/A6)

    func toggleSequentialDownload(_ ids: [String]) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.toggleSequentialDownload(ids: ids)
        refresh()
        writeProbeLog("[engine] toggleSequential ids=\(ids.count)")
    }

    func toggleFirstLastPiecePriority(_ ids: [String]) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.toggleFirstLastPiecePriority(ids: ids)
        refresh()
        writeProbeLog("[engine] toggleFirstLast ids=\(ids.count)")
    }

    func setSuperSeeding(_ ids: [String], enabled: Bool) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.setSuperSeeding(ids: ids, enabled: enabled)
        refresh()
        writeProbeLog("[engine] superSeeding \(enabled) ids=\(ids.count)")
    }

    func setTorrentAutoManagement(_ ids: [String], enabled: Bool) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.setAutoManagement(ids: ids, enabled: enabled)
        refresh()
        writeProbeLog("[engine] autoManagement \(enabled) ids=\(ids.count)")
    }

    var globalDownloadSpeed: Int64 {
        torrents.reduce(0) { $0 + $1.downloadSpeed }
    }

    var globalUploadSpeed: Int64 {
        torrents.reduce(0) { $0 + $1.uploadSpeed }
    }

    func count(for filter: StatusFilter) -> Int {
        torrents.count { filter.matches($0) }
    }

    /// Display name for a transient activity chip: the torrent currently in
    /// that state, collapsed with "+N" when several share the state at once.
    func leadingName(for status: TorrentStatus) -> String? {
        var first: String?
        var count = 0
        for row in torrents where row.status == status {
            if first == nil { first = row.name }
            count += 1
        }
        guard let first else { return nil }
        return count > 1 ? "\(first) +\(count - 1)" : first
    }

    func evaluateDownloadSchedules() {
        TorrentScheduleStore.shared.evaluate(
            torrents: isConnected ? torrents : [],
            start: { [weak self] ids in self?.startTorrents(ids) },
            stop: { [weak self] ids in self?.stopTorrents(ids) },
            downloads: DownloadCenter.shared.downloads
        )
    }

    private func checkCapacity(direct: [String:Int64]) {
        let rows = torrents.filter { ($0.status == .downloading || $0.status == .stalled) && $0.remainingBytes > 0 }
        guard !rows.isEmpty else {
            if !storageShortfalls.isEmpty { storageShortfalls = [:] }
            return
        }
        checkingCapacity = true
        let work = Task.detached(priority: .utility) { DownloadCapacity.assess(rows, direct: direct) }
        Task { [weak self] in
            let report = await work.value
            guard let self else { return }
            checkingCapacity = false
            guard isConnected else { return }
            if AppSettings.shared.completionNotifications, let id = report.shortfalls.keys.first(where: { storageShortfalls[$0] == nil }) {
                MacAlerts.post("Low disk space for download", category: "drift.space", id: id)
            }
            if storageShortfalls != report.shortfalls { storageShortfalls = report.shortfalls }
            guard !report.endangered.isEmpty else { return }
            let paths = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.savePath) })
            let unsafe = torrents.filter {
                report.endangered.contains($0.id) && $0.status == .downloading && paths[$0.id] == $0.savePath
            }.map(\.id)
            if !unsafe.isEmpty {
                stopTorrents(unsafe)
                commandError = "Paused \(unsafe.count) transfer(s) due to low disk space. Free space or move the downloads, then resume."
            }
        }
    }

    func refresh() {
        EngineHolder.shared.current = engine
        var updated = engine?.loadTorrents() ?? []
        // HTTP boost pieces are submitted locally, outside libtorrent's peer rates.
        for boost in DownloadCenter.shared.boosts where boost.status != .done && boost.status != .failed {
            guard let index = updated.firstIndex(where: { $0.id == boost.hash }),
                  updated[index].status != .stopped, updated[index].status != .queued else {
                boost.cancel()
                continue
            }
            updated[index].includeBoostRate(Int64(boost.liveSpeedBps))
        }
        if !updated.isEmpty || !torrents.isEmpty { estimates.update(&updated) }
        if updated != torrents { torrents = updated }
        if let embedded = engine as? EmbeddedEngine {
            PowerManagementManager.shared.synchronizeActivity()
            if embedded.isConnected, !connectionState.isConnected {
                connectionState = .connected(version: "embedded")
            }
            if let connection = embedded.currentConnection(), speedLimitsConnection !== connection {
                speedLimitsConnection = connection
                VPNProtection.shared.refresh()
                DownloadCenter.shared.coordinate()
                synchronizeSpeedLimits()
                Task {
                    await EngineSettingsStore.shared.synchronize(with: embedded)
                }
                // Background imports must not dismiss an open Add sheet or change selection.
                let submit: AutomaticImport = { [weak embedded] source, options, finish in
                    guard let embedded, embedded.isConnected else { finish(false); return }
                    Task {
                        do {
                            try await embedded.addConfirmed(source: source, options: options)
                            finish(true)
                        } catch {
                            writeProbeLog("[import] engine rejected automated import")
                            finish(false)
                        }
                    }
                }
                WatchedFolderMonitor.shared.start(handler: submit)
                RSSManager.shared.start(downloadHandler: submit)
                PluginsManager.shared.startUpdateChecks()
            }
        }
        if SpeedSettings.shared.evaluateSchedule() {
            synchronizeSpeedLimits()
        }
        if isConnected {
            if !checkingCapacity && Date().timeIntervalSince(lastCapacityCheck) > 5 {
                lastCapacityCheck = .now
                var direct: [String:Int64] = [:]
                for item in DownloadCenter.shared.downloads where item.status == .running {
                    let sum = direct[item.destination, default: 0].addingReportingOverflow(max(0, item.totalBytes - item.writtenBytes))
                    direct[item.destination] = sum.overflow ? .max : sum.partialValue
                }
                checkCapacity(direct: direct)
            }
            if !awaitingMetadata.isEmpty {
                awaitingMetadata.formIntersection(torrents.map(\.id))
                for row in torrents where row.size > 0 && awaitingMetadata.remove(row.id) != nil {
                    organize(row)
                }
            }
            ActivityTracker.shared.recordActivity()
            evaluateDownloadSchedules()
        }
        completionMonitor?.observe(torrents: torrents)
        reloadOrganizers()
        statistics = engine?.engineStatistics()
        if VPNProtection.shared.mode == .automatic {
            EngineSettingsStore.shared.observeVPNBinding(statistics?.vpnInterface)
        }
        if let stats = statistics {
            AppStats.shared.recordEngineTick(
                receivedSession: stats.received,
                sentSession: stats.sent,
                downloadSpeed: stats.downloadSpeed,
                uploadSpeed: stats.uploadSpeed
            )
        }
        recordBoosterStats()
        feedBoostEligibility()
        NotificationCenter.default.post(name: .driftRefreshed, object: self)
        scheduleDetailsRefresh()
    }

    /// Tells the Download Center which active torrents could be boosted,
    /// polling web seeds only for entries whose snapshot has gone stale.
    private func feedBoostEligibility() {
        let downloading = torrents.filter { $0.status == .downloading || $0.status == .stalled }
        guard !downloading.isEmpty else {
            DownloadCenter.shared.boostable = [:]
            return
        }
        let items = downloading.map { torrent in
            (hash: torrent.id, name: torrent.name, savePath: torrent.savePath)
        }
        Task { await DownloadCenter.shared.noteDownloadingTorrents(items) }
    }

    /// Web seeds are used automatically. The UI asks for an HTTP mirror when no seed is known.
    func requestBoost(for torrent: TorrentSummary) {
        guard isConnected else {
            writeProbeLog("[booster] boost ignored: not connected")
            return
        }
        guard torrent.progress < 1 else {
            writeProbeLog("[booster] boost ignored: torrent already complete")
            return
        }
        if BoosterSettings.shared.enabled,
           let info = DownloadCenter.shared.eligibility(for: torrent.id), info.boostable {
            launchBoost(torrent, mirror: nil)
        } else {
            requestBoostMirrorPrompt(for: torrent)
        }
    }

    func requestBoostMirrorPrompt(for torrent: TorrentSummary) {
        guard isConnected, torrent.progress < 1 else { return }
        boostTarget = torrent
        boostMirrorText = ""
        showBoostSheet = true
        writeProbeLog("[booster] mirror requested id=\(torrent.id.prefix(12))")
    }

    func confirmBoostMirror() {
        guard let torrent = boostTarget else { return }
        if !BoosterSettings.shared.enabled {
            BoosterSettings.shared.enabled = true
            BoosterSettings.shared.save()
        }
        let mirror = boostMirrorText.trimmingCharacters(in: .whitespacesAndNewlines)
        let alreadyBoostable = DownloadCenter.shared.eligibility(for: torrent.id)?.boostable == true
        if mirror.isEmpty, alreadyBoostable {
            showBoostSheet = false
            launchBoost(torrent, mirror: nil)
            boostTarget = nil
            boostMirrorText = ""
            return
        }
        guard let url = URL(string: mirror),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            writeProbeLog("[booster] mirror rejected: invalid URL")
            return
        }
        engine?.addWebSeeds(id: torrent.id, urls: [mirror])
        showBoostSheet = false
        launchBoost(torrent, mirror: mirror)
        boostTarget = nil
        boostMirrorText = ""
    }

    func cancelBoostMirror() {
        showBoostSheet = false
        boostTarget = nil
        boostMirrorText = ""
    }

    private func launchBoost(_ torrent: TorrentSummary, mirror: String?) {
        _ = DownloadCenter.shared.startBoost(
            id: torrent.id,
            name: torrent.name,
            extraMirror: mirror
        )
        WindowOpener.openDownloads?()
    }

    /// Credits Booster direct downloads into the app-wide stats store on
    /// each refresh tick.
    private func recordBoosterStats() {
        let total = DownloadCenter.shared.downloads.reduce(Int64(0)) { sum, download in
            sum + download.writtenBytes
        }
        guard total > 0 else { return }
        AppStats.shared.recordBoosterBytes(total: total)
    }

    // MARK: - Categories & tags (A2)

    /// Categories/tags ride outside the sync delta: the engine caches them at
    /// connect and after mutations, and the model reads the cache when it has
    /// aged past 5 seconds.
    private func reloadOrganizers(force: Bool = false) {
        guard let engine, isConnected else { return }
        guard force || Date().timeIntervalSince(lastOrganizersFetch) > 5 else { return }
        lastOrganizersFetch = Date()
        Task {
            categories = engine.categories()
            tags = engine.tags()
        }
    }

    func toggleCategoryFilter(_ filter: CategoryFilter) {
        activeCategory = (activeCategory == filter) ? nil : filter
        writeProbeLog("[model] category filter -> \(String(describing: activeCategory))")
    }

    func toggleTagFilter(_ tag: String) {
        if activeTags.contains(tag) {
            activeTags.remove(tag)
        } else {
            activeTags.insert(tag)
        }
        writeProbeLog("[model] tag filter -> \(activeTags.sorted().joined(separator: "|"))")
    }

    func createOrganizer(dialog: ListDialog) {
        pendingText = ""
        pendingText2 = ""
        activeDialog = dialog
        writeProbeLog("[engine] organizer dialog \(String(describing: dialog))")
    }

    func setTorrentCategory(_ ids: [String], category: String?) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.setCategory(ids: ids, category: category)
        refresh()
        reloadOrganizers(force: true)
        writeProbeLog("[engine] setCategory ids=\(ids.count) category=\(category ?? "none")")
    }

    func assignTag(_ ids: [String], tag: String) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        if let torrent = torrents.first(where: { $0.id == ids.first ?? "" }),
           torrent.tags.contains(tag) {
            engine.removeTags(ids: ids, tags: [tag])
            writeProbeLog("[engine] removeTag ids=\(ids.count) tag=\(tag)")
        } else {
            engine.addTags(ids: ids, tags: [tag])
            writeProbeLog("[engine] addTag ids=\(ids.count) tag=\(tag)")
        }
        refresh()
    }

    func removeOrganizers(categoriesNames: [String] = [], tagNames: [String] = []) {
        guard let engine, isConnected else { return }
        if !categoriesNames.isEmpty {
            engine.removeCategories(names: categoriesNames)
            if activeCategory == .named(categoriesNames[0]) {
                activeCategory = nil
            }
        }
        if !tagNames.isEmpty {
            engine.deleteTags(tagNames)
            activeTags.subtract(tagNames)
        }
        refresh()
        reloadOrganizers(force: true)
        writeProbeLog("[engine] removeOrganizers categories=\(categoriesNames.count) tags=\(tagNames.count)")
    }

    // MARK: - Details management (A4)

    private func detailsAction(_ label: String, run: (any TorrentEngine, String) -> Void) {
        guard let engine, isConnected, let id = selectedIDs.first else { return }
        run(engine, id)
        refresh()
        scheduleDetailsFetch(for: id)
        writeProbeLog("[details] \(label) id=\(id.prefix(12))")
    }

    func requestAddTracker() {
        pendingText = ""
        activeDialog = .addTracker
    }

    func requestEditTracker(_ url: String) {
        pendingText = url
        activeDialog = .editTracker(url: url)
    }

    func removeTrackers(_ urls: [String]) {
        detailsAction("removeTrackers") { engine, id in
            engine.removeTrackers(id: id, urls: urls)
        }
    }

    func reannounceTrackers() {
        detailsAction("reannounce") { engine, id in
            engine.reannounceTrackers(id: id)
        }
    }

    func requestAddWebSeed() {
        pendingText = ""
        activeDialog = .addWebSeed
    }

    func requestEditWebSeed(_ url: String) {
        pendingText = url
        activeDialog = .editWebSeed(url: url)
    }

    func removeWebSeeds(_ urls: [String]) {
        detailsAction("removeWebSeeds") { engine, id in
            engine.removeWebSeeds(id: id, urls: urls)
        }
    }

    // MARK: - Peer management (B1)

    func banPeers(_ rows: [PeerRow]) {
        guard !rows.isEmpty, let engine, isConnected else { return }
        let ips = rows.map(\.ip)
        ips.forEach { ip in
            writeProbeLog("[peers] ban ip=\(ip) (manual)")
        }
        Task {
            await engine.banIPs(ips)
            LeechGuard.shared.recordBans(ips, reason: "manual")
        }
    }

    func engineBannedIPs() async -> [String] {
        await engine?.bannedIPs() ?? []
    }

    private func banIPs(_ ips: [String]) async {
        await engine?.banIPs(ips)
    }

    func removeBannedIPs(_ ips: [String]) async {
        guard !ips.isEmpty, let engine else { return }
        await engine.unbanIPs(ips)
        LeechGuard.shared.recordBans(ips, reason: "unbanned")
    }

    func setWindowVisible(_ visible: Bool) {
        guard visible != windowVisible else { return }
        windowVisible = visible
        writeProbeLog("[lifecycle] window \(visible ? "visible" : "hidden")")
        NotificationCenter.default.post(name: .driftMenuBarSettingChanged, object: nil)
    }

    func transferStats() -> (downloading: Int, seeding: Int, progress: Double) {
        let active = torrents.filter { $0.status == .downloading }.count
        let seeding = torrents.filter { $0.status == .seeding }.count
        let progress = torrents.isEmpty
            ? 0
            : torrents.reduce(0) { $0 + $1.progress } / Double(torrents.count)
        return (active, seeding, progress)
    }

    func confirmAdd(source: AddSource, options: AddOptions, schedule: Bool = false) {
        guard let engine, isConnected else { return }
        if case .magnetOrURL(let rawURL) = source,
           let parsed = Self.parseMagnetDuplicateInfo(rawURL),
           let existing = torrents.first(where: { $0.id.caseInsensitiveCompare(parsed.btih) == .orderedSame }) {
            if !parsed.trackers.isEmpty {
                engine.addTrackers(id: existing.id, urls: parsed.trackers)
            }
            if !parsed.webSeeds.isEmpty {
                engine.addWebSeeds(id: existing.id, urls: parsed.webSeeds)
            }
            selectedIDs = [existing.id]
            refresh()
            showAddSheet = false
            pendingAddHandoff = nil
            writeProbeLog("[sheet] merged duplicate magnet \(existing.id)")
            return
        }
        let summary = engine.addTorrent(source: source, options: options)
        if schedule {
            if engine is EmbeddedEngine { pendingScheduleIDs.insert(summary.id) }
            else { openSchedule(for: summary.id) }
        }
        if engine is EmbeddedEngine { pendingAddSelection = summary.id }
        else { selectedIDs = [summary.id] }
        refresh()
        showAddSheet = false
        pendingAddHandoff = nil
        writeProbeLog("[sheet] submitted add \(summary.id)")

        if case .magnetOrURL(let rawURL) = source {
            let candidates = TorrentMirrorDiscovery.candidateWebSeeds(sourceURL: rawURL)
            if !candidates.isEmpty {
                let targetID = summary.id
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    await TorrentMirrorDiscovery.probeAndAttach(
                        hash: targetID,
                        candidates: candidates,
                        engine: engine
                    )
                }
            }
        }
    }

    func handleOSHandoff(_ source: AddSource) {
        pendingAddHandoff = source
        showAddSheet = true
        writeProbeLog("[sheet] os handoff pending")
    }

    func startTorrents(_ ids: [String]) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        DownloadCenter.shared.allowAutoBoostOnResume(ids)
        engine.start(ids: ids)
        refresh()
        writeProbeLog("[engine] start ids=\(ids.sorted().joined(separator: ","))")
    }

    func setTorrentLimits(ids: [String], downloadBytesPerSec: Int, uploadBytesPerSec: Int) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.setTorrentLimits(
            ids: ids,
            downloadBytesPerSec: max(0, downloadBytesPerSec),
            uploadBytesPerSec: max(0, uploadBytesPerSec)
        )
        refresh()
    }

    /// qB keyboard behavior: space on a selection pauses the active torrents,
    /// or resumes the stopped ones.
    func toggleSelectedPlayback() {
        let ids = Array(selectedIDs)
        guard !ids.isEmpty else { return }
        let selected = torrents.filter { selectedIDs.contains($0.id) }
        let anyActive = selected.contains { $0.status != .stopped && $0.status != .error }
        if anyActive {
            stopTorrents(ids)
        } else {
            startTorrents(ids)
        }
    }

    func stopTorrents(_ ids: [String], powerPause: Bool = false) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        let targets = Set(ids)
        if !powerPause { PowerManagementManager.shared.cancelAutomaticResume(for: targets) }
        for boost in DownloadCenter.shared.boosts where targets.contains(boost.hash) {
            boost.cancel()
        }
        engine.stop(ids: ids)
        refresh()
        writeProbeLog("[engine] stop ids=\(ids.sorted().joined(separator: ","))")
    }

    func cleanupCandidates(using folders: [SmartFolder]) -> [TorrentSummary] {
        let rules = folders.filter { $0.filters.cleanupDays > 0 && $0.valid }
        guard !rules.isEmpty else { return [] }
        let now = Date.now
        return torrents.filter { row in
            !selectedIDs.contains(row.id) && rules.contains { $0.cleanupEligible(row, now: now) }
                && !TorrentScheduleStore.shared.schedule(for: row.id).enabled
        }
    }

    func cleanStoppedDownloads(using folders: [SmartFolder], library: TransferLibrary = .shared) {
        guard library.foldersEnabled, isConnected, removalToken == nil, pendingRemoval == nil,
              !PowerManagementManager.shared.isPowerPaused else { return }
        let ids = cleanupCandidates(using: folders).map(\.id)
        guard !ids.isEmpty else { return }
        library.log(ids.count == 1 ? "Requested cleanup · 1 transfer" : "Requested cleanup · \(ids.count) transfers")
        pendingRemoval = Set(ids)
        confirmRemoval(deleteFiles: false)
    }

    func requestRemoval(_ ids: [String], deleteFiles: Bool = false) {
        guard !ids.isEmpty, isConnected else { return }
        if !deleteFiles, !AppSettings.shared.confirmDeleteTorrents {
            pendingRemoval = Set(ids)
            confirmRemoval(deleteFiles: false)
            return
        }
        if deleteFiles, !AppSettings.shared.confirmDeleteFiles {
            pendingRemoval = Set(ids)
            confirmRemoval(deleteFiles: true)
            return
        }
        pendingRemoval = Set(ids)
        pendingRemovalDeletesFiles = deleteFiles
        writeProbeLog("[engine] removal requested ids=\(ids.sorted().joined(separator: ","))"
            + (deleteFiles ? " (delete files)" : ""))
    }

    func cancelRemoval() {
        pendingRemoval = nil
        pendingRemovalDeletesFiles = false
        writeProbeLog("[engine] removal cancelled")
    }

    func confirmRemoval(deleteFiles: Bool = false) {
        guard let ids = pendingRemoval, !ids.isEmpty, let engine, isConnected else { return }
        let generation = UUID()
        removalGeneration = generation
        removalToken = nil
        engine.remove(ids: Array(ids), deleteFiles: deleteFiles) { [weak self] token in
            guard let self, removalGeneration == generation else { return }
            removalToken = token
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                if self?.removalToken == token { self?.removalToken = nil }
            }
        }
        selectedIDs.subtract(ids)
        for id in ids { detailsCache.removeValue(forKey: id) }
        pendingRemoval = nil
        pendingRemovalDeletesFiles = false
        refresh()
        writeProbeLog("[engine] requested removal ids=\(ids.sorted().joined(separator: ","))")
    }

    // MARK: - Global transfer controls (A6)

    private(set) var statistics: EngineStatistics?
    var showStatsPane = false
    var showRSSPane = false

    // MARK: - Search and statistics panes

    private(set) var searchResults: [SearchResult] = []
    private(set) var searchRunning = false
    private(set) var searchQuery = ""
    var searchDraft = ""
    var setupSettingsDestination: SetupDestination?
    var searchSettingsRequest = 0
    var tunnelSettingsRequest = 0
    private(set) var searchNotice: String?
    private var activeSearchID: Int64?
    private var searchPollTask: Task<Void, Never>?

    func clearTorrentFilters() {
        searchText = ""
        activeCategory = nil
        activeTags.removeAll()
        selectStatus(.all)
    }

    func selectStatus(_ filter: StatusFilter) {
        activeFolder = nil
        statusFilter = filter
        dismissSidebarPanes()
    }

    func dismissSidebarPanes() {
        showStatsPane = false
        showSearchPane = false
        showRSSPane = false
    }

    func toggleStatsPane(_ enabled: Bool) {
        showStatsPane = enabled
        selectedIDs.removeAll()
        if enabled {
            showSearchPane = false
            showRSSPane = false
            collapseDetailsIfOpen()
            refreshStatistics()
        }
        writeProbeLog("[engine] stats pane \(enabled)")
    }

    func toggleRSSPane(_ enabled: Bool) {
        showRSSPane = enabled
        selectedIDs.removeAll()
        if enabled {
            showSearchPane = false
            showStatsPane = false
            collapseDetailsIfOpen()
        }
        writeProbeLog("[rss] pane \(enabled)")
    }

    // MARK: - Search (A9)

    var showSearchPane = false

    func toggleSearchPane(_ enabled: Bool) {
        showSearchPane = enabled
        selectedIDs.removeAll()
        if enabled {
            showStatsPane = false
            showRSSPane = false
            collapseDetailsIfOpen()
        }
        writeProbeLog("[search] pane \(enabled)")
    }

    func startSearch(pattern: String) {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let engine, isConnected else { return }
        searchPollTask?.cancel()
        if let activeSearchID { engine.deleteSearch(id: activeSearchID) }
        activeSearchID = nil
        searchResults = []
        searchNotice = nil
        searchRunning = true
        searchQuery = trimmed
        searchDraft = trimmed
        searchPollTask = Task {
            guard PluginsManager.shared.hasAnySearchSource else {
                searchRunning = false
                searchNotice = "Enable Built-in Public Search, install a .py plugin, or configure Jackett/Prowlarr in Settings → Plugins."
                writeProbeLog("[search] no search sources configured")
                return
            }
            guard let id = await engine.startSearch(pattern: trimmed, category: "all") else {
                guard !Task.isCancelled else { return }
                searchRunning = false
                searchNotice = "The engine could not start the search."
                return
            }
            guard !Task.isCancelled else {
                engine.deleteSearch(id: id)
                return
            }
            activeSearchID = id
            await pollSearch(id: id, engine: engine)
        }
    }

    private func pollSearch(id: Int64, engine: any TorrentEngine) async {
        for _ in 0..<120 {
            if let response = await engine.searchResults(id: id),
               !Task.isCancelled, activeSearchID == id {
                searchResults = response.results
                if response.status != "Running" {
                    searchRunning = false
                    searchNotice = response.errorMessage
                    if searchNotice == nil, searchResults.isEmpty {
                        searchNotice = "No results for “\(searchQuery)”."
                    }
                    return
                }
            }
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
        }
        guard !Task.isCancelled, activeSearchID == id else { return }
        engine.stopSearch(id: id)
        searchRunning = false
        searchNotice = "Search timed out."
    }

    func stopSearch() {
        searchPollTask?.cancel()
        if let id = activeSearchID { engine?.stopSearch(id: id) }
        searchRunning = false
        writeProbeLog("[search] stopped")
    }

    func clearSearchResults() {
        searchDraft = ""
        searchPollTask?.cancel()
        if let id = activeSearchID { engine?.deleteSearch(id: id) }
        searchResults = []
        activeSearchID = nil
        searchRunning = false
        searchQuery = ""
        searchNotice = nil
        writeProbeLog("[search] cleared")
    }

    func downloadSearchResult(_ result: SearchResult) {
        handleOSHandoff(.magnetOrURL(result.fileURL))
        writeProbeLog("[search] download \(result.fileName)")
    }

    // MARK: - Statistics dialog (A6)

    func applyEngineSettings() async {
        await EngineSettingsStore.shared.apply(to: engine)
    }

    func setPluginEnabled(_ enabled: Bool, id: String) {
        PluginsManager.shared.setEnabled(enabled, id: id, engine: engine)
        DriftTelemetry.shared.recordPluginStatus(plugin: id, status: enabled ? "enabled" : "disabled")
    }

    func runPluginAction(id: String) async {
        let manager = PluginsManager.shared
        guard !manager.busyPluginIDs.contains(id) else { return }
        let previous = manager.plugins.first { $0.id == id }?.lastUpdated
        await manager.runAction(id: id, engine: engine)
        let current = manager.plugins.first { $0.id == id }?.lastUpdated
        if id == "trackers-sync" || id == "ip-blocklist" {
            DriftTelemetry.shared.recordPluginStatus(plugin: id, status: current != previous ? "sync_success" : "sync_failed")
        }
    }

    func syncPluginUpdates() async {
        let manager = PluginsManager.shared
        let ids = manager.pluginsWithUpdates.map(\.id)
        manager.pendingUpdatePrompt = false
        for id in ids {
            await runPluginAction(id: id)
        }
    }

    func engineVersionInfo() -> (engine: String, version: String, libtorrent: String, listenPort: Int) {
        engine?.engineVersionInfo() ?? ("drift-engine", "0.2.0", "unknown", 0)
    }

    func createTorrent(_ request: CreateTorrentRequest) async throws -> CreateTorrentResult {
        guard let engine, isConnected else {
            throw EmbeddedEngineError.notRunning
        }
        return try await engine.createTorrent(request)
    }

    func refreshStatistics() {
        statistics = engine?.engineStatistics()
        if VPNProtection.shared.mode == .automatic {
            EngineSettingsStore.shared.observeVPNBinding(statistics?.vpnInterface)
        }
        writeProbeLog("[engine] statistics refreshed")
    }

    // MARK: - Speed profiles

    private var applyingSpeedLimits = false
    private var speedLimitsPending = false
    private weak var speedLimitsConnection: EmbeddedConnection?

    func saveSpeedLimits() {
        SpeedSettings.shared.saveEdits()
        synchronizeSpeedLimits()
    }

    func toggleAlternativeSpeed() {
        SpeedSettings.shared.toggleAlternative()
        synchronizeSpeedLimits()
    }

    func synchronizeSpeedLimits() {
        guard let embedded = engine as? EmbeddedEngine, embedded.isConnected else { return }
        speedLimitsPending = true
        guard !applyingSpeedLimits else { return }
        applyingSpeedLimits = true
        Task {
            defer { applyingSpeedLimits = false }
            let speed = SpeedSettings.shared
            while speedLimitsPending, embedded.isConnected {
                speedLimitsPending = false
                do {
                    if let limits = speed.activeLimits {
                        try await embedded.setGlobalLimits(limits)
                    } else {
                        speed.migrate(standard: try await embedded.globalLimits())
                        if speed.powerThrottled || speed.networkAlternative || speed.focus != nil { speedLimitsPending = true }
                    }
                    speed.errorMessage = nil
                } catch {
                    speed.errorMessage = "Couldn’t sync transfer limits. Try again when Drift is ready."
                    writeProbeLog("[settings] speed limits sync failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Lifecycle actions (A1)

    func forceStartTorrents(_ ids: [String]) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        DownloadCenter.shared.allowAutoBoostOnResume(ids)
        engine.forceStart(ids: ids)
        refresh()
        writeProbeLog("[engine] forceStart ids=\(ids.sorted().joined(separator: ","))")
    }

    func recheckTorrents(_ ids: [String]) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.recheck(ids: ids)
        refresh()
        writeProbeLog("[engine] recheck ids=\(ids.sorted().joined(separator: ","))")
    }

    func queueTorrents(_ ids: [String], move: QueueMove) {
        guard !ids.isEmpty, let engine, isConnected else { return }
        engine.queue(ids: ids, move: move)
        refresh()
        writeProbeLog("[engine] queue \(move.rawValue) ids=\(ids.sorted().joined(separator: ","))")
    }

    enum ListDialog: Equatable {
        case rename(id: String)
        case setLocation
        case createCategory
        case editCategory(name: String)
        case newTag
        case addTracker
        case editTracker(url: String)
        case addWebSeed
        case editWebSeed(url: String)
    }

    var activeDialog: ListDialog?
    var pendingText = ""
    var pendingText2 = ""

    func requestRename(_ id: String) {
        guard let torrent = torrents.first(where: { $0.id == id }) else { return }
        pendingText = torrent.name
        activeDialog = .rename(id: id)
        writeProbeLog("[engine] rename dialog id=\(id)")
    }

    func requestSetLocation(_ ids: [String]) {
        guard let torrent = torrents.first(where: { $0.id == ids.first ?? "" }) else { return }
        pendingText = torrent.savePath.isEmpty
            ? AppSettings.shared.defaultSavePath
            : torrent.savePath
        activeDialog = .setLocation
        writeProbeLog("[engine] setLocation dialog n=\(ids.count)")
    }

    func cancelDialog() {
        activeDialog = nil
        writeProbeLog("[engine] dialog cancelled")
    }

    func confirmDialog() {
        guard let dialog = activeDialog, let engine, isConnected else {
            cancelDialog()
            return
        }
        let text = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = pendingText2.trimmingCharacters(in: .whitespacesAndNewlines)
        switch dialog {
        case .rename(let id):
            guard !text.isEmpty else { cancelDialog(); return }
            engine.rename(id: id, name: text)
            writeProbeLog("[engine] rename id=\(id) name=\(text)")
        case .setLocation:
            let ids = Array(selectedIDs)
            guard !text.isEmpty, !ids.isEmpty else { cancelDialog(); return }
            engine.setLocation(ids: ids, location: text)
            writeProbeLog("[engine] setLocation ids=\(ids.count) location=\(text)")
        case .createCategory:
            guard !text.isEmpty else { cancelDialog(); return }
            engine.createCategory(name: text, savePath: path.isEmpty ? nil : path)
            writeProbeLog("[engine] createCategory name=\(text) path=\(path)")
        case .editCategory(let name):
            engine.editCategory(name: name, savePath: path.isEmpty ? nil : path)
            writeProbeLog("[engine] editCategory name=\(name) path=\(path)")
        case .newTag:
            guard !text.isEmpty else { cancelDialog(); return }
            engine.createTags([text])
            writeProbeLog("[engine] createTag tag=\(text)")
        case .addTracker:
            let urls = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init)
            guard !urls.isEmpty else { cancelDialog(); return }
            engine.addTrackers(id: selectedIDs.first ?? "", urls: urls)
            writeProbeLog("[details] addTracker urls=\(urls.count)")
        case .editTracker(let original):
            guard !text.isEmpty, !selectedIDs.isEmpty else { cancelDialog(); return }
            engine.editTracker(id: selectedIDs.first ?? "", oldURL: original, newURL: text)
            writeProbeLog("[details] editTracker")
        case .addWebSeed:
            let urls = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init)
            guard !urls.isEmpty else { cancelDialog(); return }
            engine.addWebSeeds(id: selectedIDs.first ?? "", urls: urls)
            writeProbeLog("[details] addWebSeed urls=\(urls.count)")
        case .editWebSeed(let original):
            guard !text.isEmpty, !selectedIDs.isEmpty else { cancelDialog(); return }
            engine.editWebSeed(id: selectedIDs.first ?? "", oldURL: original, newURL: text)
            writeProbeLog("[details] editWebSeed")
        }
        activeDialog = nil
        reloadOrganizers(force: true)
        refresh()
        if selectedIDs.first != nil {
            scheduleDetailsFetch(for: selectedIDs.first!)
        }
    }

    var canPauseAll: Bool {
        isConnected && torrents.contains { $0.status != .stopped }
    }

    var canResumeAll: Bool {
        isConnected && torrents.contains { $0.status == .stopped }
    }

    func pauseAll() {
        stopTorrents(torrents.filter { $0.status != .stopped }.map(\.id))
    }

    func resumeAll() {
        startTorrents(torrents.filter { $0.status == .stopped }.map(\.id))
    }

    static func parseMagnetDuplicateInfo(_ raw: String) -> (btih: String, trackers: [String], webSeeds: [String])? {
        guard let comps = URLComponents(string: raw),
              comps.scheme?.lowercased() == "magnet",
              let items = comps.queryItems,
              let xt = items.first(where: { $0.name.lowercased() == "xt" })?.value else {
            return nil
        }
        let prefix = "urn:btih:"
        guard xt.lowercased().hasPrefix(prefix) else { return nil }
        let btih = String(xt.dropFirst(prefix.count))
        guard !btih.isEmpty else { return nil }
        let trackers = items.filter { $0.name.lowercased() == "tr" }.compactMap(\.value).filter { !$0.isEmpty }
        let webSeeds = items.filter { $0.name.lowercased() == "ws" }.compactMap(\.value).filter { !$0.isEmpty }
        return (btih, trackers, webSeeds)
    }
}
