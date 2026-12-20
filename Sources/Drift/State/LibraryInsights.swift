// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

enum SeedPolicy: Int, CaseIterable {
    case inherit = 0, unlimited = -1, equal = 100, double = 200, triple = 300, hour = -60, day = -1440
    var title: String {
        switch self {
        case .inherit: "Use global settings"
        case .unlimited: "Unlimited"
        case .equal: "Pause at ratio 1"
        case .double: "Pause at ratio 2"
        case .triple: "Pause at ratio 3"
        case .hour: "Pause after 1 hour"
        case .day: "Pause after 24 hours"
        }
    }
}

struct TrackerHistory: Codable {
    private(set) var samples = [Bool]()
    var score: Int? {
        samples.isEmpty ? nil : 100 * samples.filter { $0 }.count / samples.count
    }
    mutating func record(_ status: String) {
        guard status == "Working" || status == "Not working" else { return }
        if samples.count == 60 { samples.removeFirst() }
        samples.append(status == "Working")
    }
}

struct PeerSummary {
    let sources, idle: Int
    let largestShare: Int
    init(_ rows: [PeerRow]) {
        let rates = rows.lazy.map { Double(max(0, $0.downSpeed)) }
        let total = rates.reduce(0, +)
        largestShare = total > 0 ? Int(((rates.max() ?? 0) * 100 / total).rounded()) : 0
        sources = rows.count { $0.downSpeed > 0 }
        idle = rows.count { $0.downSpeed == 0 && $0.upSpeed == 0 }
    }
}

struct ContentKey: Hashable {
    let length, width: Int64
    let digest: Data

    init?(_ meta: TorrentMeta) {
        guard meta.totalLength > 0, meta.pieceCount > 0, !meta.pieceData.isEmpty else { return nil }
        length = meta.totalLength
        width = meta.pieceLength
        digest = Data(SHA256.hash(data: meta.pieceData))
    }

    @concurrent static func scan(_ rows: [TorrentSummary], engine: EmbeddedEngine) async throws -> ([[TorrentSummary]], Int) {
        var groups = [ContentKey: [TorrentSummary]]()
        var skipped = 0
        let candidates = Dictionary(grouping: rows, by: \.size)
        for (size, group) in candidates {
            guard size > 0 else { skipped += group.count; continue }
            guard group.count > 1 else { continue }
            for row in group {
                try Task.checkCancellation()
                guard let bytes = try? await engine.torrentExportData(id: row.id),
                      let meta = try? TorrentMeta.decode(bytes), let key = Self(meta) else {
                    skipped += 1
                    continue
                }
                groups[key, default: []].append(row)
            }
        }
        return (groups.values.filter { $0.count > 1 }.sorted { $0[0].size > $1[0].size }, skipped)
    }
}

