// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

enum SwarmHealth: String {
    case unknown = "Checking swarm"
    case searching = "Finding peers"
    case partial = "Partial availability"
    case limited = "One visible copy"
    case healthy = "Multiple copies"

    var symbol: String {
        switch self {
        case .unknown: "questionmark.circle"
        case .searching: "magnifyingglass"
        case .partial: "exclamationmark.triangle"
        case .limited: "circle.lefthalf.filled"
        case .healthy: "checkmark.circle.fill"
        }
    }
    var tint: Color {
        switch self {
        case .unknown, .searching: .secondary
        case .partial: .orange
        case .limited: .blue
        case .healthy: .green
        }
    }
}

extension TorrentSummary {
    var swarmHealth: SwarmHealth? {
        guard status == .downloading || status == .stalled, progress < 1 else { return nil }
        if seeds >= 2 { return .healthy }
        if seeds == 0 && peers == 0 { return .searching }
        if availability >= 2 { return .healthy }
        if seeds > 0 || availability >= 1 { return .limited }
        if size <= 0 || availability < 0 { return .unknown }
        return .partial
    }

    @MainActor func swarmExplanation(globalLimit: Int64) -> String {
        guard let health = swarmHealth else { return status.label }
        var text = "\(health.rawValue) · \(seeds) seeds · \(peers) peers total."
        switch health {
        case .searching:
            text += downloadSpeed > 0 ? " Data is arriving without connected peers." : " Check trackers and network settings."
        case .unknown: text += " Waiting for metadata or availability."
        case .partial: text += " Some pieces are missing from the visible swarm."
        case .limited, .healthy:
            if status == .stalled { text += " Check file priorities and whether peers are uploading." }
        }
        let limits = [Int64(downloadLimit), globalLimit].filter { $0 > 0 }
        if let cap = limits.min() {
            text += " Download limit set to \(DesignSystem.Format.speed(cap))."
        }
        return text
    }
}

struct RateEstimate {
    private var time = -Double.infinity
    private var average = 0.0
    private var lastRemaining: Int64 = 0
    private var total: Int64 = 0

    mutating func sample(rate: Double, remaining: Int64, size: Int64, now: TimeInterval) -> TimeInterval? {
        guard rate.isFinite, rate > 0, remaining > 0 else {
            self = RateEstimate()
            return nil
        }
        let elapsed = now - time
        if elapsed < 0 || elapsed > 30 || total != size || remaining > lastRemaining {
            average = rate
        } else {
            average += (rate - average) * (1 - exp(-elapsed / 12))
        }
        time = now
        total = size
        lastRemaining = remaining
        return max(1, ceil(Double(remaining) / average))
    }
}

struct RollingETA {
    private var samples: [String: RateEstimate] = [:]

    mutating func update(_ rows: inout [TorrentSummary], now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var next: [String: RateEstimate] = [:]
        next.reserveCapacity(samples.count)
        for i in rows.indices {
            let row = rows[i]
            guard row.status == .downloading, row.downloadSpeed > 0, row.progress < 1 else {
                rows[i].eta = nil
                continue
            }
            guard row.remainingBytes > 0 else { continue }
            var sample = samples[row.id] ?? RateEstimate()
            rows[i].eta = sample.sample(rate: Double(row.downloadSpeed), remaining: row.remainingBytes,
                                        size: row.size, now: now)
            next[row.id] = sample
        }
        samples = next
    }
}

/// Evidence from the current snapshot. Avoid attributing an arbitrary low
/// rate to the user's ISP or a single torrent on a shared disk.
enum TransferConstraint: Equatable {
    case storage(Int64), offline, diskQueue, torrentLimit, globalLimit, noPeers, missingPieces, waiting

    @MainActor var message: String {
        switch self {
        case .storage(let bytes):
            "Downloads on this volume may need another \(DesignSystem.Format.size(bytes)). Check free space or move a download."
        case .offline: "No active network path. Check Wi-Fi or your VPN connection."
        case .diskQueue: "Disk writes are backing up. Try pausing another transfer."
        case .torrentLimit: "This torrent is near its download limit."
        case .globalLimit: "Transfers are near the shared download limit. Check Speed settings."
        case .noPeers: "No connected peers. Check tracker status and network settings."
        case .missingPieces: "Connected peers are missing some pieces. Waiting for another source."
        case .waiting: "Peers are connected but sending no data. Check file priorities."
        }
    }

    static func detect(_ row: TorrentSummary, stats: EngineStatistics?, globalLimit: Int64,
                       offline: Bool, shortfall: Int64?) -> Self? {
        guard let health = row.swarmHealth else { return nil }
        if let shortfall, shortfall > 0 { return .storage(shortfall) }
        if offline && row.downloadSpeed == 0 { return .offline }
        if let stats, stats.diskQueuedBytes >= 8 * 1024 * 1024 || stats.diskQueuedJobs >= 128 { return .diskQueue }
        if row.downloadLimit > 0 && Double(row.downloadSpeed) >= 0.95 * Double(row.downloadLimit) { return .torrentLimit }
        if globalLimit > 0, let stats, Double(stats.downloadSpeed) >= 0.95 * Double(globalLimit) { return .globalLimit }
        if row.downloadSpeed == 0 {
            if health == .searching { return .noPeers }
            if health == .partial { return .missingPieces }
            if row.status == .stalled && row.size > 0 { return .waiting }
        }
        return nil
    }
}
