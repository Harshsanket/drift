// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// One point of the live speed graph: one per engine refresh tick.
struct SpeedSample: Identifiable, Sendable {
    let id = UUID()
    let at: Date
    let down: Int64
    let up: Int64
}

/// App-wide lifetime transfer statistics, recorded client-side (independent
/// of the embedded engine) and persisted across launches. Sources:
/// engine session counters (deltas per refresh tick) plus Booster
/// direct-download bytes.
@MainActor
@Observable
final class AppStats {
    static let shared = AppStats()

    private enum Keys {
        static let peakDownload = "drift.APPStats.peakDownloadBps"
        static let peakDownloadAt = "drift.APPStats.peakDownloadAt"
        static let peakUpload = "drift.APPStats.peakUploadBps"
        static let peakUploadAt = "drift.APPStats.peakUploadAt"
        static let received = "drift.APPStats.totalReceivedBytes"
        static let sent = "drift.APPStats.totalSentBytes"
        static let transferSeconds = "drift.APPStats.transferSeconds"
        static let firstConnected = "drift.APPStats.firstConnectedAt"
        static let boosterBytes = "drift.APPStats.boosterBytesSeen"
    }

    private(set) var peakDownloadBps: Int64
    private(set) var peakDownloadAt: Date?
    private(set) var peakUploadBps: Int64
    private(set) var peakUploadAt: Date?
    private(set) var totalReceivedBytes: Int64
    private(set) var totalSentBytes: Int64
    private(set) var transferSeconds: TimeInterval
    private(set) var firstConnectedAt: Date?
    private(set) var boosterReceivedBytes: Int64
    private(set) var sessionReceivedBytes: Int64 = 0
    private(set) var sessionSentBytes: Int64 = 0
    private(set) var sessionBoosterBytes: Int64 = 0

    /// In-memory ring buffer feeding the Statistics speed graph. Not
    /// persisted: the graph describes the current run only.
    private(set) var speedHistory: [SpeedSample] = []
    private let speedHistoryLimit = 600

