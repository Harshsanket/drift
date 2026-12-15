// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import IOKit
import IOKit.ps
import Foundation

/// Arg-gated verification hooks used by packaging/probe runs. Production
/// behaviour is unchanged: each hook runs only when its flag is passed.
@MainActor
enum VerificationHooks {
    private static var didRunShowDetails = false
    private static var didRunPeers = false
    private static var didRunFrontendLayout = false
    nonisolated static let measuresFrontendLayout = ProcessInfo.processInfo.arguments.contains("--test-frontend-layout")
    private static var paneFrame = CGRect.zero
    private static var dockFrame = CGRect.zero

    static func recordFrontendFrame(_ frame: CGRect, isDock: Bool) {
        guard measuresFrontendLayout else { return }
        if isDock {
            dockFrame = frame
        } else {
            paneFrame = frame
        }
    }

    static func runIfNeeded(model: ListViewModel, openWindow: @escaping (String) -> Void) {
        let arguments = ProcessInfo.processInfo.arguments
        closedLidDownload(model: model, arguments: arguments)
        frontendLayout(model: model)
        showDetails(model: model, arguments: arguments)
        peers(model: model, arguments: arguments)
        windows(model: model, arguments: arguments, openWindow: openWindow)
        selection(model: model, arguments: arguments)
        addAndMutations(model: model, arguments: arguments)
        details(model: model, arguments: arguments)
        runtimeHooks(model: model, arguments: arguments)
        captureWindows(model: model, arguments: arguments)
    }

