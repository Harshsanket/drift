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
        activeWindowStart(at: date, calendar: calendar) != nil
    }

    func activeWindowStart(at date: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = comps.hour, let minute = comps.minute else { return nil }
        let nowMinutes = hour * 60 + minute
        let period = max(60, min(24 * 60, intervalHours * 60))
        let duration = max(5, min(period, durationMinutes))
        let offset = ((nowMinutes - startMinutes) % period + period) % period
        guard offset < duration else { return nil }
        return calendar.date(byAdding: .minute, value: nowMinutes - offset, to: calendar.startOfDay(for: date))
    }
}

@MainActor
@Observable
final class TorrentScheduleStore {
    static let shared = TorrentScheduleStore()

    private static let storageKey = "drift.torrentSchedules"
    private let defaults: UserDefaults
    private var schedules: [String: TorrentSchedule] = [:]
    private static let windowKey = "drift.appliedTorrentWindows"
    private var appliedWindows: [String: Date]
    private var appliedStops: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appliedWindows = defaults.dictionary(forKey: Self.windowKey) as? [String: Date] ?? [:]
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: TorrentSchedule].self, from: data) {
            schedules = decoded
        }
    }

    func schedule(for id: String) -> TorrentSchedule {
        schedules[id] ?? TorrentSchedule()
    }

    func setSchedule(_ schedule: TorrentSchedule, for id: String) {
        guard schedules[id] != schedule else { return }
        appliedStops.remove(id)
        if appliedWindows.removeValue(forKey: id) != nil {
            defaults.set(appliedWindows, forKey: Self.windowKey)
        }
        if schedule.enabled {
            schedules[id] = schedule
        } else {
            schedules.removeValue(forKey: id)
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
        var windowsChanged = false
        var toStart: [String] = []
        var toStop: [String] = []
        let byID = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })

        for (id, sched) in schedules where sched.enabled {
            guard let torrent = byID[id] else { continue }
            // Remember the window before calling back into refresh(). A manual
            // stop should survive refreshes and relaunches until the next window.
            if let window = sched.activeWindowStart(at: date) {
                appliedStops.remove(id)
                guard appliedWindows[id] != window else { continue }
                appliedWindows[id] = window
                windowsChanged = true
                if torrent.status == .stopped { toStart.append(id) }
            } else if appliedStops.insert(id).inserted, torrent.status != .stopped {
                toStop.append(id)
            }
        }
        if windowsChanged { defaults.set(appliedWindows, forKey: Self.windowKey) }
        if !toStart.isEmpty { start(toStart) }
        if !toStop.isEmpty { stop(toStop) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(schedules) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
