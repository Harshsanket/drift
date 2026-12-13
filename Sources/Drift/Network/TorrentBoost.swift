// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

// MARK: - Bencode

/// Minimal bencode value tree, enough to parse .torrent metadata.
enum Bencode: Equatable, Sendable {
    case int(Int64)
    case string(Data)
    case list([Bencode])
    case dict([String: Bencode])

    var stringData: Data? {
        if case .string(let data) = self { return data }
        return nil
    }

    var stringValue: String? {
        stringData.flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }
    }

    var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    var listValue: [Bencode]? {
        if case .list(let list) = self { return list }
        return nil
    }

    var dictValue: [String: Bencode]? {
        if case .dict(let dict) = self { return dict }
        return nil
    }

    static func infoHash(_ data: Data) throws -> String? {
        guard data.first == 100 else { return nil }
        var cursor = 1
        while cursor < data.count, data[data.startIndex + cursor] != 101 {
            let key = try parseString(data, &cursor)
            let start = cursor
            _ = try parse(data, &cursor, depth: 1)
            if key == Data("info".utf8) {
                let info = data[(data.startIndex + start)..<(data.startIndex + cursor)]
                return Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
            }
        }
        return nil
    }

    static func decode(_ data: Data) throws -> Bencode {
        var cursor = 0
        let value = try parse(data, &cursor, depth: 0)
        guard cursor == data.count else { throw BoostError.metaBad("trailing data") }
        return value
    }

    private static func parse(_ data: Data, _ cursor: inout Int, depth: Int) throws -> Bencode {
        guard depth <= 64 else { throw BoostError.metaBad("nesting limit exceeded") }
        guard cursor < data.count else { throw BoostError.metaBad("truncated") }
        let byte = data[data.startIndex + cursor]
        switch byte {
        case UInt8(ascii: "d"):
            cursor += 1
            var dict: [String: Bencode] = [:]
            while cursor < data.count, data[data.startIndex + cursor] != UInt8(ascii: "e") {
                let key = try parseString(data, &cursor)
                let value = try parse(data, &cursor, depth: depth + 1)
                let keyText = String(data: key, encoding: .isoLatin1) ?? ""
                dict[keyText] = value
            }
            guard cursor < data.count else { throw BoostError.metaBad("truncated dict") }
            cursor += 1
            return .dict(dict)
        case UInt8(ascii: "l"):
            cursor += 1
            var list: [Bencode] = []
            while cursor < data.count, data[data.startIndex + cursor] != UInt8(ascii: "e") {
                list.append(try parse(data, &cursor, depth: depth + 1))
            }
            guard cursor < data.count else { throw BoostError.metaBad("truncated list") }
            cursor += 1
            return .list(list)
        case UInt8(ascii: "i"):
            cursor += 1
            guard let end = BencodeUt.findByte(UInt8(ascii: "e"), from: cursor, in: data) else {
                throw BoostError.metaBad("unterminated int")
            }
            let text = String(decoding: data[(data.startIndex + cursor)..<(data.startIndex + end)], as: UTF8.self)
            guard BencodeUt.isInteger(text), let value = Int64(text) else {
                throw BoostError.metaBad("bad int \(text)")
            }
            cursor = end + 1
            return .int(value)
        default:
            return .string(try parseString(data, &cursor))
        }
    }

    private static func parseString(_ data: Data, _ cursor: inout Int) throws -> Data {
        guard let colon = BencodeUt.findByte(UInt8(ascii: ":"), from: cursor, in: data) else {
            throw BoostError.metaBad("unterminated string length")
        }
        let lengthText = String(decoding: data[(data.startIndex + cursor)..<(data.startIndex + colon)], as: UTF8.self)
        guard let length = Int(lengthText), length >= 0, String(length) == lengthText else {
            throw BoostError.metaBad("bad string length \(lengthText)")
        }
        let start = colon + 1
        guard data.count - start >= length else {
            throw BoostError.metaBad("string exceeds input")
        }
        cursor = start + length
        return Data(data[(data.startIndex + start)..<(data.startIndex + cursor)])
    }
}

private enum BencodeUt {
    static func isInteger(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") ? text.dropFirst() : text[...]
        return !digits.isEmpty && digits.allSatisfy { $0.isNumber }
    }

    static func findByte(_ byte: UInt8, from start: Int, in data: Data) -> Int? {
        let position = data.startIndex + start
        guard position < data.endIndex else { return nil }
        var index = position
        while index < data.endIndex {
            if data[index] == byte { return start + (index - position) }
            index = data.index(after: index)
        }
        return nil
    }
}

