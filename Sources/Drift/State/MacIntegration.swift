// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import AppIntents
import UserNotifications

enum MacInput {
    static func link(_ raw: String) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 65536, !value.contains(where: \.isNewline),
              let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "magnet" {
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
                guard $0.name.lowercased() == "xt", let xt = $0.value?.lowercased() else { return false }
                return xt.range(of: "^urn:(btih:([0-9a-f]{40}|[a-z2-7]{32})|btmh:1220[0-9a-f]{64})$", options: .regularExpression) != nil
            }) == true else { return nil }
        } else {
            guard ["http","https"].contains(scheme), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { return nil }
        }
        return url
    }

    static func target(_ row: TorrentSummary) -> URL? {
        guard row.progress >= 1, row.savePath.hasPrefix("/"), !row.name.isEmpty,
              ![".", ".."].contains(row.name), !row.name.contains("/") else { return nil }
        return URL(fileURLWithPath: row.savePath).appendingPathComponent(row.name)
    }
}

@MainActor final class MacIntegration: NSObject {
    static let shared = MacIntegration()
    weak var model: ListViewModel?
    private var queue = [URL]()
    private var draining = false
    private var prompt: NSAlert?
    private var showAfterSubmit = Set<URL>()

    func presentLinkPrompt() {
        NSApp.activate(ignoringOtherApps: true)
        WindowOpener.openMain?()
        guard prompt == nil else { return }
        let alert = NSAlert()
        prompt = alert
        Task {
            defer { prompt = nil }
            await Task.yield()
            guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) ?? NSApp.mainWindow else { return }
            alert.messageText = "Download with Drift"
            alert.informativeText = "Paste a magnet link or an HTTP or HTTPS URL."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            window.makeKeyAndOrderFront(nil)
            writeProbeLog("[mac] Spotlight prompt")
            while await alert.beginSheetModal(for: window) == .alertFirstButtonReturn {
                if let link = MacInput.link(field.stringValue) {
                    enqueue([link], revealDirect: true)
                    return
                }
                alert.informativeText = "Enter one valid magnet link or HTTP or HTTPS URL."
                field.selectText(nil)
            }
        }
    }
    private var receivedFocusChange = false
    static var destination: String {
        let path = UserDefaults.standard.string(forKey: "addTorrent.destination") ?? "~/Downloads"
        return NSString(string: path).expandingTildeInPath
    }

    func install(_ model: ListViewModel) {
        self.model = model
        DriftCommand.handler = { command in try await MacIntegration.shared.perform(command) }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        DriftShortcuts.updateAppShortcutParameters()
        Task {
            guard let active = try? await DriftFocusIntent.current, let behavior = active.behavior,
                  !receivedFocusChange else { return }
            _ = try? await perform(.focus(behavior))
        }
    }

    func enqueue(_ urls: [URL], revealDirect: Bool = false) {
        for url in urls where !queue.contains(url) {
            guard queue.count < 128 else { model?.commandError = "Finish reviewing pending downloads before adding more."; break }
            if url.isFileURL ? url.pathExtension.lowercased() == "torrent" : MacInput.link(url.absoluteString) != nil {
                if revealDirect { showAfterSubmit.insert(url) }
                queue.append(url)
            } else { model?.commandError = "Choose a torrent file, magnet link or HTTP download URL." }
        }
        drain()
    }

    func drain() {
        guard !draining, let model, !model.showAddSheet, !queue.isEmpty else { return }
        draining = true
        Task {
            defer { draining = false }
            while !queue.isEmpty && !model.showAddSheet {
                let url = queue.removeFirst()
                guard let source = ContentView.handoff(for: url) else { showAfterSubmit.remove(url); continue }
                if UserDefaults.standard.bool(forKey: "mac.autoAdd") {
                    for _ in 0..<100 where !model.isConnected { try? await Task.sleep(for: .milliseconds(100)) }
                    if model.isConnected && !model.showAddSheet {
                        if await self.submit(url, source: source, model: model) {
                            if showAfterSubmit.remove(url) != nil, !url.isFileURL,
                               url.scheme?.lowercased() != "magnet", url.pathExtension.lowercased() != "torrent" {
                                WindowOpener.openDownloads?()
                            }
                            continue
                        }
                    }
                }
                if model.showAddSheet { queue.insert(url, at: 0); break }
                NSApp.activate(ignoringOtherApps: true)
                WindowOpener.openMain?()
                showAfterSubmit.remove(url)
                model.handleOSHandoff(source)
            }
        }
    }

    private func submit(_ url: URL, source: AddSource, model: ListViewModel) async -> Bool {
        let local = url.isFileURL ? await DownloadCenter.localMetadata(url) : nil
        guard !model.showAddSheet, model.isConnected, !url.isFileURL || local?.hash != nil else { return false }
        let name = local?.name ?? URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "dn" })?.value ?? url.lastPathComponent
        let paths = Set(TransferLibrary.shared.activeFolders.filter {
            $0.valid && $0.filters.routing == "On add" && !$0.destination.isEmpty &&
            $0.matches(name: name, tags: [], primary: local?.primary ?? "")
        }.map(\.destination))
        guard paths.count <= 1 else { return false }
        if paths.isEmpty && UserDefaults.standard.bool(forKey: "mac.askDestination") { return false }
        let folder = paths.first ?? Self.destination
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue,
              FileManager.default.isWritableFile(atPath: folder) else { return false }
        if !url.isFileURL && url.scheme?.lowercased() != "magnet" && url.pathExtension.lowercased() != "torrent" {
            if let file = DownloadCenter.shared.existing(url: url, folder: folder) {
                MacAlerts.post("Already in Downloads", category: "drift.duplicate", id: "direct:" + file.id)
                return true
            }
            DownloadCenter.shared.startDirectDownload(url: url, destinationFolder: folder)
        } else {
            let hash = local?.hash ?? ListViewModel.parseMagnetDuplicateInfo(url.absoluteString)?.btih
            if let hash, let row = model.torrents.first(where: { $0.id.caseInsensitiveCompare(hash) == .orderedSame }) {
                MacAlerts.post("Already in Drift", category: "drift.duplicate", id: row.id)
                return true
            }
            model.confirmAdd(source: source, options: AddOptions(savePath: folder, startAutomatically: true))
        }
        if UserDefaults.standard.object(forKey: "mac.notifyAdd") as? Bool ?? true {
            MacAlerts.post("Download submitted", category: "drift.added", id: "")
        }
        return true
    }

    @objc func download(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        writeProbeLog("[mac] download service received")
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty && files.allSatisfy({ $0.pathExtension.lowercased() == "torrent" }) { enqueue(files) }
        else if let text = board.string(forType: .URL) ?? board.string(forType: .string), let url = MacInput.link(text) { enqueue([url], revealDirect: true) }
        else { error.pointee = "Select a magnet link, a download URL, or .torrent files." }
    }

    @objc func finder(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let model, let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              files.count == 1, let url = files.first else { error.pointee = "Choose one file or folder."; return }
        NSApp.activate(ignoringOtherApps: true)
        WindowOpener.openMain?()
        switch userData {
        case "create": model.creatorInput = url; model.showTorrentCreatorSheet = true
        case "verify":
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { error.pointee = "Choose a regular file."; return }
            model.digestInput = url; model.libraryTool = .verify
        case "watch":
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { error.pointee = "Choose a folder."; return }
            let monitor = WatchedFolderMonitor.shared
            guard !monitor.rules.contains(where: { $0.folderPath == url.path }) else { error.pointee = "Already watching this folder."; return }
            let alert = NSAlert()
            alert.messageText = "Watch “\(url.lastPathComponent)”?"
            alert.informativeText = "Drift will automatically import torrents from this folder."
            alert.addButton(withTitle: "Watch Folder")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { monitor.addRule(WatchedFolderRule(folderPath: url.path)) }
        default:
            if let row = model.torrents.first(where: { row in
                guard row.savePath.hasPrefix("/"), !row.name.isEmpty, !row.name.contains("/"),
                      ![".", ".."].contains(row.name) else { return false }
                let target = URL(fileURLWithPath: row.savePath).appendingPathComponent(row.name).standardizedFileURL.path
                return url.path == target || url.path.hasPrefix(target + "/")
            }) { model.showTransfer(row.id) }
            else if DownloadCenter.shared.downloads.contains(where: { URL(fileURLWithPath: $0.destination).appendingPathComponent($0.fileName).path == url.path }) { WindowOpener.openDownloads?() }
            else { error.pointee = "No corresponding transfer in Drift." }
        }
    }
}

