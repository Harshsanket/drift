// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import os

protocol IOPMAssertionManaging {
    func create(name: String) -> IOPMAssertionID?
    func release(_ id: IOPMAssertionID)
}

struct SystemIOPMAssertion: IOPMAssertionManaging {
    func create(name: String) -> IOPMAssertionID? {
        var assertionID: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(255),
            name as CFString,
            &assertionID
        )
        return result == kIOReturnSuccess ? assertionID : nil
    }

    func release(_ id: IOPMAssertionID) {
        IOPMAssertionRelease(id)
    }
}

@MainActor
final class PowerManagementManager {
    static let shared = PowerManagementManager()

    private let assertion: IOPMAssertionManaging
    private let logger = Logger(subsystem: "com.harshsanket.drift", category: "power")
    private var assertionID: IOPMAssertionID?
    private var consecutiveActive = 0
    private var armed = false
    private var lastActiveObservation: Date?
    private var lastObservation: Date?
    private var watchTask: Task<Void, Never>?
    private var autoPausedIDs: [String] = []
    private var isPowerPaused = false
    private var isPowerThrottled = false

    var activeTorrentIDs: (() -> [String])?
    var pauseTorrents: (([String]) -> Void)?
    var resumeTorrents: (([String]) -> Void)?
    var setThrottle: ((Bool) -> Void)?

    static let acquireThreshold = 2
    static let inactivityRelease: TimeInterval = 30
    static let freshnessLimit: TimeInterval = 60
    static let watchInterval: TimeInterval = 5

    init(assertion: IOPMAssertionManaging = SystemIOPMAssertion()) {
        self.assertion = assertion
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.evaluatePowerAction() }
        }
    }

    var isEnabled: Bool { AppSettings.shared.preventIdleSleep }

    var isHeld: Bool { assertionID != nil }

    func cancelAutomaticResume(for ids: Set<String>) {
        autoPausedIDs.removeAll { ids.contains($0) }
    }

    func settingsChanged() {
        writeProbeLog("[power] prevention=\(isEnabled ? "on" : "off")")
        let powerActionActive = AppSettings.shared.batteryAction != .off || AppSettings.shared.lowPowerAction != .off
        if isEnabled || powerActionActive {
            startWatch()
        } else {
            watchTask?.cancel()
            watchTask = nil
        }
        if !isEnabled {
            release(reason: "disabled")
            armed = false
            consecutiveActive = 0
            lastActiveObservation = nil
            lastObservation = nil
        }
        evaluate()
        evaluatePowerAction()
    }

    func noteObservation(active: Bool, now: Date = .now) {
        lastObservation = now
        if active {
            consecutiveActive += 1
            lastActiveObservation = now
            if consecutiveActive >= Self.acquireThreshold {
                armed = true
            }
            if !isHeld {
                writeProbeLog("[power] observation active=true n=\(consecutiveActive)")
            }
        } else {
            consecutiveActive = 0
        }
        evaluate(now: now)
    }

    func evaluate(now: Date = .now) {
        guard isEnabled else { return }

        let fresh = lastObservation.map { now.timeIntervalSince($0) < Self.freshnessLimit } ?? false
        let inactiveLongEnough = lastActiveObservation.map {
            now.timeIntervalSince($0) >= Self.inactivityRelease
        } ?? true

        if isHeld {
            if !fresh || inactiveLongEnough {
                release(reason: inactiveLongEnough ? "inactive" : "stale")
                armed = false
            }
        } else if armed && fresh && !inactiveLongEnough {
            let name = "com.harshsanket.drift.idle-sleep-prevention"
            if let id = assertion.create(name: name) {
                assertionID = id
                writeProbeLog("[power] assertion created id=\(id)")
                logger.log(level: .info, "power.assertion.create id=\(id, privacy: .public)")
            } else {
                writeProbeLog("[power] assertion create FAILED")
                logger.log(level: .error, "power.assertion.create failed")
            }
        }
    }

    private func release(reason: String) {
        guard let id = assertionID else { return }
        assertionID = nil
        assertion.release(id)
        writeProbeLog("[power] assertion released (\(reason))")
        logger.log(level: .info, "power.assertion.release reason=\(reason, privacy: .public)")
    }

    private func startWatch() {
        guard watchTask == nil else { return }
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.watchInterval))
                if Task.isCancelled { return }
                self?.evaluate()
                self?.evaluatePowerAction()
            }
        }
    }

    func evaluatePowerAction() {
        let batteryMode = Self.isOnBatteryPower() ? AppSettings.shared.batteryAction : .off
        let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled ? AppSettings.shared.lowPowerAction : .off
        let effective: PowerSavingAction
        if batteryMode == .pause || lowPowerMode == .pause {
            effective = .pause
        } else if batteryMode == .throttle || lowPowerMode == .throttle {
            effective = .throttle
        } else {
            effective = .off
        }

        // Handle throttle state
        let wantsThrottle = (effective == .throttle)
        if wantsThrottle && !isPowerThrottled {
            isPowerThrottled = true
            setThrottle?(true)
            writeProbeLog("[power] auto-throttled")
        } else if !wantsThrottle && isPowerThrottled {
            isPowerThrottled = false
            setThrottle?(false)
            writeProbeLog("[power] auto-unthrottled")
        }

        // Handle pause state
        let wantsPause = (effective == .pause)
        if wantsPause && !isPowerPaused {
            let ids = activeTorrentIDs?() ?? []
            isPowerPaused = true
            if !ids.isEmpty {
                autoPausedIDs = ids
                pauseTorrents?(ids)
                writeProbeLog("[power] auto-paused \(ids.count) torrents")
            }
        } else if !wantsPause && isPowerPaused {
            isPowerPaused = false
            let toResume = autoPausedIDs
            autoPausedIDs = []
            if !toResume.isEmpty {
                resumeTorrents?(toResume)
                writeProbeLog("[power] auto-resumed \(toResume.count) torrents")
            }
        }
    }

    private static func isOnBatteryPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sourceType = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String? else {
            return false
        }
        return sourceType == kIOPSBatteryPowerValue
    }
}