// MARK: - Errors

enum BoostError: LocalizedError {
    case metaBad(String)
    case noSources
    case torrentState(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .metaBad(let why): "Torrent metadata unreadable (\(why))"
        case .noSources: "No boost sources: this torrent has no HTTP web seeds (try a mirror URL)"
        case .torrentState(let why): why
        case .unsupported(let why): why
        }
    }
}

// MARK: - Torrent metadata

struct TorrentMeta: Sendable, Equatable {
    static let maxPieceBytes = 16 * 1024 * 1024

    /// Files with their absolute byte offsets in the torrent payload space.
    struct FileInfo: Sendable, Equatable {
        var path: String
        var length: Int64
        var offset: Int64
        var isPadding = false
    }

    /// One contiguous run of piece bytes mapped into a specific file.
    struct PieceSpan: Sendable, Equatable {
        var fileIndex: Int
        var fileOffset: Int64
        var pieceOffset: Int64
        var length: Int64
    }

    let name: String
    let pieceLength: Int64
    let pieceCount: Int
    let pieceData: Data
    let totalLength: Int64
    let files: [FileInfo]
    let isMultiFile: Bool
    /// BEP-19 url-list entries. May be empty even when qB-level webseeds
    /// exist; sources union both at boost time.
    let urlList: [String]
    /// v2 `file tree` layouts can't be piece-boosted (per-file root hashes).
    let isV2: Bool

    static func decode(_ data: Data) throws -> TorrentMeta {
        guard let root = try? Bencode.decode(data).dictValue else {
            throw BoostError.metaBad("not a torrent dict")
        }
        guard let info = root["info"]?.dictValue else {
            throw BoostError.metaBad("missing info")
        }
        guard let pieceLength = info["piece length"]?.intValue, pieceLength > 0 else {
            throw BoostError.metaBad("missing piece length")
        }
        guard pieceLength <= Int64(maxPieceBytes) else {
            throw BoostError.unsupported("Boost supports pieces up to 16 MiB")
        }
        guard let rawPieces = info["pieces"]?.stringData else {
            if info["file tree"]?.dictValue != nil {
                throw BoostError.unsupported("BitTorrent v2 torrents can't be piece-boosted yet")
            }
            throw BoostError.metaBad("missing piece hashes")
        }
        guard rawPieces.count % 20 == 0, rawPieces.count >= 20 else {
            throw BoostError.metaBad("pieces not multiple of 20")
        }
        let pieceCount = rawPieces.count / 20
        let name = info["name.utf-8"]?.stringValue ?? info["name"]?.stringValue ?? ""
        guard validPathComponent(name) else { throw BoostError.metaBad("invalid torrent name") }
        var files: [FileInfo] = []
        var total: Int64 = 0
        let isMultiFile: Bool
        if let topLevel = info["length"]?.intValue {
            isMultiFile = false
            files = [FileInfo(path: name, length: topLevel, offset: 0)]
            total = topLevel
        } else if let entries = info["files"]?.listValue {
            isMultiFile = true
            for entry in entries {
                guard let dict = entry.dictValue, let length = dict["length"]?.intValue, length >= 0 else {
                    throw BoostError.metaBad("invalid file length")
                }
                let pathParts = (dict["path.utf-8"] ?? dict["path"])?.listValue ?? []
                let components = pathParts.compactMap(\.stringValue)
                guard !components.isEmpty, components.count == pathParts.count,
                      components.allSatisfy(validPathComponent) else {
                    throw BoostError.metaBad("invalid file path")
                }
                let (nextOffset, overflow) = total.addingReportingOverflow(length)
                guard !overflow else { throw BoostError.metaBad("file lengths exceed supported size") }
                files.append(FileInfo(
                    path: components.joined(separator: "/"), length: length, offset: total,
                    isPadding: dict["attr"]?.stringValue?.contains("p") == true
                ))
                total = nextOffset
            }
        } else {
            throw BoostError.metaBad("unknown info layout")
        }
        guard total > 0, !files.isEmpty else {
            throw BoostError.metaBad("no files")
        }
        guard (total - 1) / pieceLength + 1 == Int64(pieceCount) else {
            throw BoostError.metaBad("piece count does not match file lengths")
        }
        var urlList: [String] = []
        if let seeds = root["url-list"] {
            if let single = seeds.stringValue {
                urlList = [single]
            } else if let entries = seeds.listValue {
                urlList = entries.compactMap { $0.stringValue }
            }
        }
        let isV2 = info["file tree"]?.dictValue != nil
        return TorrentMeta(
            name: name,
            pieceLength: pieceLength,
            pieceCount: pieceCount,
            pieceData: rawPieces,
            totalLength: total,
            files: files,
            isMultiFile: isMultiFile,
            urlList: urlList,
            isV2: isV2
        )
    }

