// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

struct TorrentSchedule: Codable, Equatable, Sendable {
    var enabled: Bool = false
    /// Minutes since midnight (0...1439) for the first run window of the day.
    var startMinutes: Int = 60
    /// How long the torrent stays running each window (minutes).
    var durationMinutes: Int = 120
    /// Repeat interval between run windows in hours (1, 2, 4, 6, 12, 24).
    var intervalHours: Int = 24

    func isActive(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = comps.hour, let minute = comps.minute else { return false }
        let nowMinutes = hour * 60 + minute
        let period = max(60, min(24 * 60, intervalHours * 60))
        let duration = max(5, min(period, durationMinutes))
        let offset = ((nowMinutes - startMinutes) % period + period) % period
        return offset < duration
    }
}

@MainActor
@Observable
final class TorrentScheduleStore {
    static let shared = TorrentScheduleStore()

    private static let storageKey = "drift.torrentSchedules"
    private let defaults: UserDefaults
    private var schedules: [String: TorrentSchedule] = [:]
    private var lastAppliedState: [String: Bool] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: TorrentSchedule].self, from: data) {
            schedules = decoded
        }
    }

    func schedule(for id: String) -> TorrentSchedule {
        schedules[id] ?? TorrentSchedule()
    }

    func setSchedule(_ schedule: TorrentSchedule, for id: String) {
        if schedule.enabled {
            schedules[id] = schedule
        } else {
            schedules.removeValue(forKey: id)
            lastAppliedState.removeValue(forKey: id)
        }
        persist()
    }

    func evaluate(
        torrents: [TorrentSummary],
        at date: Date = Date(),
        start: ([String]) -> Void,
        stop: ([String]) -> Void
    ) {
        guard !schedules.isEmpty else { return }
        var toStart: [String] = []
        var toStop: [String] = []
        let byID = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })

        for (id, sched) in schedules where sched.enabled {
            guard let torrent = byID[id] else { continue }
            let shouldRun = sched.isActive(at: date)
            let prev = lastAppliedState[id]
            let isStopped = torrent.status == .stopped
            if prev != shouldRun || (shouldRun && isStopped) || (!shouldRun && !isStopped) {
                lastAppliedState[id] = shouldRun
                if shouldRun && isStopped {
                    toStart.append(id)
                } else if !shouldRun && !isStopped {
                    toStop.append(id)
                }
            }
        }
        if !toStart.isEmpty { start(toStart) }
        if !toStop.isEmpty { stop(toStop) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(schedules) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
