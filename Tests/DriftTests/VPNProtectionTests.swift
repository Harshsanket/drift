// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

struct VPNProtectionTests {
    @Test func allowanceCountsBothDirectionsAndWarnsOnce() throws {
        var usage = VPNAllowance(megabytes: 1)
        #expect(usage.record(500_000, 300_000) == 80)
        #expect(usage.record(1, 0) == nil)
        #expect(usage.record(0, 150_000) == 95)
        #expect(!usage.exhausted)
        #expect(usage.record(50_000, 0) == 100)
        #expect(usage.exhausted)
        let saved = try JSONEncoder().encode(usage)
        #expect(try JSONDecoder().decode(VPNAllowance.self, from: saved) == usage)
        usage.pauseAtLimit = false
        #expect(!usage.exhausted)
        usage.megabytes = 0
        usage.pauseAtLimit = true
        #expect(!usage.exhausted)
    }

    @Test func shortMonthsAndLeapYears() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d))!
        }
        #expect(VPNAllowance.start(day(2024, 2, 28), day: 31, calendar: calendar) == day(2024, 1, 31))
        #expect(VPNAllowance.start(day(2024, 2, 29), day: 31, calendar: calendar) == day(2024, 2, 29))
        #expect(VPNAllowance.start(day(2025, 3, 1), day: 31, calendar: calendar) == day(2025, 2, 28))
        #expect(VPNAllowance.start(day(2025, 1, 1), day: 10, calendar: calendar) == day(2024, 12, 10))
    }

    @Test func allowanceRenewsWithoutReplayingPriorWarnings() {
        let now = Date()
        var usage = VPNAllowance(megabytes: 1)
        #expect(usage.record(1_000_000, 0, now: now) == 100)
        #expect(usage.record(0, 0, now: now.addingTimeInterval(-40 * 86400)) == nil)
        #expect(usage.exhausted)
        #expect(usage.record(10, 5, now: now.addingTimeInterval(40 * 86400)) == nil)
        #expect(usage.used == 15 && !usage.exhausted && usage.warned == 0)
    }

    @Test func interfaceChangeStartsANewBaseline() {
        let old = VPNLink(name: "utun3", index: 4, incoming: .max - 4, outgoing: 88)
        let current = VPNLink(name: "utun3", index: 4, incoming: 5, outgoing: 108)
        #expect(current.delta(from: old).0 == 10)
        #expect(current.delta(from: old).1 == 20)
        let replacement = VPNLink(name: "utun3", index: 5, incoming: 1000, outgoing: 2000)
        #expect(replacement.delta(from: old).0 == 0)
        #expect(replacement.delta(from: nil).1 == 0)
    }

    @Test func systemRoutesExcludePhysicalAdapters() {
        #expect(VPNLink.read("not-an-adapter") == nil)
        if let selected = VPNLink.system() {
            #expect(SessionSettingsPayload.isVPNAdapter(selected.name))
            #expect(selected.index > 0)
        }
    }
}