@MainActor enum MacAlerts {
    static func post(_ title: String, category: String, id: String, start: Date? = nil) {
        guard SpeedSettings.shared.focus != .quiet, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.categoryIdentifier = category
        content.userInfo = ["torrent": id]
        if let start { content.userInfo["start"] = start.timeIntervalSince1970 }
        if !id.isEmpty, let name = MacIntegration.shared.model?.torrents.first(where: { $0.id == id })?.name {
            content.body = name
        } else if id.hasPrefix("direct:") {
            content.body = DownloadCenter.shared.downloads.first { "direct:" + $0.id == id }?.fileName ?? ""
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: category + id, content: content, trigger: nil))
    }
}

extension MacIntegration {
    func perform(_ command: DriftCommand) async throws -> String {
        guard let model else { throw DriftIntentError("Drift isn’t ready yet.") }
        switch command {
        case .download(let raw):
            guard let url = MacInput.link(raw ?? NSPasteboard.general.string(forType: .string) ?? "") else {
                throw DriftIntentError("Provide one HTTP, HTTPS or magnet link.")
            }
            writeProbeLog(raw == nil ? "[mac] clipboard intent" : "[mac] download intent")
            enqueue([url])
            return "Sent to Drift"
        case .focus(let behavior):
            receivedFocusChange = true
            let speed = SpeedSettings.shared
            writeProbeLog("[mac] focus \(behavior?.rawValue ?? "off")")
            speed.focus = behavior
            PowerManagementManager.shared.settingsChanged()
            model.synchronizeSpeedLimits()
            return ""
        case .verify(let url, let expected):
            let hash = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard url.isFileURL, FileIntegrity.valid(hash) else { throw DriftIntentError("Choose a file and a valid SHA-256 checksum.") }
            let actual = try await Task.detached(priority: .utility) { try FileIntegrity.digest(url) }.value
            return String(actual == hash)
        default: break
        }
        for _ in 0..<100 where !model.isConnected { try await Task.sleep(for: .milliseconds(100)) }
        guard model.isConnected else { throw DriftIntentError("The download engine isn’t ready.") }
        let files = DownloadCenter.shared.downloads
        switch command {
        case .pause:
            writeProbeLog("[mac] pause intent")
            model.pauseAll()
            for file in files where [.running, .probing, .idle].contains(file.status) { file.pause() }
        case .resume:
            guard !PowerManagementManager.shared.isPowerPaused else { throw DriftIntentError("Transfers are paused by Focus or power settings.") }
            writeProbeLog("[mac] resume intent")
            model.resumeAll()
            for file in files where file.status == .paused { file.start() }
        case .limits(let down,let up):
            let speed = SpeedSettings.shared
            let valid = 0...Int(SpeedSettings.Limits.maximum / 1024)
            guard valid.contains(down), valid.contains(up), speed.loaded else { throw DriftIntentError("Check both limits and wait for Drift to load.") }
            speed.setStandard(download: Int64(down), upload: Int64(up))
            model.synchronizeSpeedLimits()
        case .create(let url):
            guard url.isFileURL else { throw DriftIntentError("Choose a local file.") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appendingPathComponent(url.lastPathComponent + ".torrent").path
            return try await model.createTorrent(CreateTorrentRequest(sourcePath: url.path, outputPath: path)).outputPath
        case .active:
            let names = model.torrents.filter { [.downloading, .stalled].contains($0.status) }.map(\.name)
                + files.filter { $0.status == .running || $0.status == .probing }.map(\.fileName)
            return names.map { $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n")
        case .progress(let name), .schedule(let name, _):
            let matches = model.torrents.filter { $0.id == name || $0.name == name }.map { ($0.id, $0.progress) }
                + files.filter { "direct:" + $0.id == name || $0.fileName == name }.map { ("direct:" + $0.id, $0.progress) }
            guard matches.count == 1, let (id, progress) = matches.first else { throw DriftIntentError("Use a unique transfer name or ID.") }
            if case .schedule(_, let date) = command {
                let calendar = Calendar.current
                guard let minute = calendar.dateInterval(of: .minute, for: date)?.start, minute > Date.now, progress < 1 else {
                    throw DriftIntentError("Choose an unfinished transfer and a future minute.")
                }
                let start = calendar.component(.hour, from: minute) * 60 + calendar.component(.minute, from: minute)
                TorrentScheduleStore.shared.setSchedule(TorrentSchedule(enabled: true, startMinutes: start, durationMinutes: 0, scheduledFrom: minute), for: id)
                model.evaluateDownloadSchedules()
            }
            return String(progress * 100)
        default: break
        }
        return ""
    }
}
