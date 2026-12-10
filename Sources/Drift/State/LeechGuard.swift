// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// qBEE-inspired anti-leech rules. Decides which peers look leechy;
/// enforcement goes through the embedded engine's persistent ban list.
/// Shadow mode logs decisions without banning.
@MainActor
@Observable
final class LeechGuard {
    static let shared = LeechGuard()

    private static let storageKey = "drift.leechConfig"

    enum Mode: String, CaseIterable, Identifiable, Codable {
        case off
        case shadow
        case live

        var id: String { rawValue }

        var label: String {
            switch self {
            case .off: "Off"
            case .shadow: "Shadow (log only)"
            case .live: "Auto-ban"
            }
        }
    }

    struct Config: Sendable, Equatable, Codable {
        var mode: Mode = .shadow
        var banLeecherClients = true
        var leecherClients: [String] = Defaults.leecherClients
        var banIdleLeechers = true
        var idleMinutes = 15
        var banMediaPlayers = false
        var playerClients: [String] = []
        var whitelistClients: [String] = []
        var whitelistIPs: [String] = []
    }

    enum Defaults {
        /// qBEE-style leecher families: Xunlei, QQ, Baidu, Xfplay, DLBT,
        /// and offline downloaders. Matching is case-insensitive
        /// contains-bookmark on the client name.
        static let leecherClients = [
            "xunlei", "thunder", "xl0012", "xl0016", "xl0019",
            "qqdownload", "qqpcmgr", "baidunetdisk", "baidu",
            "xfplay", "dlbt", "dl37", "offline downloader", "offline",
        ]
    }

    struct Violation: Equatable, Identifiable {
        var id: String { "\(time.timeIntervalSince1970)|\(ip)|\(reason)" }
        var ip: String
        var client: String
        var reason: String
        var matched: String
        var time: Date
    }

    var config = Config()

    private init() {
        config = Self.loadConfig()
    }

    /// Most-recent-first decisions log (shadow + live + manual), capped.
    private(set) var log: [Violation] = []

    /// Where bans get executed; wired to the connected engine by the app
    /// root so the guard stays engine-agnostic.
    var performBan: (([String]) async -> Void)?
    var engineBans: (() async -> [String])?
    var performUnban: (([String]) async -> Void)?

    private var reviewTask: Task<Void, Never>?
    /// Track each peer's observation window per torrent.
    private var firstSeen: [String: [String: Date]] = [:]

