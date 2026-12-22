// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Queue reordering action, mirroring the qBittorrent API's four endpoints.
enum QueueMove: String {
    case top
    case up
    case down
    case bottom
}

enum ContentLayout: String, CaseIterable {
    case original = "Original"
    case subfolder = "Subfolder"
    case noSubfolder = "NoSubfolder"
}

struct TorrentCategory: Identifiable, Equatable {
    var name: String
    var savePath: String
    var id: String { name }
}

/// Snapshot of the embedded engine's session transfer stats.
struct EngineStatistics: Equatable, Sendable {
    var received: Int64
    var sent: Int64
    var wasted: Int64
    var globalRatio: Double
    var freeSpaceOnDisk: Int64
    var downloadSpeed: Int64 = 0
    var uploadSpeed: Int64 = 0

    // Detailed session & libtorrent metrics
    var allTimeDownload: Int64 = 0
    var allTimeUpload: Int64 = 0
    var totalFailedBytes: Int64 = 0
    var totalRedundantBytes: Int64 = 0
    var totalSeeds: Int64 = 0
    var totalLeeches: Int64 = 0
    var totalSize: Int64 = 0
    var totalRemaining: Int64 = 0
    var uptimeSeconds: Int64 = 0
    var listenPort: Int = 0

    var payloadDownload: Int64 = 0
    var payloadUpload: Int64 = 0
    var protocolOverheadDown: Int64 = 0
    var protocolOverheadUp: Int64 = 0
    var trackerDownload: Int64 = 0
    var trackerUpload: Int64 = 0
    var hasIncomingConnections: Bool = false

    var peersConnected: Int64 = 0
    var peersHalfOpen: Int64 = 0
    var peersTCP: Int64 = 0
    var peersUTP: Int64 = 0
    var peersBanned: Int64 = 0
    var peersBannedHash: Int64 = 0
    var unchokeSlots: Int64 = 0

    var dhtNodes: Int64 = 0
    var dhtTorrents: Int64 = 0
    var dhtBytesIn: Int64 = 0
    var dhtBytesOut: Int64 = 0

    var diskQueuedBytes: Int64 = 0
    var diskQueuedJobs: Int64 = 0
    var diskReadOps: Int64 = 0
    var diskWriteOps: Int64 = 0
    var diskBlocksRead: Int64 = 0
    var diskBlocksWritten: Int64 = 0
    var diskFilePoolHits: Int64 = 0
    var diskFilePoolMisses: Int64 = 0

    var bindingBlocked: Bool = false
    var vpnInterface: String? = nil
    var dhtEnabled: Bool = true
    var lsdEnabled: Bool = true
    var pexEnabled: Bool = true
    var upnpEnabled: Bool = false
    var natpmpEnabled: Bool = false
    var anonymousMode: Bool = false
    var encryptionMode: String = "prefer"
    var proxyType: String = "none"
}

/// Complete qBittorrent / libtorrent session settings synced with `drift-engine`.
struct SessionSettingsPayload: Codable, Equatable, Sendable {
    // Connection
    var savePath: String = "~/Downloads"
    var listenPort: Int = 0
    var randomPort: Bool = false
    var listenInterface: String = ""
    var outgoingInterface: String = ""

    static func isVPNAdapter(_ name: String) -> Bool {
        ["utun", "ipsec", "tun", "tap", "ppp", "wg"].contains { prefix in
            name.hasPrefix(prefix) && name.count > prefix.count &&
                name.utf8.dropFirst(prefix.count).allSatisfy { (48...57).contains($0) }
        }
    }

    var vpnInterface: String? {
        if Self.isVPNAdapter(listenInterface) { return listenInterface }
        return outgoingInterface.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { Self.isVPNAdapter($0) }
    }

    mutating func selectListener(_ name: String) {
        if Self.isVPNAdapter(name) {
            outgoingInterface = name
        } else if vpnInterface != nil {
            outgoingInterface = ""
        }
        listenInterface = name
    }

    mutating func enforceTunnelBinding() {
        if let vpnInterface { selectListener(vpnInterface) }
    }
    var peerRates: [String:[Int]]? = [:]
    var protocolMode: String = "both"  // both | tcp | utp
    var enableUPnP: Bool = false
    var enableNATPMP: Bool = false
    var connectionsLimit: Int = 500
    var maxConnectionsPerTorrent: Int = 100
    var uploadSlotsLimit: Int = 20
    var maxUploadsPerTorrent: Int = 8
    var proxyType: String = "none"  // none | socks4 | socks5 | http
    var proxyHost: String = ""
    var proxyPort: Int = 8080
    var proxyUsername: String = ""
    var proxyPassword: String = ""
    var proxyPeerConnections: Bool = true
    var proxyTrackerConnections: Bool = true
    var proxyHostnames: Bool = true
    var ipFilterEnabled: Bool = false
    var ipFilterPath: String = ""
    var applyIPFilterToTrackers: Bool = true