    private static func validPathComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.contains("/") && !component.contains("\\") && !component.contains("\0")
    }

    func pieceHash(_ index: Int) -> Data {
        guard (0..<pieceCount).contains(index) else { return Data() }
        let start = index * 20
        return pieceData.subdata(in: start..<start + 20)
    }

    /// Piece payload length (last piece may be short).
    func pieceLengthFor(_ index: Int) -> Int64 {
        guard (0..<pieceCount).contains(index) else { return 0 }
        let start = Int64(index) * pieceLength
        return min(pieceLength, max(0, totalLength - start))
    }

    /// Contiguous runs of piece bytes mapped into the file table.
    func spans(forPiece index: Int) -> [PieceSpan] {
        guard (0..<pieceCount).contains(index) else { return [] }
        let pieceStart = Int64(index) * pieceLength
        let pieceEnd = pieceStart + pieceLengthFor(index)
        guard pieceEnd > pieceStart else { return [] }
        var out: [PieceSpan] = []
        var lowerFile = 0
        var upperFile = files.count
        while lowerFile < upperFile {
            let middle = (lowerFile + upperFile) / 2
            let file = files[middle]
            if file.offset + file.length <= pieceStart { lowerFile = middle + 1 }
            else { upperFile = middle }
        }
        for slot in lowerFile..<files.count {
            let file = files[slot]
            if file.offset >= pieceEnd { break }
            let fileEnd = file.offset + file.length
            let lower = max(pieceStart, file.offset)
            let upper = min(pieceEnd, fileEnd)
            guard lower < upper else { continue }
            out.append(PieceSpan(
                fileIndex: slot,
                fileOffset: lower - file.offset,
                pieceOffset: lower - pieceStart,
                length: upper - lower
            ))
        }
        return out
    }
}

// MARK: - HTTP sources

enum TorrentBoostSource: Hashable, Sendable {
    /// A BEP 19 web seed, or a user-supplied mirror directory.
    case webSeed(URL)
    /// A mirror containing the whole v1 payload in order, including any pad bytes.
    case payload(URL)

    struct Range: Sendable, Equatable {
        var url: URL
        var offset: Int64
        var length: Int64
        var fileLength: Int64
        var pieceOffset: Int

        var end: Int64 { offset + length - 1 }

        func matches(_ response: HTTPURLResponse) -> Bool {
            guard response.statusCode == 206,
                  let contentRange = response.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
                  contentRange == "bytes \(offset)-\(end)/\(fileLength)" ||
                    contentRange == "bytes \(offset)-\(end)/*"
            else { return false }
            return response.expectedContentLength < 0 || response.expectedContentLength == length
        }
    }

    static func url(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil
        else { return nil }
        return url
    }

    static func mirror(_ url: URL) -> TorrentBoostSource {
        url.path().hasSuffix("/") ? .webSeed(url) : .payload(url)
    }

    func ranges(for index: Int, meta: TorrentMeta) -> [Range]? {
        guard (0..<meta.pieceCount).contains(index) else { return nil }
        switch self {
        case .payload(let url):
            return [Range(
                url: url, offset: Int64(index) * meta.pieceLength,
                length: meta.pieceLengthFor(index), fileLength: meta.totalLength, pieceOffset: 0
            )]
        case .webSeed(let base):
            var ranges: [Range] = []
            for span in meta.spans(forPiece: index) {
                let file = meta.files[span.fileIndex]
                // BEP 19 pad files are virtual zero bytes and need no HTTP request.
                if file.isPadding { continue }
                let url: URL?
                if meta.isMultiFile {
                    url = Self.appending([meta.name] + file.path.components(separatedBy: "/"), to: base)
                } else if base.path().hasSuffix("/") {
                    url = Self.appending([file.path], to: base)
                } else {
                    url = base
                }
                guard let url else { return nil }
                ranges.append(Range(
                    url: url, offset: span.fileOffset, length: span.length,
                    fileLength: file.length, pieceOffset: Int(span.pieceOffset)
                ))
            }
            return ranges
        }
    }

