// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

@Suite @MainActor struct DownloadSchedulerTests {
    private let monday = Date(timeIntervalSince1970: 1704067200) // 2024-01-01 UTC
    private var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        return cal
    }

    @Test func overnightUsesStartWeekday() {
        let rule = TorrentSchedule(enabled: true, startMinutes: 1380, durationMinutes: 120, weekdays: [2])
        func active(_ minute: Int) -> Bool {
            rule.isActive(at: monday.addingTimeInterval(Double(minute * 60)), calendar: utc)
        }
        #expect(!active(1379))
        #expect(active(1380))
        #expect(active(1499))
        #expect(!active(1500))
        #expect(!active(1380 + 1440))
    }

    @Test func startOnlyWaitsForNextSelectedDayAndPersists() throws {
        let rule = TorrentSchedule(enabled: true, startMinutes: 60, durationMinutes: 0, weekdays: [2], scheduledFrom: monday)
        let restored = try JSONDecoder().decode(TorrentSchedule.self, from: JSONEncoder().encode(rule))
        #expect(!restored.isActive(at: monday, calendar: utc))
        let first = monday.addingTimeInterval(3600)
        #expect(restored.activeWindowStart(at: first, calendar: utc) == first)
        #expect(restored.activeWindowStart(at: first.addingTimeInterval(6 * 86400), calendar: utc) == first)
        let next = first.addingTimeInterval(7 * 86400)
        #expect(restored.activeWindowStart(at: next, calendar: utc) == next)
    }

    @Test func deferredBrowserHandoffIsRejected() throws {
        let url = try #require(URL(string: "drift://add?url=https%3A%2F%2Fexample.org%2Fa"))
        #expect(ContentView.handoff(for: url) == nil)
        #expect(ContentView.handoff(for: URL(string: "https://example.org/a")!) != nil)
    }

    @Test func fixedStreamsReachDownloader() throws {
        let url = try #require(URL(string: "https://example.org/download"))
        for count in [1, 2, 4, 8] {
            let download = DirectDownload(url: url, destination: "/tmp/test", streams: count, allowCellular: false, slowModeMbps: nil)
            #expect(download.agentCount == count)
            #expect(DirectDownload.plan(total: 1024, streams: count).count == count)
        }
    }
}

@Test func lastWeekdayDoesNotBecomeDaily() {
    var draft = TorrentSchedule(enabled: true, weekdays: [2])
    draft.toggleWeekday(2)
    #expect(draft.weekdays == [2])
    draft.toggleWeekday(3)
    draft.toggleWeekday(2)
    #expect(draft.weekdays == [3])
    draft.weekdays = []
    draft.toggleWeekday(7)
    #expect(draft.weekdays == Set(1...6))
    draft.toggleWeekday(7)
    #expect(draft.weekdays.isEmpty)
}
