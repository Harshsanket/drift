// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AppKit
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

    private let closedLid: any ClosedLidProtecting
    private let assertion: IOPMAssertionManaging
    private let logger = Logger(subsystem: "com.harshsanket.drift", category: "power")
    private var assertionID: IOPMAssertionID?
    private var consecutiveActive = 0
    private var armed = false
    private var lastActiveObservation: Date?
    private var lastObservation: Date?
    private var watchTask: Task<Void, Never>?
    private var autoPausedIDs: [String] = []
    private(set) var isPowerPaused = false
    private(set) var isPowerThrottled = false

    var directDownloads: (() -> [DirectDownload])?
    private var autoPausedFiles = Set<String>()
    private var previousActive = Set<String>()
    private var nextSlot = ContinuousClock.now

    func deferFile(_ id: String) -> Bool {
        guard isPowerPaused else { return false }
        autoPausedFiles.insert(id)
        return true
    }

    func cancelFile(_ id: String) { autoPausedFiles.remove(id) }

    var httpLimit: () -> Int64 = { SpeedSettings.shared.activeLimits?.download ?? 0 }
    // Share one Alt Speed budget across concurrent HTTP requests.
    func paceHTTP(bytes: Int64) async throws {
        guard isPowerThrottled else { return }
        let rate = httpLimit()
        guard rate > 0 else { return }
        while isPowerThrottled && ContinuousClock.now < nextSlot {
            try await Task.sleep(until: min(nextSlot, ContinuousClock.now.advanced(by: .milliseconds(250))), clock: .continuous)
        }
        try Task.checkCancellation()
        if isPowerThrottled { nextSlot = ContinuousClock.now.advanced(by: .seconds(Double(bytes) / Double(rate))) }
    }

    var transferActivity: (() -> Bool)?

    var activeTorrentIDs: (() -> [String])?
    var pauseTorrents: (([String]) -> Void)?
    var resumeTorrents: (([String]) -> Void)?
    var setThrottle: ((Bool) -> Void)?

    static let acquireThreshold = 2
    static let inactivityRelease: TimeInterval = 30
    static let freshnessLimit: TimeInterval = 60
    static let watchInterval: TimeInterval = 5

    init(assertion: IOPMAssertionManaging = SystemIOPMAssertion(), closedLid: any ClosedLidProtecting = ClosedLidController.shared) {
        self.assertion = assertion
        self.closedLid = closedLid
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
        if isEnabled || powerActionActive || SpeedSettings.shared.focus == .pause {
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
        synchronizeActivity()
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
                closedLid.setActive(true)
                writeProbeLog("[power] assertion created id=\(id)")
                logger.log(level: .info, "power.assertion.create id=\(id, privacy: .public)")
            } else {
                writeProbeLog("[power] assertion create FAILED")
                logger.log(level: .error, "power.assertion.create failed")
            }
        }
    }

    /// Refresh from live transfer state even when the main window is closed.
    func synchronizeActivity(now: Date = .now) {
        guard let transferActivity else { evaluate(now: now); return }
        guard isEnabled else { release(reason: "disabled"); return }
        if transferActivity() {
            let held = isHeld
            consecutiveActive = Self.acquireThreshold
            armed = true
            noteObservation(active: true, now: now)
            if held && isHeld { closedLid.setActive(true) }
        } else {
            release(reason: "no active transfers")
            armed = false
            consecutiveActive = 0
            lastActiveObservation = nil
        }
    }

    func shutdown() {
        watchTask?.cancel()
        watchTask = nil
        release(reason: "quit")
    }

    private func release(reason: String) {
        closedLid.setActive(false)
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
                self?.synchronizeActivity()
                self?.evaluatePowerAction()
            }
        }
    }

    func evaluatePowerAction() {
        let battery = AppSettings.shared.batteryAction
        let batteryMode = battery != .off && Self.isOnBatteryPower() ? battery : .off
        let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled ? AppSettings.shared.lowPowerAction : .off
        applyPowerAction(batteryMode: batteryMode, lowPowerMode: lowPowerMode)
    }

    func applyPowerAction(batteryMode: PowerSavingAction, lowPowerMode: PowerSavingAction, focusPause: Bool = SpeedSettings.shared.focus == .pause) {
        let effective: PowerSavingAction
        if batteryMode == .pause || lowPowerMode == .pause || focusPause {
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
            nextSlot = .now
            isPowerThrottled = false
            setThrottle?(false)
            writeProbeLog("[power] auto-unthrottled")
        }

        // Handle pause state
        let wantsPause = (effective == .pause)
        if wantsPause {
            isPowerPaused = true
            let active = Set(activeTorrentIDs?() ?? [])
            let newlyActive = active.subtracting(previousActive)
            previousActive = active
            if !newlyActive.isEmpty {
                autoPausedIDs.append(contentsOf: newlyActive.subtracting(autoPausedIDs))
                pauseTorrents?(Array(newlyActive))
            }
            for file in directDownloads?() ?? [] where file.status == .running || file.status == .probing {
                autoPausedFiles.insert(file.id)
                file.pause(forPower: true)
            }
        } else if isPowerPaused {
            isPowerPaused = false
            previousActive.removeAll()
            let toResume = autoPausedIDs
            autoPausedIDs = []
            if !toResume.isEmpty { resumeTorrents?(toResume) }
            let files = autoPausedFiles
            autoPausedFiles.removeAll()
            for file in directDownloads?() ?? [] where files.contains(file.id) && file.status == .paused {
                file.resumeAfterPowerPause()
            }
        }
    }

    private static func isOnBatteryPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sourceType = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else {
            return false
        }
        return sourceType == kIOPSBatteryPowerValue
    }
}

enum PowerProfile: String, CaseIterable {
    case performance = "Full speed"
    case balanced = "Balanced"
    case saver = "Save battery"
    case custom = "Custom"
    var actions: (PowerSavingAction, PowerSavingAction)? {
        switch self {
        case .performance: (.off, .off)
        case .balanced: (.throttle, .pause)
        case .saver: (.pause, .pause)
        case .custom: nil
        }
    }
    static func current(_ battery: PowerSavingAction, _ low: PowerSavingAction) -> Self {
        allCases.first { $0.actions?.0 == battery && $0.actions?.1 == low } ?? .custom
    }
}
