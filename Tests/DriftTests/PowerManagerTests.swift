import Foundation
import IOKit.pwr_mgt
import Testing
@testable import Drift

private final class MockAssertion: IOPMAssertionManaging, @unchecked Sendable {
    private(set) var created: [String] = []
    private(set) var released: [IOPMAssertionID] = []
    private var nextID: IOPMAssertionID = 1

    func create(name: String) -> IOPMAssertionID? {
        created.append(name)
        defer { nextID += 1 }
        return nextID
    }

    func release(_ id: IOPMAssertionID) {
        released.append(id)
    }
}

@MainActor
private final class MockLidProtection: ClosedLidProtecting {
    var active = false
    var activations = 0
    func setActive(_ active: Bool) { self.active = active; if active { activations += 1 } }
}

@MainActor
@Suite("PowerManagementManager", .serialized)
struct PowerManagerTests {
    /// Saves and restores the shared setting around a test body (the
    /// manager reads `AppSettings.shared.preventIdleSleep` directly).
    @MainActor
    private func withPrevention(
        _ enabled: Bool,
        _ body: (PowerManagementManager, MockAssertion) -> Void
    ) {
        let saved = AppSettings.shared.preventIdleSleep
        defer { AppSettings.shared.preventIdleSleep = saved }
        AppSettings.shared.preventIdleSleep = enabled
        let mock = MockAssertion()
        let manager = PowerManagementManager(assertion: mock, closedLid: MockLidProtection())
        manager.settingsChanged()
        body(manager, mock)
        AppSettings.shared.preventIdleSleep = saved
        manager.settingsChanged()
    }

    @Test func liveActivityAcquiresImmediatelyAndReleasesOnStop() {
        withPrevention(true) { manager, mock in
            var active = true
            manager.transferActivity = { active }
            manager.synchronizeActivity()
            #expect(manager.isHeld)
            manager.synchronizeActivity()
            #expect(mock.created.count == 1)
            active = false
            manager.synchronizeActivity()
            #expect(!manager.isHeld)
            #expect(mock.released == [1])
            active = true
            manager.synchronizeActivity()
            #expect(manager.isHeld)
            manager.shutdown()
            #expect(!manager.isHeld)
            #expect(mock.released == [1, 2])
        }
    }

    @Test func liveActivityCannotOverrideDisabledSetting() {
        withPrevention(false) { manager, mock in
            manager.transferActivity = { true }
            manager.synchronizeActivity()
            #expect(!manager.isHeld)
            #expect(mock.created.isEmpty)
        }
    }

    @Test func directDownloadProbeAndPauseUpdateLiveActivity() {
        withPrevention(true) { manager, mock in
            // Exercise the power assertion independently of a persisted VPN hold.
            // The loopback fixture is paused before yielding the main actor.
            let blocked = TunnelProxy.isBlocked
            let device = TunnelProxy.systemInterface
            defer { TunnelProxy.updateGate(blocked: blocked, system: device) }
            TunnelProxy.updateGate(blocked: false, system: device)
            let download = DirectDownload(url: URL(string: "http://127.0.0.1:1/fixture")!, destination: NSTemporaryDirectory(), streams: 1, allowCellular: false, slowModeMbps: nil)
            manager.transferActivity = { download.status == .probing || download.status == .running }
            manager.synchronizeActivity()
            #expect(!manager.isHeld)
            download.start()
            manager.synchronizeActivity()
            #expect(manager.isHeld)
            download.pause()
            manager.synchronizeActivity()
            #expect(!manager.isHeld)
            #expect(mock.created.count == 1)
        }
    }

    @Test func systemAssertionLifecycle() {
        let saved = AppSettings.shared.preventIdleSleep
        defer { AppSettings.shared.preventIdleSleep = saved }
        AppSettings.shared.preventIdleSleep = true
        let manager = PowerManagementManager(closedLid: MockLidProtection())
        manager.transferActivity = { true }
        manager.synchronizeActivity()
        #expect(manager.isHeld)
        manager.shutdown()
        #expect(!manager.isHeld)
    }

    @Test func lidProtectionFollowsTransferAndSettingLifecycle() {
        let saved = AppSettings.shared.preventIdleSleep
        defer { AppSettings.shared.preventIdleSleep = saved }
        let lid = MockLidProtection()
        let manager = PowerManagementManager(assertion: MockAssertion(), closedLid: lid)
        var active = true
        manager.transferActivity = { active }
        AppSettings.shared.preventIdleSleep = true
        manager.settingsChanged()
        #expect(lid.active)
        active = false
        manager.synchronizeActivity()
        #expect(!lid.active)
        active = true
        manager.synchronizeActivity()
        #expect(lid.active)
        AppSettings.shared.preventIdleSleep = false
        manager.settingsChanged()
        #expect(!lid.active)
        AppSettings.shared.preventIdleSleep = true
        manager.settingsChanged()
        #expect(lid.active)
        manager.shutdown()
        #expect(!lid.active)
    }

    @Test func restoringSavedDownloadDoesNotReenterActivityProvider() {
        let manager = PowerManagementManager.shared
        let previous = manager.transferActivity
        defer { manager.transferActivity = previous }
        var calls = 0
        manager.transferActivity = { calls += 1; return false }
        let saved = DownloadSidecar(id: UUID().uuidString, url: URL(string: "https://example.org/file")!, destination: NSTemporaryDirectory(), fileName: "file", etag: nil, total: 100, chunks: [], streams: 1, allowCellular: false, slowModeMbps: 0)
        let download = DirectDownload(sidecar: saved)
        #expect(download.status == .paused)
        #expect(calls == 0)
    }

