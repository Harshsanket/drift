// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

struct TorrentSchedule: Codable, Hashable, Sendable {
    var enabled: Bool = false
    /// Minutes since midnight (0...1439) for the first run window of the day.
    var startMinutes: Int = 60
    /// How long the torrent stays running each window (minutes).
    var durationMinutes: Int = 120
    /// Repeat interval between run windows in hours (1, 2, 4, 6, 12, 24).
    var intervalHours: Int = 24
    /// Calendar weekday numbers (1 = Sunday ... 7 = Saturday). Empty means every day.
    var weekdays: Set<Int> = []
    /// Notify when this scheduled torrent finishes downloading.
    var notifyOnCompletion: Bool = true
    /// Earliest permitted start for a schedule without a stop time.
    var scheduledFrom: Date?

    init(
        enabled: Bool = false,
        startMinutes: Int = 60,
        durationMinutes: Int = 120,
        intervalHours: Int = 24,
        weekdays: Set<Int> = [],
        notifyOnCompletion: Bool = true,
        scheduledFrom: Date? = nil
    ) {
        self.enabled = enabled
        self.startMinutes = startMinutes
        self.durationMinutes = durationMinutes
        self.intervalHours = intervalHours
        self.weekdays = weekdays
        self.notifyOnCompletion = notifyOnCompletion
        self.scheduledFrom = scheduledFrom
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        startMinutes = min(1439, max(0, try c.decodeIfPresent(Int.self, forKey: .startMinutes) ?? 60))
        durationMinutes = min(1440, max(0, try c.decodeIfPresent(Int.self, forKey: .durationMinutes) ?? 120))
        intervalHours = try c.decodeIfPresent(Int.self, forKey: .intervalHours) ?? 24
        weekdays = (try c.decodeIfPresent(Set<Int>.self, forKey: .weekdays) ?? []).intersection(1...7)
        notifyOnCompletion = try c.decodeIfPresent(Bool.self, forKey: .notifyOnCompletion) ?? true
        scheduledFrom = try c.decodeIfPresent(Date.self, forKey: .scheduledFrom)
    }

    mutating func toggleWeekday(_ day: Int) {
        // An empty set means daily. Removing the last day must never expand a schedule.
        guard (1...7).contains(day), weekdays != [day] else { return }
        if weekdays.isEmpty { weekdays = Set(1...7) }
        if !weekdays.insert(day).inserted { weekdays.remove(day) }
        if weekdays.count == 7 { weekdays.removeAll() }
    }

    func isActive(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        activeWindowStart(at: date, calendar: calendar) != nil
    }

