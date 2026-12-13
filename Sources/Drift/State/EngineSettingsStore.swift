// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Persists and synchronizes qBittorrent / libtorrent session settings with
/// the embedded `drift-engine` process.
@MainActor
@Observable
final class EngineSettingsStore {
    static let shared = EngineSettingsStore()

    private static let storageKey = "drift.engineSessionSettings"
    private let defaults: UserDefaults

    var draft = SessionSettingsPayload()
    private(set) var applied = SessionSettingsPayload()
    private(set) var loadedFromEngine = false
    var saving = false
    var errorMessage: String?
    var statusMessage: String?

    var hasPendingChanges: Bool {
        draft != applied
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(SessionSettingsPayload.self, from: data) {
            draft = saved
            applied = saved
        }
    }

    func synchronize(with engine: any TorrentEngine) async {
        // If user already has saved preferences locally, push them to the engine;
        // otherwise pull the engine's defaults on first launch.
        if defaults.data(forKey: Self.storageKey) != nil {
            var payload = applied
            payload.savePath = AppSettings.shared.defaultSavePath
            if TunnelService.shared.enabled {
                payload.enableUPnP = false
                payload.enableNATPMP = false
            }
            do {
                let updated = try await engine.updateSessionSettings(payload)
                applyResolved(updated, persist: true)
                loadedFromEngine = true
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            do {
                var current = try await engine.sessionSettings()
                current.savePath = AppSettings.shared.defaultSavePath
                applyResolved(current, persist: true)
                loadedFromEngine = true
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func apply(to engine: (any TorrentEngine)?) async {
        saving = true
        errorMessage = nil
        statusMessage = nil
        defer { saving = false }

        var payload = draft
        payload.savePath = AppSettings.shared.defaultSavePath
        if TunnelService.shared.enabled && (payload.enableUPnP || payload.enableNATPMP) {
            payload.enableUPnP = false
            payload.enableNATPMP = false
            draft.enableUPnP = false
            draft.enableNATPMP = false
        }

        if let engine {
            do {
                let updated = try await engine.updateSessionSettings(payload)
                applyResolved(updated, persist: true)
                loadedFromEngine = true
                statusMessage = "Engine settings applied."
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            applyResolved(payload, persist: true)
            statusMessage = "Saved locally; applies when engine connects."
        }
    }

    func resetAdvancedToDefaults() {
        let def = SessionSettingsPayload()
        draft.allowMultipleConnectionsPerIP = def.allowMultipleConnectionsPerIP
        draft.validateHTTPSTrackers = def.validateHTTPSTrackers
        draft.ssrfMitigation = def.ssrfMitigation
        draft.announceToAllTrackers = def.announceToAllTrackers
        draft.announceToAllTiers = def.announceToAllTiers
        draft.outgoingPort = def.outgoingPort
        draft.numOutgoingPorts = def.numOutgoingPorts
        draft.peerTOS = def.peerTOS
        draft.peerTurnover = def.peerTurnover
        draft.peerTurnoverCutoff = def.peerTurnoverCutoff
        draft.peerTurnoverInterval = def.peerTurnoverInterval
        draft.aioThreads = def.aioThreads
        draft.hashingThreads = def.hashingThreads
        draft.filePoolSize = def.filePoolSize
        draft.diskIOReadMode = def.diskIOReadMode
        draft.diskIOWriteMode = def.diskIOWriteMode
        draft.checkingMemUsage = def.checkingMemUsage
        draft.maxQueuedDiskBytes = def.maxQueuedDiskBytes
        draft.sendBufferWatermark = def.sendBufferWatermark
        draft.sendBufferLowWatermark = def.sendBufferLowWatermark
        draft.sendBufferWatermarkFactor = def.sendBufferWatermarkFactor
        draft.maxOutRequestQueue = def.maxOutRequestQueue
        draft.maxAllowedInRequestQueue = def.maxAllowedInRequestQueue
        draft.chokingAlgorithm = def.chokingAlgorithm
        draft.seedChokingAlgorithm = def.seedChokingAlgorithm
        draft.suggestMode = def.suggestMode
        draft.connectionSpeed = def.connectionSpeed
        draft.maxConcurrentHTTPAnnounces = def.maxConcurrentHTTPAnnounces
        draft.trackerCompletionTimeout = def.trackerCompletionTimeout
        draft.peerConnectTimeout = def.peerConnectTimeout
        draft.requestTimeout = def.requestTimeout
        draft.dhtBootstrapNodes = def.dhtBootstrapNodes
        draft.autoRecheckOnCompletion = def.autoRecheckOnCompletion
        draft.resumeSaveInterval = def.resumeSaveInterval
    }

    private func applyResolved(_ payload: SessionSettingsPayload, persist: Bool) {
        if applied.outgoingInterface != payload.outgoingInterface { TunnelProxy.cancelPinned() }
        applied = payload
        draft = payload
        if persist, let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
