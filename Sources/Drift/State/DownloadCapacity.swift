// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum DownloadCapacity {
    static let reserve: Int64 = 64 * 1024 * 1024

    static func fits(free: Int64, requests: [Int64]) -> Bool {
        guard free >= reserve else { return false }
        var available = free - reserve
        for size in requests where size > 0 {
            guard size <= available else { return false }
            available -= size
        }
        return true
    }

    /// Resolve a volume once per destination. Use current free space, not
    /// purgeable estimates. Only count peers that are actively downloading.
    static func endangered(_ torrents: [TorrentSummary], direct: [String:Int64]) -> [String] {
        var paths: [String:[String]] = [:]
        var requirements = direct
        for item in torrents where item.status == .downloading && item.remainingBytes > 0 && !item.savePath.isEmpty {
            paths[item.savePath, default: []].append(item.id)
            // Torrent data may already be preallocated. Reserve a short write
            // horizon instead of counting the entire allocation twice.
            let horizon = min(item.remainingBytes, min(512 * 1024 * 1024, max(0, item.downloadSpeed)) * 5)
            let sum = requirements[item.savePath, default: 0].addingReportingOverflow(horizon)
            requirements[item.savePath] = sum.overflow ? .max : sum.partialValue
        }
        guard !paths.isEmpty else { return [] }
        var groups: [String:[String]] = [:]
        var capacities: [String:Int64] = [:]
        for path in requirements.keys {
            let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            guard let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeAvailableCapacityKey]),
                  let volume = values.volume, let free = values.volumeAvailableCapacity else { continue }
            groups[volume.path, default: []].append(path)
            capacities[volume.path] = Int64(free)
        }
        return groups.flatMap { volume, folders -> [String] in
            guard !fits(free: capacities[volume] ?? 0, requests: folders.compactMap { requirements[$0] }) else { return [] }
            return folders.flatMap { paths[$0] ?? [] }
        }
    }
}