    private static var didRunLidDownload = false
    static func closedLidDownload(model: ListViewModel, arguments: [String]) {
        guard !didRunLidDownload,
              let index = arguments.firstIndex(of: "--test-lid-download"),
              index + 1 < arguments.count,
              let url = URL(string: arguments[index + 1]),
              url.scheme == "http", url.host == "127.0.0.1" else { return }
        didRunLidDownload = true
        Task { @MainActor in
            AppSettings.shared.preventIdleSleep = true
            AppSettings.shared.runInBackground = true
            AppSettings.shared.showMenuBarItem = false
            BoosterSettings.shared.enabled = false
            BoosterSettings.shared.allowCellular = true
            BoosterSettings.shared.mode = .fixed
            BoosterSettings.shared.fixedStreams = 1
            let transfer = DownloadCenter.shared.startDirectDownload(url: url, destinationFolder: ProbeLog.directory.path)
            try? await Task.sleep(for: .seconds(2))
            model.setWindowVisible(false)
            for window in NSApp.windows { window.orderOut(nil) }
            for _ in 0..<180 {
                let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
                var closed = false
                if service != 0 {
                    closed = (IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
                    IOObjectRelease(service)
                }
                var battery = false
                if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                   let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
                    battery = source == kIOPSBatteryPowerValue
                }
                writeProbeLog("[lid-qa] battery=\(battery) time=\(Date.now.timeIntervalSince1970) bytes=\(transfer.writtenBytes) status=\(transfer.status.rawValue) closed=\(closed) protected=\(ClosedLidController.shared.isActive)")
                if transfer.status == .done || transfer.status == .failed {
                    writeProbeLog("[lid-qa-result] error=\(transfer.errorMessage)")
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private static var didRunCapture = false

    private static func captureWindows(model: ListViewModel, arguments: [String]) {
        guard !didRunCapture,
              let idx = arguments.firstIndex(of: "--capture-windows"),
              idx + 1 < arguments.count else { return }
        didRunCapture = true
        let outDir = URL(fileURLWithPath: arguments[idx + 1], isDirectory: true)
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            let needsSettings = arguments.contains("--show-settings")
            for _ in 0..<30 {
                let settingsReady = !needsSettings || NSApp.windows.contains { $0.title == "Settings" && $0.isVisible }
                if model.isConnected && settingsReady { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
            try? await Task.sleep(for: .seconds(1.5))
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            for (index, window) in NSApp.windows.enumerated() where window.isVisible && window.frame.width > 120 {
                guard let view = window.contentView?.superview ?? window.contentView else { continue }
                view.layoutSubtreeIfNeeded()
                let bounds = view.bounds
                guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { continue }
                view.cacheDisplay(in: bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else { continue }
                let rawTitle = window.title.isEmpty ? "sheet" : window.title
                let safeTitle = rawTitle.lowercased()
                    .replacingOccurrences(of: " ", with: "_")
                    .replacingOccurrences(of: "/", with: "_")
                let fileURL = outDir.appendingPathComponent("\(index)_\(safeTitle).png")
                try? data.write(to: fileURL)
                writeProbeLog("[capture] saved \(fileURL.path) \(Int(bounds.width))x\(Int(bounds.height))")
            }
            EmbeddedEngine.shared.terminateNow()
            exit(0)
        }
    }

    // Exercises the actual SwiftUI window even when desktop capture is unavailable.
    private static func frontendLayout(model: ListViewModel) {
        guard measuresFrontendLayout, !didRunFrontendLayout else { return }
        didRunFrontendLayout = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if let window = NSApp.windows.first(where: { $0.title == "Drift" }) {
                let centers = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                    .compactMap { window.standardWindowButton($0) }
                    .map { button in
                        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                        let parent = button.superview
                        let point = parent?.superview?.convert(center, from: nil) ?? .zero
                        return "[\(Int(center.x)), \(Int(window.frame.height - center.y)), hit=\(parent?.hitTest(point) === button)]"
                    }
                let appearance = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    ? "dark" : "light"
                writeProbeLog("[frontend] window \(Int(window.frame.width))x\(Int(window.frame.height))"
                    + " \(appearance) fullscreen=\(window.styleMask.contains(.fullScreen)) traffic=\(centers)")
            }
            let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
            for title in ["Add Torrent…", "Settings…", "Downloads…"] {
                let shortcut = items.first { $0.title == title && $0.keyEquivalentModifierMask.contains(.command) }
                writeProbeLog("[frontend] shortcut \(title) key=\(shortcut?.keyEquivalent ?? "missing")")
            }
            await exerciseDock(model, pane: "torrents")
            model.toggleSearchPane(true)
            await exerciseDock(model, pane: "search")
            model.toggleStatsPane(true)
            await exerciseDock(model, pane: "statistics")
            model.selectStatus(.all)
            writeProbeLog("[frontend] layout exercise done")
        }
    }

    private static func exerciseDock(_ model: ListViewModel, pane: String) async {
        model.openDetails()
        await sampleDockTransition(model, pane: pane, state: "expanded")
        model.collapseDetailsFromOutsideClick()
        await sampleDockTransition(model, pane: pane, state: "collapsed")
    }

    private static func sampleDockTransition(_ model: ListViewModel, pane: String, state: String) async {
        let initialPaneFrame = paneFrame
        var paneStaysFixed = true
        var heights: Set<Int> = []
        let samples = ProcessInfo.processInfo.arguments.contains("--slow-anim") ? 24 : 8
        for _ in 0..<samples {
            try? await Task.sleep(for: .milliseconds(50))
            paneStaysFixed = paneStaysFixed && paneFrame == initialPaneFrame
            if model.detailsProgress > 0 && model.detailsProgress < 1 {
                heights.insert(Int(paneFrame.height.rounded()))
            }
        }
        writeProbeLog("[frontend] \(pane) \(state) progress=\(model.detailsProgress)"
            + " dockOverPane=\(paneFrame.intersects(dockFrame))"
            + " paneStaysFixed=\(paneStaysFixed) paneHeightsWhileAnimating=\(heights.sorted())")
    }

    // MARK: - Details / peers

    private static func showDetails(model: ListViewModel, arguments: [String]) {
        // `--test-show-details` is the original probe-gated spelling; keep
        // `--show-details` for existing capture scripts.
        if (arguments.contains("--test-show-details")
            || arguments.contains("--show-details")), !didRunShowDetails {
            didRunShowDetails = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                model.toggleDetails()
            }
        }
    }

    private static func peers(model: ListViewModel, arguments: [String]) {
        guard arguments.contains("--test-peers"), !didRunPeers else { return }
        writeProbeLog("[peers] hook v3 entered")
        didRunPeers = true
        Task { @MainActor in
            writeProbeLog("[peers] hook v3 task start")
            AppKit.NSApplication.shared.activate(ignoringOtherApps: true)
            writeProbeLog("[peers] hook v3 activated")
            AppKit.NSApplication.shared.windows.first?.makeKeyAndOrderFront(nil)
            writeProbeLog("[peers] hook v3 fronted")
            model.setWindowVisible(true)
            for _ in 0..<240 {
                if model.isConnected, let first = model.torrents.first,
                   model.details(for: first.id) != nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .seconds(3))
            model.selectedIDs = [model.torrents.first?.id ?? ""]
            model.startTorrents(Array(model.selectedIDs))
            model.toggleDetails()
            model.selectedTab = .peers
            writeProbeLog(
                "[peers] hook sel=\(model.selectedIDs.joined(separator: ","))"
                    + " torrents=\(model.torrents.count) connected=\(model.isConnected)"
                    + " vis=\(model.windowVisible)"
            )
            for step in 0..<10 {
                model.setWindowVisible(true)
                try? await Task.sleep(for: .seconds(2))
                if (model.selectedIDs.first?.isEmpty ?? true),
                   let first = model.torrents.first {
                    model.selectedIDs = [first.id]
                    model.toggleDetails()
                    model.selectedTab = .peers
                }
                let peers = model.selectedDetails?.peers
                writeProbeLog(
                    "[peers] hook step=\(step) rows=\(peers?.count ?? -1)"
                        + " sel=\(model.selectedIDs.joined(separator: ","))"
                        + " torrents=\(model.torrents.count) vis=\(model.windowVisible)"
                )
                if let peers, !peers.isEmpty { break }
            }
            let probeRow = PeerRow(
                ip: "192.0.2.7", port: 6881, client: "", flags: "", connection: "",
                progress: 0, downSpeed: 0, upSpeed: 0, country: "", countryCode: "",
                downloaded: 0, uploaded: 0
            )
            model.banPeers([probeRow])
            try? await Task.sleep(for: .seconds(2))
            let bans = await model.engineBannedIPs()
            writeProbeLog("[peers] hook engineBans=\(bans.joined(separator: ","))")
            try? await Task.sleep(for: .seconds(1))
            await model.removeBannedIPs(["192.0.2.7"])
        }
    }

    // MARK: - Windows / selection

    private static func windows(
        model: ListViewModel,
        arguments: [String],
        openWindow: (String) -> Void
    ) {
        if arguments.contains("--show-settings") {
            openWindow("settings")
        }
        if arguments.contains("--show-downloads") {
            openWindow("downloads")
        }
        if arguments.contains("--test-settings") {
            openWindow("settings")
            AppSettings.shared.appearance = .dark
            AppSettings.shared.defaultSavePath = "/tmp/drift-downloads"
            Task {
                try? await Task.sleep(for: .seconds(3))
                AppSettings.shared.appearance = .system
                AppSettings.shared.defaultSavePath = "~/Downloads"
                writeProbeLog("[settings] test sequence done")
            }
        }
        if arguments.contains("--show-add-sheet") {
            model.showAddSheet = true
        }
        if arguments.contains("--show-stats") {
            model.toggleStatsPane(true)
        }
        if arguments.contains("--show-rss") {
            model.toggleRSSPane(true)
        }
        if arguments.contains("--show-search") {
            model.toggleSearchPane(true)
        }
        if arguments.contains("--show-torrent-creator") {
            model.showTorrentCreatorSheet = true
        }
    }

    private static func selection(model: ListViewModel, arguments: [String]) {
        guard arguments.contains("--test-select") else { return }
        Task { @MainActor in
            for _ in 0..<40 {
                if model.isConnected, model.torrents.count > 6 { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .seconds(4))
            writeProbeLog("[ui] test-select imminent row2")
            try? await Task.sleep(for: .seconds(1))
            model.selectedIDs = [model.torrents[2].id]
            writeProbeLog("[ui] test-select row2 done")
            try? await Task.sleep(for: .seconds(6))
            writeProbeLog("[ui] test-select imminent row5")
            try? await Task.sleep(for: .seconds(1))
            model.selectedIDs = [model.torrents[5].id]
            writeProbeLog("[ui] test-select row5 done")
        }
    }

    // MARK: - Add / mutations

    private static func addAndMutations(model: ListViewModel, arguments: [String]) {
        if arguments.contains("--test-add") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                model.confirmAdd(
                    source: .magnetOrURL("magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=Test+Added+Torrent&xl=1234567890"),
                    options: AddOptions(savePath: "~/Downloads")
                )
            }
            // The test torrent is real state now; drop it again after
            // the probe has verified the add pipeline.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                writeProbeLog("[sheet] test-add cleanup \(model.torrents.count) torrents")
                model.requestRemoval(["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"])
                model.confirmRemoval()
            }
        }

        guard arguments.contains("--test-mutations") else { return }
        Task { @MainActor in
            for _ in 0..<120 {
                if model.isConnected { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            // Let connectEngine finish assigning the engine before the first
            // mutation (isConnected flips on the same tick).
            try? await Task.sleep(for: .seconds(1))
            writeProbeLog(
                "[engine] mutations start connected=\(model.isConnected)"
                    + " count=\(model.torrents.count)"
            )
            model.confirmAdd(
                source: .magnetOrURL("magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb&dn=drift-added-test"),
                options: AddOptions(savePath: "~/Downloads")
            )
            try? await Task.sleep(for: .seconds(2))
            let added = model.torrents.first { $0.id == String(repeating: "b", count: 40) }
            writeProbeLog("[engine] mutations added=\(added != nil)")
            if let added {
                model.stopTorrents([added.id])
                try? await Task.sleep(for: .seconds(2))
                writeProbeLog("[engine] mutations stopped=\(model.torrents.first { $0.id == added.id }?.status.rawValue ?? "gone")")
                model.startTorrents([added.id])
                try? await Task.sleep(for: .seconds(2))
                writeProbeLog("[engine] mutations restarted=\(model.torrents.first { $0.id == added.id }?.status.rawValue ?? "gone")")
                model.requestRemoval([added.id])
                model.confirmRemoval()
                try? await Task.sleep(for: .seconds(1))
                writeProbeLog("[engine] mutations removed=\(model.torrents.first { $0.id == added.id } == nil)")
            }
            if FileManager.default.fileExists(atPath: "/tmp/qbt-ubuntu.torrent") {
                model.confirmAdd(
                    source: .torrentFile(URL(fileURLWithPath: "/tmp/qbt-ubuntu.torrent")),
                    options: AddOptions(savePath: "/tmp/drift-e2e")
                )
                try? await Task.sleep(for: .seconds(3))
                if let fileTorrent = model.torrents.first(where: { $0.name.contains("ubuntu") }) {
                    writeProbeLog("[engine] mutations file-add ok name=\(fileTorrent.name) size=\(fileTorrent.size)")
                    model.requestRemoval([fileTorrent.id])
                    model.confirmRemoval()
                }
            }
            writeProbeLog("[engine] mutations sequence done")
        }
    }

    // MARK: - Details

    private static func details(model: ListViewModel, arguments: [String]) {
        guard arguments.contains("--test-details") else { return }
        Task { @MainActor in
            for _ in 0..<40 {
                if model.isConnected { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            @MainActor func snapshot() {
                guard let details = model.selectedDetails else {
                    writeProbeLog("[details] snapshot none")
                    return
                }
                let prios = details.files.map(\.priority.rawValue).joined(separator: ",")
                writeProbeLog(
                    "[details] snapshot trackers=\(details.trackers.count)"
                        + " peers=\(details.peers.count)"
                        + " webSeeds=\(details.webSeeds.count)"
                        + " files=\(details.files.count)"
                        + " status=\(details.trackers.first?.status ?? "-")"
                        + " prio=[\(prios)]"
                )
            }
            guard let first = model.torrents.first(where: { $0.name.contains("ubuntu") })
                ?? model.torrents.first
            else {
                writeProbeLog("[details] skipped (no torrents)")
                return
            }
            model.selectedIDs = [first.id]
            model.toggleDetails()
            try? await Task.sleep(for: .seconds(2.5))
            snapshot()
            if let file = model.selectedDetails?.files.first {
                model.setFilePriority(file: file, priority: .ignored)
                try? await Task.sleep(for: .seconds(2.5))
                snapshot()
                if let fileNow = model.selectedDetails?.files.first {
                    model.setFilePriority(file: fileNow, priority: .normal)
                    try? await Task.sleep(for: .seconds(2))
                    snapshot()
                }
            }
            writeProbeLog("[details] sequence done")
        }
    }
}
