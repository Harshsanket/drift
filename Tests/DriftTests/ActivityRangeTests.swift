// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

@Test @MainActor func activityEndsToday() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let tracker = ActivityTracker(defaults: defaults)
    let today = Calendar.current.startOfDay(for: Date())
    let tomorrow = try #require(Calendar.current.date(byAdding: .day, value: 1, to: today))
    for date in [today, tomorrow] {
        tracker.recordActivity(now: date)
        tracker.recordDownloadBytes(100, now: date)
    }
    #expect(tracker.totalActiveDays == 1)
    #expect(tracker.totalDownloadDays == 1)
    #expect(tracker.weeks().last?.last?.date == today)
    #expect(tracker.downloadWeeks().last?.last?.date == today)
}
