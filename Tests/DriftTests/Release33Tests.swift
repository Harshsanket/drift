import Foundation
import CryptoKit
import Testing
@testable import Drift

@Suite struct Release33Tests {
    @Test func diskReserveIncludesConcurrentWrites() {
        #expect(DownloadCapacity.fits(free: DownloadCapacity.reserve + 100, requests: [50, 50]))
        #expect(!DownloadCapacity.fits(free: DownloadCapacity.reserve + 99, requests: [50, 50]))
        #expect(!DownloadCapacity.fits(free: Int64.max, requests: [100, Int64.max]))
    }

    @Test func adaptiveAndFixedBudgets() {
        var auto = StreamBudget(maximum: 8, automatic: true)
        #expect(auto.available == 2)
        for _ in 0..<100 { auto.update(backPressure: false) }
        #expect(auto.available == 8)
        auto.update(backPressure: true)
        #expect(auto.available == 4)
        for _ in 0..<100 { auto.update(backPressure: true) }
        #expect(auto.available == 1)
        var fixed = StreamBudget(maximum: 4, automatic: false)
        fixed.update(backPressure: true)
        #expect(fixed.available == 4)
    }

    @MainActor @Test func selectedRoutesNeverExpand() throws {
        let both: Set<String> = ["en0","en4"]
        #expect(try BoosterRoutes.eligible(selection: both, binding: [], active: both) == ["en0","en4"])
        #expect(try BoosterRoutes.eligible(selection: both, binding: ["en4"], active: both) == ["en4"])
        #expect(try BoosterRoutes.eligible(selection: both, binding: [], active: ["en4"]) == ["en4"])
        #expect(try BoosterRoutes.eligible(selection: [], binding: [], active: both).isEmpty)
        #expect(throws: DownloadError.self) { try BoosterRoutes.eligible(selection: ["en0"], binding: ["en4"], active: both) }
        #expect(throws: DownloadError.self) { try BoosterRoutes.eligible(selection: both, binding: [], active: []) }
    }

    @Test func hashesOriginalInfoBytes() throws {
        let info = "d4:name4:test6:lengthi1ee"
        let expected = Insecure.SHA1.hash(data: Data(info.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(try Bencode.infoHash(Data("d8:announce1:x4:info\(info)e".utf8)) == expected)
        #expect(throws: Error.self) { try Bencode.infoHash(Data("d4:infod99999:".utf8)) }
    }

    @Test func scheduledStatusRollsOver() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let monday = Date(timeIntervalSince1970: 1704067200)
        let rule = TorrentSchedule(enabled: true, startMinutes: 1380, durationMinutes: 120, weekdays: [2])
        #expect(rule.status(at: monday.addingTimeInterval(22 * 3600), paused: true, calendar: utc) == "In 1h 0m")
        #expect(rule.status(at: monday.addingTimeInterval(23 * 3600), paused: false, calendar: utc)?.hasPrefix("Tomorrow") == true)
        #expect(rule.nextStart(after: monday.addingTimeInterval(24 * 3600), calendar: utc) == monday.addingTimeInterval((7 * 24 + 23) * 3600))
    }
}
