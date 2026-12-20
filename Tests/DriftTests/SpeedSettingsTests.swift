// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

@MainActor
struct SpeedSettingsTests {
    @Test func retainsBothProfilesAndActiveModeAcrossLaunches() throws {
        let suite = "drift.speed-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let speed = SpeedSettings(defaults: defaults)
        #expect(!speed.loaded)

        let legacy = SpeedSettings.Limits(download: 120_345, upload: 32_768)
        speed.migrate(standard: legacy)
        #expect(speed.activeLimits == legacy)

        speed.alternativeDownloadLimit = 80
        speed.alternativeUploadLimit = 20
        speed.toggleAlternative()
        #expect(speed.activeLimits == SpeedSettings.Limits(downloadKiB: 1024, uploadKiB: 256))

        speed.saveEdits()
        let reopened = SpeedSettings(defaults: defaults)
        #expect(reopened.alternativeEnabled)
        #expect(reopened.activeLimits == SpeedSettings.Limits(downloadKiB: 80, uploadKiB: 20))
        reopened.toggleAlternative()
        #expect(reopened.activeLimits == legacy)
    }

    @Test func clampsBothLimitsBeforeConvertingToEngineUnits() {
        let limits = SpeedSettings.Limits(downloadKiB: Int64.max, uploadKiB: -1)
        #expect(limits.download == Int64(Int32.max) / 1024 * 1024)
        #expect(limits.upload == 0)
    }
}
