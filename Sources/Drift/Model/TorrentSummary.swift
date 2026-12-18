// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct TorrentSummary: Identifiable, Equatable {
    let id: String
    var name: String
    var status: TorrentStatus
    var progress: Double
    var size: Int64
    var downloadSpeed: Int64
    var uploadSpeed: Int64
    var eta: TimeInterval?
    /// Total time the torrent has been active, mirroring qBittorrent's `time_active`.
    var timeActive: TimeInterval = 0
    var category: String?
    var tags: [String]

    /// Population parity with qBittorrent's torrent list columns.
    var ratio: Double = 0
    var seeds: Int = 0
    var peers: Int = 0
    var availability: Double = -1
    var downloaded: Int64 = 0
    var completedBytes: Int64 = 0
    var remainingBytes: Int64 = 0
    var uploaded: Int64 = 0
    var savePath: String = ""
    var addedOn: TimeInterval = 0
    var sequential: Bool = false
    var firstLastPiecePriority: Bool = false
    var superSeeding: Bool = false
    var autoManaged: Bool = true
    var downloadLimit: Int = 0
    var uploadLimit: Int = 0

    var primaryExtension = ""
    var trackerHost = ""
    var driveMissing = false
    var seedPolicy = 0
    var completedOn: TimeInterval = 0

    mutating func includeBoostRate(_ rate: Int64) {
        guard rate > 0, status == .stalled || status == .downloading else { return }
        downloadSpeed += rate
        status = .downloading
        eta = remainingBytes > 0 ? Double(remainingBytes) / Double(downloadSpeed) : nil
    }

    var etaText: String {
        switch status {
        case .downloading, .stalled: DesignSystem.Format.eta(eta)
        default: "—"
        }
    }

    var etaSortKey: TimeInterval { eta ?? .infinity }
    var categorySortKey: String { category ?? "" }
    var tagsSortKey: String { tags.joined(separator: ", ") }
}

enum TorrentStatus: String, CaseIterable, Hashable, Comparable {
    case downloading
    case seeding
    case completed
    case stopped
    case stalled
    case checking
    case moving
    case queued
    case error

    var label: String {
        switch self {
        case .downloading: "Downloading"
        case .seeding: "Seeding"
        case .completed: "Completed"
        case .stopped: "Stopped"
        case .stalled: "Stalled"
        case .checking: "Checking"
        case .moving: "Moving"
        case .queued: "Queued"
        case .error: "Error"
        }
    }

    var systemImage: String {
        switch self {
        case .downloading: "arrow.down.circle.fill"
        case .seeding: "arrow.up.circle.fill"
        case .completed: "checkmark.circle.fill"
        case .stopped: "pause.circle.fill"
        case .stalled: "hourglass"
        case .checking: "arrow.triangle.2.circlepath"
        case .moving: "folder"
        case .queued: "pause.circle"
        case .error: "exclamationmark.octagon.fill"
        }
    }

    var isDone: Bool {
        switch self {
        case .seeding, .completed, .stopped: true
        case .downloading, .stalled, .checking, .moving, .queued, .error: false
        }
    }

    var tint: Color {        switch self {
        case .downloading: DesignSystem.Palette.downloading
        case .seeding: DesignSystem.Palette.seeding
        case .completed: DesignSystem.Palette.completed
        case .stopped: DesignSystem.Palette.stopped
        case .stalled: DesignSystem.Palette.stalled
        case .checking: DesignSystem.Palette.checking
        case .moving: DesignSystem.Palette.moving
        case .queued: DesignSystem.Palette.queued
        case .error: DesignSystem.Palette.error
        }
    }

    static func < (lhs: TorrentStatus, rhs: TorrentStatus) -> Bool {
        guard let l = allCases.firstIndex(of: lhs),
              let r = allCases.firstIndex(of: rhs)
        else { return false }
        return l < r
    }
}