    func activeWindowStart(at date: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        let today = calendar.startOfDay(for: date)
        let start = min(1439, max(0, startMinutes))
        // A start-only rule remains open until the next selected start.
        if durationMinutes == 0 {
            for offset in 0...7 {
                guard let day = calendar.date(byAdding: .day, value: -offset, to: today),
                      weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: day)),
                      let candidate = calendar.date(bySettingHour: start / 60, minute: start % 60, second: 0, of: day),
                      candidate <= date else { continue }
                return candidate >= (scheduledFrom ?? .distantPast) ? candidate : nil
            }
            return nil
        }
        // Keep existing repeating windows, including those spanning midnight.
        let now = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        let period = max(1, min(24, intervalHours)) * 60
        let offset = ((now - start) % period + period) % period
        guard offset < min(period, durationMinutes),
              let day = calendar.date(byAdding: .day, value: now < offset ? -1 : 0, to: today),
              weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: day)) else { return nil }
        let minutes = (now - offset + 1440) % 1440
        guard let windowStart = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day),
              windowStart <= date else { return nil }
        return windowStart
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
    @ObservationIgnored private var reminders = [String: Date]()

    // A notification is valid for only the displayed start, even after a schedule edit.
    func consumeReminder(id: String, start: Date, now: Date = .now) -> Bool {
        guard let rule = schedules[id], start > now, start.timeIntervalSince(now) <= 61,
              rule.activeWindowStart(at: start) == start, appliedWindows[id] != start else { return false }
        appliedWindows[id] = start
        defaults.set(appliedWindows, forKey: Self.windowKey)
        return true
    }

    // Schedules have minute precision. Engine deltas may arrive many times
    // per second, and a batch of selected files shares the same rule.
    private enum Window { case inactive, active(Date) }
    @ObservationIgnored private var cachedMinute: Date?
    @ObservationIgnored private var cachedCalendar: Calendar?
    @ObservationIgnored private var windows: [TorrentSchedule:Window] = [:]

    @ObservationIgnored private var upcomingWindows: [TorrentSchedule:Window] = [:]

    private func window(for schedule: TorrentSchedule, at date: Date, calendar: Calendar) -> Window {
        let upcoming = cachedMinute.map { date.timeIntervalSince($0) >= 60 } ?? false
        if let cached = upcoming ? upcomingWindows[schedule] : windows[schedule] { return cached }
        let result = schedule.activeWindowStart(at: date, calendar: calendar).map(Window.active) ?? .inactive
        if upcoming { upcomingWindows[schedule] = result } else { windows[schedule] = result }
        return result
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appliedWindows = defaults.dictionary(forKey: Self.windowKey) as? [String: Date] ?? [:]
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: TorrentSchedule].self, from: data) {
            schedules = decoded
        }
    }

    var allSchedules: [String: TorrentSchedule] { schedules }

    func schedule(for id: String) -> TorrentSchedule {
        schedules[id] ?? TorrentSchedule()
    }

    func setSchedule(_ schedule: TorrentSchedule, for id: String) {
        guard schedules[id] != schedule, schedule.enabled || schedules[id] != nil else { return }
        reminders.removeValue(forKey: id)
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
        stop: ([String]) -> Void,
        downloads: [DirectDownload] = []
    ) {
        guard !schedules.isEmpty else { return }
        let calendar = Calendar.current
        let minute = calendar.dateInterval(of: .minute, for: date)?.start
        if cachedMinute != minute || cachedCalendar != calendar {
            windows.removeAll(keepingCapacity: true)
            upcomingWindows.removeAll(keepingCapacity: true)
            cachedMinute = minute
            cachedCalendar = calendar
        }
        var windowsChanged = false
        var toStart: [String] = []
        var toStop: [String] = []
        let byID = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })
        let direct = Dictionary(uniqueKeysWithValues: downloads.map { ("direct:" + $0.id, $0) })

        for (id, sched) in schedules where sched.enabled {
            // Once the selected files finish, seeding follows the existing policy.
            if sched.durationMinutes == 0, let torrent = byID[id],
               torrent.progress >= 1 || torrent.status == .seeding || torrent.status == .completed { continue }
            let file = direct[id]
            guard byID[id] != nil || file != nil, file?.status != .done else { continue }
            if AppSettings.shared.completionNotifications, let minute, date.timeIntervalSinceNow.magnitude < 5,
               file?.status == .paused || byID[id]?.status == .stopped {
                let upcoming = minute.addingTimeInterval(60)
                if appliedWindows[id] != upcoming, reminders[id] != upcoming,
                   case .active(let start) = window(for: sched, at: upcoming, calendar: calendar), start == upcoming {
                    reminders[id] = start
                    MacAlerts.post("Scheduled download starts in one minute", category: "drift.schedule", id: id, start: start)
                }
            }
            // Remember the window before calling back into refresh(). A manual
            // stop should survive refreshes and relaunches until the next window.
            if case .active(let window) = window(for: sched, at: date, calendar: calendar) {
                appliedStops.remove(id)
                guard appliedWindows[id] != window else { continue }
                appliedWindows[id] = window
                windowsChanged = true
                if let file {
                    file.start()
                } else if byID[id]?.status == .stopped {
                    toStart.append(id)
                }
            } else if appliedStops.insert(id).inserted {
                if let file {
                    PowerManagementManager.shared.cancelFile(file.id)
                    if file.status == .idle || file.status == .running || file.status == .probing { file.pause() }
                } else {
                    PowerManagementManager.shared.cancelAutomaticResume(for: [id])
                    if byID[id]?.status != .stopped { toStop.append(id) }
                }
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

extension TorrentSchedule {
    func nextStart(after now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        let today = calendar.startOfDay(for: max(now, scheduledFrom ?? now))
        let period = min(24, max(1, intervalHours)) * 60
        for offset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: day)) else { continue }
            for minute in stride(from: startMinutes % period, to: 1440, by: period) {
                if let start = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day),
                   start > now, start >= (scheduledFrom ?? .distantPast) { return start }
            }
        }
        return nil
    }

    func status(at now: Date, paused: Bool, calendar: Calendar = .current) -> String? {
        if paused, let next = nextStart(after: now, calendar: calendar) {
            let minutes = max(1, Int(ceil(next.timeIntervalSince(now) / 60)))
            return minutes < 60 ? "In \(minutes)m" : "In \(minutes / 60)h \(minutes % 60)m"
        }
        guard !paused, durationMinutes > 0, let start = activeWindowStart(at: now, calendar: calendar),
              let end = calendar.date(bySettingHour: ((startMinutes + durationMinutes) % 1440) / 60,
                                      minute: (startMinutes + durationMinutes) % 60, second: 0,
                                      of: calendar.date(byAdding: .day, value: (startMinutes + durationMinutes) / 1440,
                                                        to: start) ?? start) else { return nil }
        return (calendar.isDate(end, inSameDayAs: now) ? "Until " : "Tomorrow ") + end.formatted(date: .omitted, time: .shortened)
    }
}