    private static func appending(_ path: [String], to base: URL) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))
        let encoded = path.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }
        guard encoded.count == path.count else { return nil }
        let separator = components.percentEncodedPath.hasSuffix("/") ? "" : "/"
        components.percentEncodedPath += separator + encoded.joined(separator: "/")
        return components.url
    }
}

// MARK: - Boost task

/// Fetches missing pieces from HTTP and submits verified bytes to libtorrent.
/// The engine writes through its existing layout and checks that each piece lands.
@MainActor
@Observable
final class TorrentBoostTask: Identifiable {
    enum Status: String {
        case planning
        case boosting
        case done
        case failed
    }

    private enum PieceResult {
        case added(bytes: Int)
        case alreadyPresent
        case unavailable
    }

    let id = UUID()
    let hash: String
    let torrentName: String

    private(set) var status: Status = .planning
    private(set) var totalMissing = 0
    private(set) var boostedPieces = 0
    private(set) var boostedBytes: Int64 = 0
    private(set) var liveSpeedBps = 0.0
    private(set) var message = ""
    private(set) var sourceCount = 0

    private let engine: any TorrentEngine
    private let extraMirror: String?
    private let makeSession: () throws -> URLSession
    private var speedMarkDate = Date()
    private var speedMarkBytes: Int64 = 0
    private var runTask: Task<Void, Never>?

    init(
        engine: any TorrentEngine, hash: String, torrentName: String, extraMirror: String? = nil,
        makeSession: (() throws -> URLSession)? = nil
    ) {
        self.engine = engine
        self.hash = hash
        self.torrentName = torrentName
        self.extraMirror = extraMirror
        self.makeSession = makeSession ?? Self.makeHTTPRangeSession
    }

    func start() {
        guard status == .planning, runTask == nil else { return }
        runTask = Task { await run() }
    }

    func cancel() {
        runTask?.cancel()
    }

    private func run() async {
        defer {
            liveSpeedBps = 0
            runTask = nil
        }
        do {
            try Task.checkCancellation()
            let export = try await engine.torrentExportData(id: hash)
            let meta = try TorrentMeta.decode(export)
            var sources: [TorrentBoostSource] = []
            if let extraMirror, let url = TorrentBoostSource.url(extraMirror) {
                sources.append(.mirror(url))
            }
            let webSeeds = await engine.webSeedURLs(id: hash)
            for seed in webSeeds + meta.urlList {
                if let url = TorrentBoostSource.url(seed), !sources.contains(.webSeed(url)) {
                    sources.append(.webSeed(url))
                }
            }
            guard !sources.isEmpty else { throw BoostError.noSources }

            let states = try await engine.pieceStates(id: hash)
            guard states.count == meta.pieceCount else {
                throw BoostError.torrentState("The piece bitmap does not match the torrent metadata")
            }
            let missing = states.indices.filter { states[$0] == 0 }
            totalMissing = missing.count
            sourceCount = sources.count
            try Task.checkCancellation()
            guard !missing.isEmpty else {
                message = "All pieces are already present"
                status = .done
                return
            }

            let session = try makeSession()
            defer { session.invalidateAndCancel() }

            status = .boosting
            let parallelism = max(1, min(
                BoosterSettings.shared.streamCount, TorrentMeta.maxPieceBytes / Int(meta.pieceLength)
            ))
            var unresolved = 0
            var batchesWithoutProgress = 0
            for start in stride(from: 0, to: missing.count, by: parallelism) {
                try Task.checkCancellation()
                let batch = missing[start..<min(start + parallelism, missing.count)]
                let unavailable = try await processBatch(batch, meta: meta, sources: sources, session: session)
                try Task.checkCancellation()
                unresolved += unavailable
                batchesWithoutProgress = unavailable == batch.count ? batchesWithoutProgress + 1 : 0
                if batchesWithoutProgress == 2 {
                    throw BoostError.torrentState("No source provided usable pieces in two consecutive batches")
                }
            }
            if boostedPieces == 0, unresolved > 0 {
                throw BoostError.torrentState("No source provided usable pieces")
            }
            message = unresolved == 0
                ? "Boosted \(boostedPieces) pieces"
                : "Boosted \(boostedPieces) pieces · \(unresolved) unavailable from HTTP sources"
            status = .done
        } catch {
            message = Task.isCancelled ? "Boost cancelled" : error.localizedDescription
            status = .failed
        }
    }