    // BitTorrent & Privacy
    var enableDHT: Bool = true
    var enableLSD: Bool = true
    var enablePeX: Bool = true
    var encryptionMode: String = "prefer"  // prefer | require | disable
    var anonymousMode: Bool = false
    var activeDownloads: Int = 4
    var activeSeeds: Int = 4
    var activeLimit: Int = 8
    var dontCountSlowTorrents: Bool = true
    var inactiveDownRate: Int = 2048
    var inactiveUpRate: Int = 2048
    var autoManageStartup: Int = 60
    var seedingRatioLimit: Double = -1
    var seedingTimeLimit: Int = -1
    var inactiveSeedingTimeLimit: Int = -1
    var seedingLimitAction: String = "stop"  // stop | remove | removeWithFiles
    var defaultTrackers: [String] = []

    // Speed & Rate Limiting
    var rateLimitIPOverhead: Bool = false
    var mixedModeAlgorithm: String = "prefer_tcp"  // prefer_tcp | peer_proportional

    // Downloads & Files
    var preallocateDisk: Bool = false
    var incompleteTempDirEnabled: Bool = false
    var incompleteTempDir: String = ""
    var appendIncompleteExtension: Bool = false
    var autoTorrentManagement: Bool = false

    // Advanced
    var allowMultipleConnectionsPerIP: Bool = true
    var validateHTTPSTrackers: Bool = true
    var ssrfMitigation: Bool = true
    var announceToAllTrackers: Bool = false
    var announceToAllTiers: Bool = false
    var outgoingPort: Int = 0
    var numOutgoingPorts: Int = 0
    var peerTOS: Int = 0
    var peerTurnover: Int = 4
    var peerTurnoverCutoff: Int = 90
    var peerTurnoverInterval: Int = 300
    var aioThreads: Int = 4
    var hashingThreads: Int = 1
    var filePoolSize: Int = 40
    var diskIOReadMode: String = "enable_os_cache"
    var diskIOWriteMode: String = "enable_os_cache"
    var checkingMemUsage: Int = 1024
    var maxQueuedDiskBytes: Int = 1_048_576
    var sendBufferWatermark: Int = 512_000
    var sendBufferLowWatermark: Int = 10_240
    var sendBufferWatermarkFactor: Int = 50
    var maxOutRequestQueue: Int = 500
    var maxAllowedInRequestQueue: Int = 500
    var chokingAlgorithm: String = "fixed_slots"
    var seedChokingAlgorithm: String = "round_robin"
    var suggestMode: String = "no_piece_suggestions"
    var connectionSpeed: Int = 30
    var maxConcurrentHTTPAnnounces: Int = 50
    var trackerCompletionTimeout: Int = 30
    var peerConnectTimeout: Int = 15
    var requestTimeout: Int = 60
    var dhtBootstrapNodes: String =
        "router.bittorrent.com:6881,router.utorrent.com:6881,dht.transmissionbt.com:6881,dht.aelitis.com:6881"
    var autoRecheckOnCompletion: Bool = false
    var resumeSaveInterval: Int = 30
}

struct CreateTorrentRequest: Sendable {
    var sourcePath: String
    var outputPath: String
    var pieceSize: Int = 0
    var isPrivate: Bool = false
    var startSeeding: Bool = false
    var comment: String = ""
    var trackers: [String] = []
    var webSeeds: [String] = []
}

struct CreateTorrentResult: Sendable {
    var outputPath: String
    var torrentID: String?
}

/// Options for adding a magnet/torrent, mapped 1:1 onto `torrents/add`
/// parameters. Pre-add defaults mirror qBittorrent's add dialog.
struct AddOptions: Equatable {
    var savePath: String = ""
    var category: String? = nil
    var tags: [String] = []
    var startAutomatically = true
    var sequentialDownload = false
    var firstLastPiecePriority = false
    var contentLayout: ContentLayout = .original
    var autoManaged = true
}

/// One row of an embedded Jackett/Prowlarr search.
struct SearchResult: Identifiable, Equatable, Hashable {
    var fileName: String
    var fileURL: String
    var fileSize: Int64
    var seeders: Int64
    var leechers: Int64
    var siteURL: String
    var engineName: String
    struct ID: Hashable {
        let fileURL: String
        let siteURL: String
        let indexer: String
    }

    var id: ID { ID(fileURL: fileURL, siteURL: siteURL, indexer: engineName) }
}

struct SearchSnapshot: Sendable {
    var status = "Running"
    var results: [SearchResult] = []
    var errorMessage: String?
}
