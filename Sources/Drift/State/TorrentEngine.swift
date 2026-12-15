// SPDX-License-Identifier: GPL-3.0-only
import Foundation

protocol TorrentEngine: Sendable {
    // Core
    func loadTorrents() -> [TorrentSummary]
    func loadDetails(for id: String) -> TorrentDetails
    func fetchDetails(for id: String) async -> TorrentDetails
    func setFilePriority(id: String, fileIndex: Int, priority: FilePriority)
    func addTorrent(source: AddSource, options: AddOptions) -> TorrentSummary
    func start(ids: [String])
    func stop(ids: [String])
    func remove(ids: [String], deleteFiles: Bool, onUndo: @escaping @MainActor @Sendable (String) -> Void)

    func undoRemoval(token: String)

    // Lifecycle (A1)
    func forceStart(ids: [String])
    func recheck(ids: [String])
    func queue(ids: [String], move: QueueMove)
    func setLocation(ids: [String], location: String)
    func rename(id: String, name: String)
    func toggleSequentialDownload(ids: [String])
    func toggleFirstLastPiecePriority(ids: [String])
    func setSuperSeeding(ids: [String], enabled: Bool)
    func setAutoManagement(ids: [String], enabled: Bool)
    func setTorrentLimits(ids: [String], downloadBytesPerSec: Int, uploadBytesPerSec: Int)

    // Categories & tags (A2)
    func categories() -> [TorrentCategory]
    func createCategory(name: String, savePath: String?)
    func editCategory(name: String, savePath: String?)
    func removeCategories(names: [String])
    func setCategory(ids: [String], category: String?)

    func tags() -> [String]
    func createTags(_ names: [String])
    func deleteTags(_ names: [String])
    func addTags(ids: [String], tags: [String])
    func removeTags(ids: [String], tags: [String])

    // Details management (A4)
    func addTrackers(id: String, urls: [String])
    func editTracker(id: String, oldURL: String, newURL: String)
    func removeTrackers(id: String, urls: [String])
    func reannounceTrackers(id: String)
    func addWebSeeds(id: String, urls: [String])
    func editWebSeed(id: String, oldURL: String, newURL: String)
    func removeWebSeeds(id: String, urls: [String])

    // Peer management: bans persist in the embedded engine session.
    func bannedIPs() async -> [String]
    func banIPs(_ ips: [String]) async
    func unbanIPs(_ ips: [String]) async

    // Global transfer controls (A6)
    func engineStatistics() -> EngineStatistics?

    // Session settings & torrent creator
    func engineVersionInfo() -> (engine: String, version: String, libtorrent: String, listenPort: Int)
    func sessionSettings() async throws -> SessionSettingsPayload
    func updateSessionSettings(_ settings: SessionSettingsPayload) async throws -> SessionSettingsPayload
    func createTorrent(_ request: CreateTorrentRequest) async throws -> CreateTorrentResult

    // Booster support (embedded engine)
    func torrentExportData(id: String) async throws -> Data
    func webSeedURLs(id: String) async -> [String]
    func pieceStates(id: String) async throws -> [Int]
    func submitBoostPiece(id: String, piece: Int, data: Data) async throws -> Bool
    func hasBoostPiece(id: String, piece: Int) async throws -> Bool

    // Search (embedded Jackett/Prowlarr)
    func startSearch(pattern: String, category: String) async -> Int64?
    func stopSearch(id: Int64)
    func deleteSearch(id: Int64)
    func searchResults(id: Int64) async -> SearchSnapshot?
}

extension TorrentEngine {
    /// Default bodies so engines implement only what they support; the
    /// unsupported surface stays a silent no-op (the UI logs at call sites).
    /// These are requirement defaults — all methods above are protocol
    /// requirements, so `any TorrentEngine` dispatch stays dynamic.

    // Lifecycle
    func forceStart(ids: [String]) {}
    func recheck(ids: [String]) {}
    func queue(ids: [String], move: QueueMove) {}
    func setLocation(ids: [String], location: String) {}
    func rename(id: String, name: String) {}
    func toggleSequentialDownload(ids: [String]) {}
    func toggleFirstLastPiecePriority(ids: [String]) {}
    func setSuperSeeding(ids: [String], enabled: Bool) {}
    func setAutoManagement(ids: [String], enabled: Bool) {}
    func setTorrentLimits(ids: [String], downloadBytesPerSec: Int, uploadBytesPerSec: Int) {}

    // Categories & tags
    func categories() -> [TorrentCategory] { [] }
    func createCategory(name: String, savePath: String?) {}
    func editCategory(name: String, savePath: String?) {}
    func removeCategories(names: [String]) {}
    func setCategory(ids: [String], category: String?) {}

    func tags() -> [String] { [] }
    func createTags(_ names: [String]) {}
    func deleteTags(_ names: [String]) {}
    func addTags(ids: [String], tags: [String]) {}
    func removeTags(ids: [String], tags: [String]) {}

    // Details management
    func addTrackers(id: String, urls: [String]) {}
    func editTracker(id: String, oldURL: String, newURL: String) {}
    func removeTrackers(id: String, urls: [String]) {}
    func reannounceTrackers(id: String) {}
    func addWebSeeds(id: String, urls: [String]) {}
    func editWebSeed(id: String, oldURL: String, newURL: String) {}
    func removeWebSeeds(id: String, urls: [String]) {}

    // Peer management (banned_IPs)
    func bannedIPs() async -> [String] { [] }
    func banIPs(_ ips: [String]) async {}
    func unbanIPs(_ ips: [String]) async {}

    // Global transfer controls (A6)
    func engineStatistics() -> EngineStatistics? { nil }
    func engineVersionInfo() -> (engine: String, version: String, libtorrent: String, listenPort: Int) {
        ("drift-engine", "0.2.0", "unknown", 0)
    }
    func sessionSettings() async throws -> SessionSettingsPayload { SessionSettingsPayload() }
    func updateSessionSettings(_ settings: SessionSettingsPayload) async throws -> SessionSettingsPayload { settings }
    func createTorrent(_ request: CreateTorrentRequest) async throws -> CreateTorrentResult {
        throw BoostError.unsupported("Torrent creation is not supported by this engine")
    }
    func torrentExportData(id: String) async throws -> Data {
        throw BoostError.metaBad("engine does not export torrent metadata")
    }
    func webSeedURLs(id: String) async -> [String] { [] }
    func pieceStates(id: String) async throws -> [Int] { [] }
    func submitBoostPiece(id: String, piece: Int, data: Data) async throws -> Bool {
        throw BoostError.unsupported("The engine does not support submitting pieces")
    }
    func hasBoostPiece(id: String, piece: Int) async throws -> Bool {
        throw BoostError.unsupported("The engine does not support confirming pieces")
    }
    func startSearch(pattern: String, category: String) async -> Int64? { nil }
    func stopSearch(id: Int64) {}
    func deleteSearch(id: Int64) {}
    func searchResults(id: Int64) async -> SearchSnapshot? {
        nil
    }
}

enum AddSource: Sendable {
    case magnetOrURL(String)
    case torrentFile(URL)
}