    private static func makeHTTPRangeSession() throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 90
        configuration.allowsCellularAccess = BoosterSettings.shared.allowCellular
        configuration.allowsExpensiveNetworkAccess = BoosterSettings.shared.allowCellular || TunnelProxy.isRequired
        return try TunnelProxy.makeSession(configuration)
    }

    private func processBatch(
        _ pieces: ArraySlice<Int>, meta: TorrentMeta, sources: [TorrentBoostSource], session: URLSession
    ) async throws -> Int {
        try await withThrowingTaskGroup(of: PieceResult.self, returning: Int.self) { [engine, hash] group in
            for piece in pieces {
                group.addTask {
                    try await Self.fetchAndSubmit(
                        piece: piece, meta: meta, sources: sources, session: session,
                        engine: engine, hash: hash
                    )
                }
            }
            var unavailable = 0
            for try await result in group {
                switch result {
                case .added(let bytes): recordPiece(bytes: bytes)
                case .alreadyPresent: break
                case .unavailable: unavailable += 1
                }
            }
            return unavailable
        }
    }

    private func recordPiece(bytes: Int) {
        boostedPieces += 1
        boostedBytes += Int64(bytes)
        speedMarkBytes += Int64(bytes)
        let now = Date()
        let interval = now.timeIntervalSince(speedMarkDate)
        if interval > 0.4 {
            liveSpeedBps = Double(speedMarkBytes) / interval
            speedMarkBytes = 0
            speedMarkDate = now
        }
    }

    private nonisolated static func fetchAndSubmit(
        piece: Int, meta: TorrentMeta, sources: [TorrentBoostSource], session: URLSession,
        engine: any TorrentEngine, hash: String
    ) async throws -> PieceResult {
        // A peer can fill the same piece while the HTTP transfer is in progress.
        if try await engine.hasBoostPiece(id: hash, piece: piece) { return .alreadyPresent }
        for source in sources {
            try Task.checkCancellation()
            guard let data = try await fetchPiece(piece, meta: meta, source: source, session: session) else {
                continue
            }
            try Task.checkCancellation()
            guard try await engine.submitBoostPiece(id: hash, piece: piece, data: data) else {
                return .alreadyPresent
            }
            let deadline = ContinuousClock.now + .seconds(15)
            repeat {
                try Task.checkCancellation()
                if try await engine.hasBoostPiece(id: hash, piece: piece) { return .added(bytes: data.count) }
                try await Task.sleep(for: .milliseconds(150))
            } while ContinuousClock.now < deadline
            throw BoostError.torrentState("The engine did not confirm writing piece \(piece)")
        }
        return .unavailable
    }

    private nonisolated static func fetchPiece(
        _ index: Int, meta: TorrentMeta, source: TorrentBoostSource, session: URLSession
    ) async throws -> Data? {
        guard let ranges = source.ranges(for: index, meta: meta) else { return nil }
        var piece = Data(count: Int(meta.pieceLengthFor(index)))
        do {
            for range in ranges {
                let data = try await fetchRange(range, using: session)
                piece.replaceSubrange(range.pieceOffset..<(range.pieceOffset + data.count), with: data)
            }
        } catch {
            try Task.checkCancellation()
            return nil
        }
        return Data(Insecure.SHA1.hash(data: piece)) == meta.pieceHash(index) ? piece : nil
    }

    nonisolated static func fetchRange(_ range: TorrentBoostSource.Range, using session: URLSession) async throws -> Data {
        try await PowerManagementManager.shared.paceHTTP(bytes: Int64(range.length))
        var request = URLRequest(url: range.url)
        request.setValue("bytes=\(range.offset)-\(range.end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let (data, response) = try await BoosterRoutes.shared.pinned(request, limit: Int(range.length)) {
            guard range.matches(response), data.count == range.length else { throw DownloadError.rangeRejected }
            return data
        }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse, range.matches(response) else {
            throw BoostError.torrentState("The source did not return the requested byte range")
        }
        var data = Data()
        data.reserveCapacity(Int(range.length))
        for try await byte in bytes {
            guard data.count < range.length else {
                throw BoostError.torrentState("The source returned too many bytes")
            }
            data.append(byte)
        }
        guard data.count == range.length else {
            throw BoostError.torrentState("The source returned a short byte range")
        }
        return data
    }
}
