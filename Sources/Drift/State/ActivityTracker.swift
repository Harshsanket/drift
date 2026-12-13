// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Tracks local active usage days (`yyyy-MM-dd` -> active seconds) for the
/// GitHub-style activity heatmap in Settings → About.
@MainActor
@Observable
final class ActivityTracker {
    static let shared = ActivityTracker()

    enum HeatmapRange: String, CaseIterable, Identifiable {
        case month = "Month"
        case year = "Year"
        var id: String { rawValue }
    }

    nonisolated static func weekColumnsFit(width: CGFloat, spacing: CGFloat, targetBox: CGFloat = 11) -> Int {
        guard width > 0 else { return 52 }
        return max(12, Int(floor((width + spacing) / (targetBox + spacing))))
    }

    nonisolated static func dayBoxesFit(width: CGFloat, spacing: CGFloat, targetBox: CGFloat = 16) -> Int {
        guard width > 0 else { return 30 }
        return max(14, Int(floor((width + spacing) / (targetBox + spacing))))
    }

    struct DayEntry: Identifiable, Equatable {
        let id: String
        let date: Date
        let seconds: Int

        var level: Int {
            switch seconds {
            case 0: 0
            case 1..<300: 1
            case 300..<1800: 2
            case 1800..<5400: 3
            default: 4
            }
        }
    }

    struct DownloadDayEntry: Identifiable, Equatable {
        let id: String
        let date: Date
        let bytes: Int64

        var level: Int {
            switch bytes {
            case ...0: 0
            case 1..<(100 * 1024 * 1024): 1
            case (100 * 1024 * 1024)..<(1024 * 1024 * 1024): 2
            case (1024 * 1024 * 1024)..<(10 * 1024 * 1024 * 1024): 3
            default: 4
            }
        }
    }

    private static let storageKey = "drift.dailyActivity"
    private static let downloadStorageKey = "drift.dailyDownloadBytes"
    private let defaults: UserDefaults
    private var days: [String: Int] = [:]
    private var downloadedBytesByDay: [String: Int64] = [:]
    private var lastTickDate: Date?

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            days = decoded
        }
        if let data = defaults.data(forKey: Self.downloadStorageKey),
           let decoded = try? JSONDecoder().decode([String: Int64].self, from: data) {
            downloadedBytesByDay = decoded
        }
        recordActivity(now: Date())
    }

    func recordDownloadBytes(_ delta: Int64, now: Date = Date()) {
        guard delta > 0 else { return }
        let key = Self.dayFormatter.string(from: now)
        downloadedBytesByDay[key, default: 0] += delta
        persistDownloads()
    }

    func resetDownloadHistory() {
        downloadedBytesByDay.removeAll()
        defaults.removeObject(forKey: Self.downloadStorageKey)
    }

    var totalDownloadDays: Int {
        let today = Self.dayFormatter.string(from: Date())
        return downloadedBytesByDay.count { $0.key <= today && $0.value > 0 }
    }

    func recordActivity(now: Date = Date()) {
        let key = Self.dayFormatter.string(from: now)
        let delta: Int
        if let last = lastTickDate {
            delta = max(1, min(60, Int(now.timeIntervalSince(last).rounded())))
        } else {
            delta = 1
        }
        lastTickDate = now
        days[key, default: 0] += delta
        persist()
    }

    var totalActiveDays: Int {
        let today = Self.dayFormatter.string(from: Date())
        return days.count { $0.key <= today && $0.value > 0 }
    }

    var currentStreak: Int {
        let cal = Calendar.current
        var streak = 0
        var cursor = cal.startOfDay(for: Date())
        while let secs = days[Self.dayFormatter.string(from: cursor)], secs > 0 {
            streak += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prev
        }
        return streak
    }

    /// Returns 7-day columns (Sunday..Saturday) covering the last `weekCount` weeks.
    func weeks(weekCount: Int = 26) -> [[DayEntry]] {
        let cal = Calendar(identifier: .gregorian)
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today) // 1 = Sun ... 7 = Sat
        let endOfGrid = cal.date(byAdding: .day, value: 7 - weekday, to: today) ?? today
        let totalDays = weekCount * 7
        guard let startOfGrid = cal.date(byAdding: .day, value: -(totalDays - 1), to: endOfGrid) else {
            return []
        }

        var columns: [[DayEntry]] = []
        var cursor = startOfGrid
        for _ in 0..<weekCount {
            var week: [DayEntry] = []
            for _ in 0..<7 {
                guard cursor <= today else { break }
                let key = Self.dayFormatter.string(from: cursor)
                let secs = days[key] ?? 0
                week.append(DayEntry(id: key, date: cursor, seconds: secs))
                cursor = cal.date(byAdding: .day, value: 1, to: cursor) ?? cursor
            }
            columns.append(week)
        }
        return columns
    }

    /// Returns `dayCount` consecutive day entries ending today (for Month view).
    func monthDays(dayCount: Int = 30) -> [DayEntry] {
        recentDates(count: dayCount).map { cursor in
            let key = Self.dayFormatter.string(from: cursor)
            return DayEntry(id: key, date: cursor, seconds: days[key] ?? 0)
        }
    }

    /// Returns 7-day columns (Sunday..Saturday) of downloaded bytes over `weekCount` weeks.
    func downloadWeeks(weekCount: Int = 52) -> [[DownloadDayEntry]] {
        let cal = Calendar(identifier: .gregorian)
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        let endOfGrid = cal.date(byAdding: .day, value: 7 - weekday, to: today) ?? today
        let totalDays = weekCount * 7
        guard let startOfGrid = cal.date(byAdding: .day, value: -(totalDays - 1), to: endOfGrid) else {
            return []
        }

        var columns: [[DownloadDayEntry]] = []
        var cursor = startOfGrid
        for _ in 0..<weekCount {
            var week: [DownloadDayEntry] = []
            for _ in 0..<7 {
                guard cursor <= today else { break }
                let key = Self.dayFormatter.string(from: cursor)
                let bytes = downloadedBytesByDay[key] ?? 0
                week.append(DownloadDayEntry(id: key, date: cursor, bytes: bytes))
                cursor = cal.date(byAdding: .day, value: 1, to: cursor) ?? cursor
            }
            columns.append(week)
        }
        return columns
    }

    /// Returns `dayCount` consecutive download-day entries ending today (for Month view).
    func monthDownloadDays(dayCount: Int = 30) -> [DownloadDayEntry] {
        recentDates(count: dayCount).map { cursor in
            let key = Self.dayFormatter.string(from: cursor)
            return DownloadDayEntry(id: key, date: cursor, bytes: downloadedBytesByDay[key] ?? 0)
        }
    }

    private func recentDates(count: Int) -> [Date] {
        guard count > 0 else { return [] }
        let cal = Calendar(identifier: .gregorian)
        let today = cal.startOfDay(for: Date())
        guard let start = cal.date(byAdding: .day, value: -(count - 1), to: today) else { return [today] }
        return (0..<count).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(days) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func persistDownloads() {
        if let data = try? JSONEncoder().encode(downloadedBytesByDay) {
            defaults.set(data, forKey: Self.downloadStorageKey)
        }
    }
}