    private var lastReceived: Int64?
    private var lastSent: Int64?
    private var lastTickAt: Date?
    private var lastBoosterBytes: Int64?
    private var lastSpeedSampleAt: Date?
    private var defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        peakDownloadBps = Int64(defaults.integer(forKey: Keys.peakDownload))
        peakUploadBps = Int64(defaults.integer(forKey: Keys.peakUpload))
        totalReceivedBytes = defaults.dictionaryRepresentation()[Keys.received] as? Int64 ?? 0
        totalSentBytes = defaults.dictionaryRepresentation()[Keys.sent] as? Int64 ?? 0
        transferSeconds = defaults.double(forKey: Keys.transferSeconds)
        boosterReceivedBytes = defaults.dictionaryRepresentation()[Keys.boosterBytes] as? Int64 ?? 0
        peakDownloadAt = defaults.object(forKey: Keys.peakDownloadAt) as? Date
        peakUploadAt = defaults.object(forKey: Keys.peakUploadAt) as? Date
        firstConnectedAt = defaults.object(forKey: Keys.firstConnected) as? Date
    }

    /// Called roughly every refresh tick while the engine is connected.
    /// `receivedSession`/`sentSession` are session counters that reset when
    /// the engine restarts; deltas regress safely back to zero then.
    func recordEngineTick(receivedSession: Int64, sentSession: Int64, downloadSpeed: Int64, uploadSpeed: Int64) {
        let now = Date()
        if firstConnectedAt == nil {
            firstConnectedAt = now
            defaults.set(now.timeIntervalSince1970, forKey: Keys.firstConnected)
        }
        if let last = lastReceived, receivedSession >= last {
            let delta = receivedSession - last
            totalReceivedBytes += delta
            sessionReceivedBytes += delta
            if delta > 0 { ActivityTracker.shared.recordDownloadBytes(delta, now: now) }
        }
        lastReceived = receivedSession
        if let last = lastSent, sentSession >= last {
            let delta = sentSession - last
            totalSentBytes += delta
            sessionSentBytes += delta
        }
        lastSent = sentSession
        assertPeak(speed: downloadSpeed, at: now, isDownload: true)
        assertPeak(speed: uploadSpeed, at: now, isDownload: false)
        // The live graph samples once every five seconds regardless of the
        // refresh tick cadence, so the series stays even across sync tiers.
        if lastSpeedSampleAt.map({ now.timeIntervalSince($0) >= 5 }) ?? true {
            lastSpeedSampleAt = now
            speedHistory.append(SpeedSample(at: now, down: downloadSpeed, up: uploadSpeed))
            if speedHistory.count > speedHistoryLimit {
                speedHistory.removeFirst(speedHistory.count - speedHistoryLimit)
            }
        }
        if downloadSpeed > 0 || uploadSpeed > 0 {
            if let tick = lastTickAt, now.timeIntervalSince(tick) > 0, now.timeIntervalSince(tick) < 30 {
                transferSeconds += now.timeIntervalSince(tick)
            }
            lastTickAt = now
        } else {
            lastTickAt = now
        }
        persistCore()
    }

    /// Called on Booster download poll ticks — credits aggregate growth of
    /// summed transfer counters. A drop (entry removed/restarted) just
    /// re-baselines without crediting changes.
    func recordBoosterBytes(total: Int64) {
        guard let last = lastBoosterBytes else {
            lastBoosterBytes = total
            return
        }
        if let delta = Int64(exactly: total - last), delta > 0 {
            boosterReceivedBytes += delta
            totalReceivedBytes += delta
            sessionBoosterBytes += delta
            ActivityTracker.shared.recordDownloadBytes(delta)
        }
        lastBoosterBytes = total
        persistCore()
    }

    private func assertPeak(speed: Int64, at date: Date, isDownload: Bool) {
        guard speed > 0 else { return }
        if isDownload, speed > peakDownloadBps {
            peakDownloadBps = speed
            peakDownloadAt = date
            defaults.set(speed, forKey: Keys.peakDownload)
            defaults.set(date.timeIntervalSince1970, forKey: Keys.peakDownloadAt)
        } else if !isDownload, speed > peakUploadBps {
            peakUploadBps = speed
            peakUploadAt = date
            defaults.set(speed, forKey: Keys.peakUpload)
            defaults.set(date.timeIntervalSince1970, forKey: Keys.peakUploadAt)
        }
    }

    private func persistCore() {
        defaults.set(peakDownloadBps, forKey: Keys.peakDownload)
        defaults.set(peakUploadBps, forKey: Keys.peakUpload)
        defaults.set(totalReceivedBytes, forKey: Keys.received)
        defaults.set(totalSentBytes, forKey: Keys.sent)
        defaults.set(boosterReceivedBytes, forKey: Keys.boosterBytes)
        defaults.set(transferSeconds, forKey: Keys.transferSeconds)
    }

    func resetAll() {
        peakDownloadBps = 0
        peakDownloadAt = nil
        peakUploadBps = 0
        peakUploadAt = nil
        totalReceivedBytes = 0
        totalSentBytes = 0
        transferSeconds = 0
        firstConnectedAt = nil
        boosterReceivedBytes = 0
        sessionReceivedBytes = 0
        sessionSentBytes = 0
        sessionBoosterBytes = 0
        lastReceived = nil
        lastSent = nil
        lastTickAt = nil
        lastBoosterBytes = nil
        lastSpeedSampleAt = nil
        speedHistory.removeAll()
        for key in [Keys.peakDownload, Keys.peakDownloadAt, Keys.peakUpload, Keys.peakUploadAt, Keys.received, Keys.sent, Keys.transferSeconds, Keys.firstConnected, Keys.boosterBytes] {
            defaults.removeObject(forKey: key)
        }
        ActivityTracker.shared.resetDownloadHistory()
    }
}
