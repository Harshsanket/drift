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

struct TrackerHistory {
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