    func startReview(using engine: EmbeddedEngine) {
        guard reviewTask == nil else { return }
        reviewTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.reviewConnectedPeers(using: engine)
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
            }
        }
    }

    private func reviewConnectedPeers(using engine: EmbeddedEngine) async {
        guard config.mode != .off, engine.isConnected else {
            firstSeen.removeAll()
            return
        }
        let torrents = engine.loadTorrents().filter { $0.peers > 0 }
        let ids = Set(torrents.map(\.id))
        firstSeen = firstSeen.filter { ids.contains($0.key) }
        for torrent in torrents {
            guard config.mode != .off, engine.isConnected, !Task.isCancelled else { return }
            if let peers = try? await engine.fetchPeers(for: torrent.id) {
                await review(peers: peers, torrentID: torrent.id)
            }
        }
    }

    private func review(peers: [PeerRow], torrentID: String) async {
        guard config.mode != .off else { return }
        let now = Date()
        let current = Set(peers.map(\.id))
        var observationTimes = (firstSeen[torrentID] ?? [:]).filter { current.contains($0.key) }

        var violations: [Violation] = []
        for row in peers {
            let since = observationTimes[row.id] ?? now
            observationTimes[row.id] = since
            if let violation = Self.violation(
                for: row, config: config, now: now, seenSince: since
            ) {
                violations.append(violation)
            }
        }
        firstSeen[torrentID] = observationTimes
        guard !violations.isEmpty else { return }

        append(violations, reasonPrefix: config.mode == .live ? "auto-banned" : "shadow")

        if config.mode == .live {
            let ips = Array(Set(violations.map(\.ip)))
            ips.forEach { writeProbeLog("[leechguard] ban ip=\($0)") }
            await performBan?(ips)
        }
    }

    func recordBans(_ ips: [String], reason: String) {
        guard !ips.isEmpty else { return }
        let entries = ips.map {
            Violation(ip: $0, client: "", reason: reason, matched: "", time: Date())
        }
        append(entries, reasonPrefix: reason)
    }

    func clearLog() {
        log.removeAll()
        writeProbeLog("[leechguard] log cleared")
    }

    func save() {
        Self.persist(config)
        writeProbeLog("[leechguard] config saved mode=\(config.mode.rawValue)")
    }

    // MARK: - Log

    private func append(_ entries: [Violation], reasonPrefix: String) {
        var entries = entries
        if config.mode == .shadow && reasonPrefix != "manual" && reasonPrefix != "unbanned" {
            entries = entries.map { violation in
                var copy = violation
                copy.reason = "\(violation.reason) (shadow)"
                return copy
            }
        }
        log.insert(contentsOf: entries, at: 0)
        if log.count > 200 {
            log.removeFirst(log.count - 200)
        }
    }

    // MARK: - Pure rule evaluation

    nonisolated static func violation(
        for row: PeerRow,
        config: Config,
        now: Date,
        seenSince: Date?
    ) -> Violation? {
        guard !whitelisted(row: row, config: config) else { return nil }

        if config.banLeecherClients,
           let matched = clientMatch(row: row, patterns: config.leecherClients) {
            return Violation(
                ip: row.ip, client: row.client,
                reason: "leecher client", matched: matched, time: now
            )
        }

        if config.banMediaPlayers, !config.playerClients.isEmpty,
           let matched = clientMatch(row: row, patterns: config.playerClients) {
            return Violation(
                ip: row.ip, client: row.client,
                reason: "media player", matched: matched, time: now
            )
        }

        let idle = max(1, config.idleMinutes) * 60
        if config.banIdleLeechers,
           let since = seenSince,
           now.timeIntervalSince(since) >= Double(idle),
           row.downloaded == 0, row.uploaded == 0,
           row.downSpeed == 0, row.upSpeed == 0 {
            return Violation(
                ip: row.ip, client: row.client,
                reason: "no transfer for \(config.idleMinutes) min",
                matched: "", time: now
            )
        }

        return nil
    }

    nonisolated static func whitelisted(row: PeerRow, config: Config) -> Bool {
        let client = row.client.lowercased()
        if config.whitelistClients.contains(where: { pattern in
            let trimmed = pattern.lowercased().trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && client.contains(trimmed)
        }) {
            return true
        }
        return config.whitelistIPs.contains { ip(row.ip, matchesEntry: $0) }
    }

    nonisolated static func clientMatch(row: PeerRow, patterns: [String]) -> String? {
        let hay = row.client.lowercased()
        guard !hay.isEmpty else { return nil }
        return patterns.first { pattern in
            let trimmed = pattern.lowercased().trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && hay.contains(trimmed)
        }
    }

    /// IP whitelist entry: exact "a.b.c.d" or CIDR "a.b.c.d/bits" (IPv4).
    nonisolated static func ip(_ candidate: String, matchesEntry entry: String) -> Bool {
        let entry = entry.trimmingCharacters(in: .whitespaces)
        guard !entry.isEmpty else { return false }
        if !entry.contains("/") {
            return candidate == entry
        }
        let parts = entry.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let bits = Int(parts[1]), (0...32).contains(bits),
              let candidateNet = Self.ipv4(candidate),
              let entryNet = Self.ipv4(String(parts[0]))
        else { return false }
        let mask = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        return (candidateNet & mask) == (entryNet & mask)
    }

    private nonisolated static func ipv4(_ text: String) -> UInt32? {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var value: UInt32 = 0
        for octet in octets {
            guard let Byte = UInt8(octet) else { return nil }
            value = value << 8 | UInt32(Byte)
        }
        return value
    }

    // MARK: - Persistence

    private static func loadConfig() -> Config {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else {
            return Config()
        }
        do {
            return try JSONDecoder().decode(Config.self, from: data)
        } catch {
            writeProbeLog("[leechguard] config decode failed, using defaults")
            return Config()
        }
    }

    private static func persist(_ config: Config) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

/// Pure shaping/merging of the engine's persistent banned-IP preference.
enum BannedIPPreferences {
    static func trimmedIP(_ ip: String) -> String {
        ip.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func split(_ raw: String) -> [String] {
        raw.split(separator: "\n", omittingEmptySubsequences: true)
            .map { trimmedIP(String($0)) }
            .filter { !$0.isEmpty }
    }

    /// Union preserving existing order first, then new entries; deduped.
    static func merge(existing: [String], new: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for ip in existing + new {
            let trimmed = trimmedIP(ip)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    static func remove(existing: [String], remove: [String]) -> [String] {
        let cut = Set(remove.map(trimmedIP).filter { !$0.isEmpty })
        return existing.map(trimmedIP).filter { !$0.isEmpty && !cut.contains($0) }
    }
}
