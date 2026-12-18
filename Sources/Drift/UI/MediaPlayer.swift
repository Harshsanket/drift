// SPDX-License-Identifier: GPL-3.0-only
import AVKit
import CryptoKit
import UniformTypeIdentifiers

struct MediaRange: Sendable {
    let root, path: String
    let available: Int
    let size: Int64
    var wait = 0

    @concurrent func read(at offset: Int64, count: Int) async throws -> Data {
        guard path.first != "/", !path.split(separator: "/").contains(".."),
              !path.utf8.contains(0), root.first == "/", count > 0, count <= available,
              count <= 524288, offset >= 0, size >= count, offset <= size - Int64(count) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let dir = Darwin.open(root, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(dir) }
        let fd = openat(dir, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        var data = Data(count: count)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, offset) }
        guard n == count else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
}

@MainActor final class MediaLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    let id: String
    let index: Int
    let file: FileRow
    let token = UUID().uuidString
    let engine: EmbeddedEngine
    var closed = false
    var next = -1
    var buffering: (Bool, Int) -> Void = { _, _ in }
    private var jobs = [ObjectIdentifier: Task<Void, Never>]()
    init(id: String, index: Int, file: FileRow, engine: EmbeddedEngine = .shared) {
        self.id = id
        self.index = index
        self.file = file
        self.engine = engine
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !closed, request.request.url?.scheme == "drift-media" else { return false }
        if let info = request.contentInformationRequest {
            info.contentLength = file.size
            info.contentType = UTType(filenameExtension: MediaPlayer.ext(file.name))?.identifier
            info.isByteRangeAccessSupported = true
        }
        let key = ObjectIdentifier(request)
        jobs[key] = Task {
            defer { jobs[key] = nil }
            do {
                if let data = request.dataRequest {
                    guard data.requestedOffset >= 0, data.requestedOffset <= file.size, data.requestedLength >= 0 else {
                        throw URLError(.badServerResponse)
                    }
                    let length = min(Int64(data.requestedLength), file.size - data.requestedOffset)
                    let end = data.requestsAllDataToEndOfResource ? file.size : data.requestedOffset + length
                    var offset = max(data.currentOffset, data.requestedOffset)
                    var waits = 0
                    while offset < end {
                        try Task.checkCancellation()
                        let range = try await engine.mediaRange(id: id, index: index, token: token, offset: offset, next: next)
                        try Task.checkCancellation()
                        guard range.size == file.size, range.path == file.name || range.path + ".!drift" == file.name else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        if range.available == 0 {
                            buffering(true, range.wait)
                            waits += 1
                            guard waits < 300 else { throw URLError(.timedOut) }
                            try await Task.sleep(for: .milliseconds(400))
                            continue
                        }
                        let bytes = try await range.read(at: offset, count: min(range.available, Int(end - offset)))
                        try Task.checkCancellation()
                        buffering(false, 0)
                        waits = 0
                        data.respond(with: bytes)
                        offset += Int64(bytes.count)
                    }
                }
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
        }
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    func stop() {
        guard !closed else { return }
        closed = true
        for job in jobs.values { job.cancel() }
        Task { await engine.endPlayback(token) }
    }
}

@MainActor final class MediaPlayer: NSObject, NSWindowDelegate {
    static let shared = MediaPlayer()
    private var window: NSWindow?
    private var loader: MediaLoader?
    private var player: AVPlayer?
    private var observation: NSKeyValueObservation?
    static func ext(_ name: String) -> String {
        let base = name.hasSuffix(".!drift") ? String(name.dropLast(7)) : name
        return (base as NSString).pathExtension.lowercased()
    }
    static func supports(_ name: String) -> Bool {
        ["mp4","m4v","mov","m4a","mp3","wav","aac"].contains(ext(name))
    }

    static func asset(for name: String) -> AVURLAsset {
        let url = URL(string: "drift-media://local/play." + ext(name))!
        return AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    private var clock: Any?
    private var ended: NSObjectProtocol?
    private var positionKey = ""
    static func bookmark(_ id: String, _ index: Int) -> String {
        "media.position." + Data(SHA256.hash(data:Data("\(id):\(index)".utf8))).base64EncodedString()
    }
    static func playlist(_ rows: [FileRow]) -> [Int] {
        rows.indices.filter { rows[$0].priority != .ignored && rows[$0].size > 0 && supports(rows[$0].name) }
            .sorted { rows[$0].name.localizedStandardCompare(rows[$1].name) == .orderedAscending }
    }

    func open(id: String, index: Int, file: FileRow, rows: [FileRow] = []) {
        guard let panel = makeWindow(id: id, index: index, file: file, engine: .shared) else { return }
        let order = Self.playlist(rows)
        if let current = order.firstIndex(of:index) {
            panel.title = "\(current + 1) of \(order.count) · " + file.name
            loader?.next = order.dropFirst(current + 1).first ?? -1
        }
        if let item = player?.currentItem {
            let key = Self.bookmark(id,index)
            positionKey = key
            let saved = PlaybackPositions.shared.read(key)
            if saved.isFinite && saved > 0 {
                player?.seek(to: CMTime(seconds:saved,preferredTimescale:600))
            }
            clock = player?.addPeriodicTimeObserver(forInterval: CMTime(seconds:5,preferredTimescale:1),queue:.main) { [weak self] time in
                MainActor.assumeIsolated {
                    guard self?.positionKey == key, time.seconds.isFinite, time.seconds > 1 else { return }
                    PlaybackPositions.shared.save(key,seconds:time.seconds)
                }
            }
            ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,object:item,queue:.main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.positionKey == key else { return }
                    self.positionKey = ""
                    PlaybackPositions.shared.save(key,seconds:0)
                    if let next = self.loader?.next, rows.indices.contains(next) {
                        self.open(id:id,index:next,file:rows[next],rows:rows)
                    }
                }
            }
        }
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        player?.play()
    }

    func makeWindow(id: String, index: Int, file: FileRow, engine: EmbeddedEngine) -> NSWindow? {
        guard Self.supports(file.name), file.size > 0 else { return nil }
        window?.close()
        let source = MediaLoader(id: id, index: index, file: file, engine: engine)
        loader = source
        let asset = Self.asset(for: file.name)
        asset.resourceLoader.setDelegate(source, queue: .main)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8
        let view = AVPlayerView()
        view.allowsPictureInPicturePlayback = true
        view.controlsStyle = .floating
        player = AVPlayer(playerItem: item)
        view.player = player
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 440),
                             styleMask: [.titled,.resizable,.closable,.miniaturizable], backing: .buffered, defer: false)
        window = panel
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        panel.delegate = self
        panel.title = file.name
        source.buffering = { [weak panel] waiting, seconds in
            if waiting && seconds > 0 { panel?.subtitle = "Buffering · about \(seconds)s per piece"; return }
            panel?.subtitle = waiting ? "Waiting for verified pieces · Keep the download running" : ""
        }
        observation = item.observe(\.status, options: [.initial, .new]) { [weak panel] item, _ in
            if item.status == .failed {
                Task { @MainActor in panel?.subtitle = "Cannot decode this file · Check file integrity or open the completed file in another player" }
            }
        }
        return panel
    }

    func windowWillClose(_ notification: Notification) {
        if let seconds = player?.currentTime().seconds, seconds > 1 {
            PlaybackPositions.shared.save(positionKey,seconds:seconds)
        }
        positionKey = ""
        if let clock { player?.removeTimeObserver(clock) }
        if let ended { NotificationCenter.default.removeObserver(ended) }
        clock = nil
        ended = nil
        observation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        loader?.stop()
        loader = nil
        player = nil
        window = nil
    }
}