    @Test func neverAcquiresWhileDisabled() {
        withPrevention(false) { manager, mock in
            let t = Date(timeIntervalSince1970: 1_700_000_000)
            manager.noteObservation(active: true, now: t)
            manager.noteObservation(active: true, now: t.addingTimeInterval(1))
            #expect(!manager.isHeld)
            #expect(mock.created.isEmpty)
        }
    }

    @Test func acquireHysteresisAndSingleAssertion() {
        withPrevention(true) { manager, mock in
            let t = Date(timeIntervalSince1970: 1_700_000_000)
            manager.noteObservation(active: true, now: t)
            #expect(!manager.isHeld)
            manager.noteObservation(active: true, now: t.addingTimeInterval(1))
            #expect(manager.isHeld)
            #expect(mock.created.count == 1)
            #expect(mock.created.first == "com.harshsanket.drift.idle-sleep-prevention")
            for i in 2...5 {
                manager.noteObservation(
                    active: true, now: t.addingTimeInterval(Double(i))
                )
            }
            #expect(mock.created.count == 1)
            #expect(mock.released.isEmpty)
        }
    }

    @Test func inactiveObservationResetsAcquireProgress() {
        withPrevention(true) { manager, mock in
            let t = Date(timeIntervalSince1970: 1_700_000_000)
            manager.noteObservation(active: true, now: t)
            manager.noteObservation(active: false, now: t.addingTimeInterval(1))
            manager.noteObservation(active: true, now: t.addingTimeInterval(2))
            #expect(!manager.isHeld)
            manager.noteObservation(active: true, now: t.addingTimeInterval(3))
            #expect(manager.isHeld)
        }
    }

    @Test func inactivityReleaseThenNoReacquireWithoutActivity() {
        withPrevention(true) { manager, mock in
            let t = Date(timeIntervalSince1970: 1_700_000_000)
            manager.noteObservation(active: true, now: t)
            manager.noteObservation(active: true, now: t.addingTimeInterval(1))
            #expect(manager.isHeld)
            manager.evaluate(now: t.addingTimeInterval(32))
            #expect(!manager.isHeld)
            #expect(mock.released == [1])
            manager.evaluate(now: t.addingTimeInterval(40))
            #expect(mock.created.count == 1)
            #expect(!manager.isHeld)
        }
    }

    @Test func staleDataReleasesAssertion() {
        withPrevention(true) { manager, mock in
            let t = Date(timeIntervalSince1970: 1_700_000_000)
            manager.noteObservation(active: true, now: t)
            manager.noteObservation(active: true, now: t.addingTimeInterval(1))
            #expect(manager.isHeld)
            manager.evaluate(now: t.addingTimeInterval(100))
            #expect(!manager.isHeld)
            #expect(mock.released == [1])
        }
    }

    @Test func immediateReleaseOnDisable() {
        let saved = AppSettings.shared.preventIdleSleep
        defer {
            AppSettings.shared.preventIdleSleep = saved
        }
        AppSettings.shared.preventIdleSleep = true
        let mock = MockAssertion()
        let manager = PowerManagementManager(assertion: mock, closedLid: MockLidProtection())
        manager.settingsChanged()
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        manager.noteObservation(active: true, now: t)
        manager.noteObservation(active: true, now: t.addingTimeInterval(1))
        #expect(manager.isHeld)
        AppSettings.shared.preventIdleSleep = false
        manager.settingsChanged()
        #expect(!manager.isHeld)
        #expect(mock.released == [1])
    }

    @Test func combinedPowerRulesAndLateStarts() {
        let manager = PowerManagementManager(assertion: MockAssertion(), closedLid: MockLidProtection())
        var active = ["a"]
        var stopped = [String]()
        var resumed = [String]()
        var throttle = [Bool]()
        manager.activeTorrentIDs = { active }
        manager.pauseTorrents = { stopped += $0 }
        manager.resumeTorrents = { resumed += $0 }
        manager.setThrottle = { throttle.append($0) }
        manager.applyPowerAction(batteryMode: .throttle, lowPowerMode: .off)
        manager.applyPowerAction(batteryMode: .throttle, lowPowerMode: .pause)
        active = ["b"]
        manager.applyPowerAction(batteryMode: .pause, lowPowerMode: .throttle)
        manager.cancelAutomaticResume(for: ["a"])
        manager.applyPowerAction(batteryMode: .off, lowPowerMode: .throttle)
        manager.applyPowerAction(batteryMode: .off, lowPowerMode: .off)
        #expect(stopped == ["a", "b"])
        #expect(resumed == ["b"])
        #expect(throttle == [true, false, true, false])
    }

    @Test func temporaryPowerLimitsPreserveSelection() {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let speed = SpeedSettings(defaults: defaults)
        speed.migrate(standard: .init(download: 0, upload: 0))
        speed.powerThrottled = true
        #expect(speed.activeLimits?.download == Int64(1048576))
        #expect(!speed.alternativeEnabled)
        speed.setAlternativeEnabled(true)
        speed.powerThrottled = false
        #expect(speed.alternativeEnabled)
        #expect(speed.activeLimits?.upload == Int64(262144))
    }
}
