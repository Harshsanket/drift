// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Sparkle

/// Sparkle schedules checks, verifies the signed update archive, and installs it.
/// Its downloader uses a separate system network session, so Drift defers
/// signed checks while its per-app HTTP tunnel is enabled.
@MainActor
@Observable
final class UpdateService: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = UpdateService()

    enum State: Equatable {
        case idle
        case checking
        case available(version: String)
        case none
        case error(String)

        var label: String {
            switch self {
            case .idle: "Idle"
            case .checking: "Checking…"
            case .available(let version): "Available: \(version)"
            case .none: "Up to date"
            case .error(let message): "Error: \(message)"
            }
        }
    }

    private(set) var state: State = .idle

    private var updater: SPUUpdater?

    nonisolated static func feedURL(in defaults: UserDefaults = .standard) -> String? {
        let raw = AppSettings.savedUpdateFeed(in: defaults)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url.absoluteString
    }

    /// Resolve the release feed or an existing saved override.
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        Self.feedURL()
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        ["default"]
    }

    private enum CheckUnavailable: LocalizedError {
        case tunnelEnabled, invalidFeed

        var errorDescription: String? {
            switch self {
            case .tunnelEnabled: "Turn off Drift’s built-in VPN to check for signed updates."
            case .invalidFeed: "The signed update feed is unavailable."
            }
        }
    }

    private func validateCheck() throws {
        guard !TunnelService.shared.enabled else { throw CheckUnavailable.tunnelEnabled }
        guard Self.feedURL() != nil else { throw CheckUnavailable.invalidFeed }
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        try validateCheck()
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        !TunnelService.shared.enabled
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        // The tunnel can be enabled while Sparkle's update prompt is open.
        // Its downloader rejects requests without an HTTP(S) URL.
        if TunnelService.shared.enabled { request.url = nil }
    }

    // MARK: - Lifecycle

    func start() {
        guard AppSettings.shared.updateAuto, Self.feedURL() != nil else { return }
        _ = startUpdaterIfNeeded()
    }

    func automaticChecksChanged() {
        if let updater {
            updater.automaticallyChecksForUpdates = AppSettings.shared.updateAuto
        } else {
            start()
        }
    }

    private func startUpdaterIfNeeded() -> SPUUpdater? {
        if let updater { return updater }
        let host = Bundle.main
        let driver = SPUStandardUserDriver(hostBundle: host, delegate: self)
        let updater = SPUUpdater(
            hostBundle: host, applicationBundle: host, userDriver: driver, delegate: self)
        let automaticChecks = AppSettings.shared.updateAuto
        if updater.automaticallyChecksForUpdates != automaticChecks {
            updater.automaticallyChecksForUpdates = automaticChecks
        }
        do {
            try updater.start()
        } catch {
            state = .error(describe(error))
            return nil
        }
        self.updater = updater
        writeProbeLog("[update] signed checks initialized")
        return updater
    }

    /// Explicit user "Check now" gesture.
    func check() {
        do {
            try validateCheck()
        } catch {
            state = .error(describe(error))
            return
        }
        guard let updater = startUpdaterIfNeeded(), updater.canCheckForUpdates else { return }
        if !updater.sessionInProgress { state = .checking }
        updater.checkForUpdates()
    }

    // MARK: - SPUUpdaterDelegate observations

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        state = .available(version: item.displayVersionString)
        writeProbeLog("[update] found version=\(item.displayVersionString)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        UserDefaults.standard.set(item.versionString, forKey: "launch.pendingUpdateBuild")
        DriftTelemetry.shared.diagnostic("update_install_started")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        state = .none
    }

    func updater(_ updater: SPUUpdater, failedToUpdateAfterInstall error: Error) {
        DriftTelemetry.shared.diagnostic("update_install_failed")
        state = .error(describe(error))
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        DriftTelemetry.shared.diagnostic("update_download_failed")
        state = .error(describe(error))
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let error = error as NSError
        if case .none = state, error.domain == SUSparkleErrorDomain,
           error.code == SUError.noUpdateError.rawValue { return }
        state = .error(describe(error))
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
