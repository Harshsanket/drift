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

    struct Report: Sendable {
        var endangered = Set<String>()
        var shortfalls: [String:Int64] = [:]
    }

    static func volume(_ path: String) -> (String, Int64)? {
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        guard let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeAvailableCapacityKey]),
              let volume = values.volume, let free = values.volumeAvailableCapacity else { return nil }
        return (volume.path, max(0, Int64(free)))
    }

    private static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let result = a.addingReportingOverflow(b)
        return result.overflow ? .max : result.partialValue
    }

    /// Forecast remaining writes per volume. Only the immediate write horizon
    /// triggers a pause, since torrent files may already be preallocated.
    static func assess(_ torrents: [TorrentSummary], direct: [String:Int64],
                       resolve: (String) -> (String, Int64)? = volume) -> Report {
        var paths: [String:[String]] = [:]
        var immediate = direct
        var projected = direct
        for item in torrents where (item.status == .downloading || item.status == .stalled)
            && item.remainingBytes > 0 && !item.savePath.isEmpty {
            let path = item.savePath
            paths[path, default: []].append(item.id)
            let horizon = min(item.remainingBytes, min(512 * 1024 * 1024, max(0, item.downloadSpeed)) * 5)
            immediate[path] = sum(immediate[path] ?? 0, horizon)
            projected[path] = sum(projected[path] ?? 0, item.remainingBytes)
        }
        guard !paths.isEmpty else { return Report() }
        var groups: [String:[String]] = [:]
        var capacities: [String:Int64] = [:]
        for path in projected.keys {
            guard let (volume, free) = resolve(path) else { continue }
            groups[volume, default: []].append(path)
            capacities[volume] = min(capacities[volume] ?? .max, free)
        }
        var report = Report()
        for (volume, folders) in groups {
            let free = capacities[volume] ?? 0
            let total = folders.compactMap { projected[$0] }.reduce(reserve, sum)
            guard total > free else { continue }
            let unsafe = !fits(free: free, requests: folders.compactMap { immediate[$0] })
            for path in folders {
                for id in paths[path] ?? [] {
                    report.shortfalls[id] = total - free
                    if unsafe { report.endangered.insert(id) }
                }
            }
        }
        return report
    }
}