// Store bounded observations without persisting tracker URLs or peer addresses.
@MainActor final class ObservationHistory {
    static let shared = ObservationHistory()
    private struct Record: Codable {
        var tracker = TrackerHistory()
        var rates = [Int64]()
        var received: Int64 = 0
        var last = Date.distantPast
    }
    private let defaults: UserDefaults
    private let salt: String
    private var records: [String:Record]
    private var previous = [String:Int64]()
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        salt = defaults.string(forKey:"insights.salt") ?? UUID().uuidString
        defaults.set(salt,forKey:"insights.salt")
        records = (try? JSONDecoder().decode([String:Record].self,from:defaults.data(forKey:"insights.samples") ?? Data())) ?? [:]
    }
    private func key(_ id:String, _ kind:String) -> String {
        Data(SHA256.hash(data:Data((salt + id + "|" + kind).utf8)).prefix(16)).base64EncodedString()
    }
    private func persist() {
        if records.count > 1000 {
            for k in records.sorted(by: { $0.value.last < $1.value.last }).prefix(records.count - 900) {
                records.removeValue(forKey:k.key)
            }
        }
        defaults.set(try? JSONEncoder().encode(records),forKey:"insights.samples")
    }
    func trackers(_ id:String, rows:[TrackerRow]) -> [String:TrackerHistory] {
        var result = [String:TrackerHistory]()
        guard !id.isEmpty else { return result }
        var changed = false
        for row in rows.prefix(256) {
            let k = key(id,"tracker" + row.url)
            var r = records[k] ?? Record()
            if Date.now.timeIntervalSince(r.last) >= 9 {
                changed = true
                r.tracker.record(row.status)
                r.last = .now
                records[k] = r
            }
            result[row.url] = r.tracker
        }
        if changed { persist() }
        return result
    }
    func peers(_ id:String, rows:[PeerRow]) -> String {
        guard !id.isEmpty else { return "" }
        var now = [String:Int64]()
        var largest: Int64 = 0
        var changed = false
        for row in rows.prefix(512) {
            let k = key(id,"peer" + row.id)
            let bytes = max(0,row.downloaded)
            var r = records[k] ?? Record()
            let before = r.received
            if let prior = previous[k] {
                let delta = bytes >= prior ? bytes - prior : bytes
                r.received += min(delta,Int64.max - r.received)
            } else if r.received == 0 { r.received = bytes }
            now[k] = bytes
            // Idle peers should neither evict useful history nor rewrite the entire archive.
            if r.received != before {
                changed = true
                r.last = .now
                records[k] = r
            }
            largest = max(largest,r.received)
        }
        previous = now
        if changed { persist() }
        return largest == 0 ? "" : " · Top observed contribution " + ByteCountFormatter.string(fromByteCount:largest,countStyle:.file)
    }
    func speed(_ row:TorrentSummary) -> String {
        let k = key(row.id,"rate")
        var r = records[k] ?? Record()
        let average = r.rates.isEmpty ? 0 : r.rates.reduce(0.0) { $0 + Double($1) } / Double(r.rates.count)
        if row.downloadSpeed > 0 && Date.now.timeIntervalSince(r.last) >= 9 {
            r.rates = Array((r.rates + [row.downloadSpeed]).suffix(60))
            r.last = .now
            records[k] = r
            persist()
        }
        guard average > 0 && row.downloadSpeed > 0 else { return "Collecting samples" }
        let difference = 100 * (Double(row.downloadSpeed) / average - 1)
        return String(format:"%+.0f%% vs recent average",difference)
    }
}

extension TorrentSummary {
    var outlook: String {
        if driveMissing { return "Reconnect the original drive to continue." }
        if progress >= 1 { return "Complete" }
        if status == .stopped { return "Paused" }
        if status == .stalled || downloadSpeed == 0 {
            if seeds == 0 && peers == 0 { return "No sources · Check trackers and reannounce." }
            if seeds == 0 && availability < 1 { return "Incomplete swarm · Wait for a seed or try another source." }
            return "No progress · Check speed limits and free space."
        }
        if seeds >= 2 && eta != nil { return "High · Multiple seeds" }
        if seeds > 0 || availability >= 1 { return "Moderate · Complete source available" }
        return "Uncertain · No confirmed complete source"
    }
}

@MainActor final class PlaybackPositions {
    static let shared = PlaybackPositions(defaults:.standard)
    private let defaults: UserDefaults
    private let storage = "playback.positions"
    private struct Entry: Codable {
        let seconds: Double
        let modified: Date
    }
    private var entries: [String:Entry]
    init(defaults:UserDefaults) {
        self.defaults = defaults
        entries = (try? JSONDecoder().decode([String:Entry].self,from:defaults.data(forKey:storage) ?? Data())) ?? [:]
    }
    func read(_ key:String) -> Double { entries[key]?.seconds ?? 0 }
    func save(_ key:String, seconds:Double) {
        guard !key.isEmpty, seconds.isFinite, seconds >= 0 else { return }
        entries[key] = seconds > 1 ? Entry(seconds:seconds,modified:.now) : nil
        if entries.count > 256, let oldest = entries.min(by:{ $0.value.modified < $1.value.modified }) {
            entries.removeValue(forKey:oldest.key)
        }
        defaults.set(try? JSONEncoder().encode(entries),forKey:storage)
    }
}
