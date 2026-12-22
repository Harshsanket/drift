// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Darwin
import Network
import Partout
import PartoutNative

/// App-side tunnel control. VPN core lives in the elevated helper
/// (drift-tunnel-helper, Partout daemon + private utun). Drift points its
/// own URL sessions at the helper's loopback-only HTTP relay, so only this
/// app's traffic is routed: no system routes, no DNS change, no
/// NetworkExtension. When the tunnel is down, the relay's kill-switch
/// refuses all global-host egress, so traffic cannot silently bypass.
///
/// Access model:
///   - The helper is a long-lived root process started once per machine
///     boot via an admin-password prompt (osascript). It owns the utun.
///   - The app talks to it over a Unix socket with peer credential checks
///     (/var/run/drift/tunnel-ctl.sock): ping/start/status/stop, line JSON.
///   - The profile is a plain WireGuard .conf, pasted into Settings and
///     stored in the classic keychain (service com.drift.connection,
///     account tunnel.wireguard). The app imports it with Partout's C ABI
///     and hands the INNER payload JSON to the helper; the text itself
///     never travels further than this process pair.

extension Notification.Name {
    static let driftTunnelStateChanged = Notification.Name("drift.tunnelStateChanged")
}

@MainActor
@Observable
final class TunnelService {
    static let shared = TunnelService(lr: true)
    private init(lr: Bool) {
        let saved = Keychain.password(account: Self.profileAccount)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasHelper = HelperLauncher.helperPath().map { FileManager.default.isExecutableFile(atPath: $0) } ?? false
        isConfigured = !saved.isEmpty && hasHelper
    }

    enum Phase: Equatable, Sendable {
        case disabled
        case needsElevation
        case starting
        case up
        case down(String)

        var label: String {
            switch self {
            case .disabled: "Off"
            case .needsElevation: "Ready to start (admin password needed)"
            case .starting: "Starting…"
            case .up: "Connected"
            case .down(let reason): "Down — \(reason)"
            }
        }
    }
    private(set) var phase: Phase = TunnelService.loadEnabled() ? .needsElevation : .disabled
    private(set) var deviceName: String?
    private(set) var deviceIndex: UInt32?
    private(set) var deviceDNS: String?
    private var reconnect = false
    private var sleeping = false
    private var lifecycle = 0
    private var restartRequired = false
    private var manualStop = false
    private var unansweredSince: Date?
    private var attempts = 0
    private var retryAt = Date.distantPast
    private(set) var port = 0
    private(set) var receivedBytes: UInt64 = 0
    private(set) var sentBytes: UInt64 = 0
    private(set) var isStarting = false {
        didSet {
            guard oldValue != isStarting else { return }
            NotificationCenter.default.post(name: .driftTunnelStateChanged, object: self)
        }
    }
    private(set) var isConfigured = false

    private var pollTask: Task<Void, Never>?
    private var startupGraceDeadline: Date?

    enum PrerequisiteFailure: Equatable, Sendable {
        case helperMissing
        case missingProfile
        case invalidProfile(String)

        var userMessage: String {
            switch self {
            case .helperMissing:
                "Drift’s tunnel helper binary is missing from the app bundle."
            case .missingProfile:
                "No WireGuard profile is configured yet. Add one in Settings."
            case .invalidProfile(let reason):
                "Saved WireGuard profile is invalid: \(reason)"
            }
        }
    }

    // MARK: - Persistence

    private static func loadEnabled() -> Bool {
        TunnelProxy.isRequired
    }

    private nonisolated static let profileAccount = "tunnel.wireguard"

    /// Bindable switch. Toggling off also tears everything down.
    var enabled: Bool = TunnelService.loadEnabled() {
        didSet {
            guard oldValue != enabled else { return }
            TunnelProxy.setRequired(enabled)
            if enabled && VPNProtection.shared.mode != .builtin { VPNProtection.shared.select(.builtin) }
            if !enabled && VPNProtection.shared.mode == .builtin { VPNProtection.shared.select(.off) }
            writeProbeLog("[tunnel] enabled=\(enabled)")
            if enabled {
                phase = .needsElevation
                refresh()
            } else {
                stopPolling()
                stopTunnel()
            }
            NotificationCenter.default.post(name: .driftTunnelStateChanged, object: self)
        }
    }

    nonisolated static func readWireGuardProfile(at url: URL) throws -> String {
        let limit = 1_048_576
        guard url.pathExtension.lowercased() == "conf" else { throw TunnelError.invalidProfileFile }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
              let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.utf8.contains(0)
        else { throw TunnelError.invalidProfileFile }
        return text
    }

    private func setConfigured(_ configured: Bool) {
        guard isConfigured != configured else { return }
        isConfigured = configured
        NotificationCenter.default.post(name: .driftTunnelStateChanged, object: self)
    }

    func saveProfile(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TunnelError.noProfile }
        _ = try await Task.detached(priority: .userInitiated) {
            try CProfileImport.wireguardPayload(text: trimmed)
        }.value
        let hasHelper = HelperLauncher.helperPath().map { FileManager.default.isExecutableFile(atPath: $0) } ?? false
        if trimmed == storedProfileText() {
            setConfigured(hasHelper)
            return
        }
        guard Keychain.setPassword(trimmed, account: Self.profileAccount) == 0 else {
            throw TunnelError.profileSaveFailed
        }
        setConfigured(hasHelper)
        writeProbeLog("[tunnel] profile saved")
    }

    // MARK: - Lifecycle (UI actions)

    enum StartOutcome: Equatable {
        case started
        case missingProfile
        case failed(String)
    }

    func hasStoredProfile() async -> Bool {
        let saved = await Task.detached(priority: .userInitiated) { [self] in
            self.storedProfileText()
        }.value
        return !(saved?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func checkPrerequisites() async -> PrerequisiteFailure? {
        guard let helper = HelperLauncher.helperPath(),
              FileManager.default.isExecutableFile(atPath: helper) else {
            setConfigured(false)
            return .helperMissing
        }
        let saved = await Task.detached(priority: .userInitiated) { [self] in
            self.storedProfileText()
        }.value
        let trimmed = saved?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            setConfigured(false)
            return .missingProfile
        }
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try CProfileImport.wireguardPayload(text: trimmed)
            }.value
            setConfigured(true)
            return nil
        } catch {
            setConfigured(false)
            return .invalidProfile(error.localizedDescription)
        }
    }

    /// Enables tunnel routing by default and starts from the saved Keychain profile.
    func startFromSavedProfile() async -> StartOutcome {
        if let missing = await checkPrerequisites() {
            switch missing {
            case .missingProfile:
                return .missingProfile
            case .helperMissing:
                DriftTelemetry.shared.diagnostic("tunnel_helper_missing")
                setPhase(.down(missing.userMessage))
                return .failed(missing.userMessage)
            case .invalidProfile:
                DriftTelemetry.shared.diagnostic("tunnel_profile_invalid")
                setPhase(.down(missing.userMessage))
                return .failed(missing.userMessage)
            }
        }
        if !enabled {
            enabled = true
        }
        await startWithElevation()
        switch phase {
        case .up, .starting:
            return .started
        case .down(let reason):
            return .failed(reason)
        case .disabled, .needsElevation:
            return .failed("Tunnel did not start.")
        }
    }

    /// Turns off tunnel routing and tears down the active tunnel.
    func disableAndStop() {
        if enabled {
            enabled = false
        } else {
            stopTunnel()
        }
    }

    /// Toggles the tunnel directly when configured, or triggers setup if prerequisites are missing.
    func toggleFromUserAction(onSetupRequired: @MainActor @escaping () -> Void) async {
        if phase == .up || phase == .starting || isStarting {
            stopTunnel()
            return
        }
        let outcome = await startFromSavedProfile()
        switch outcome {
        case .started:
            break
        case .missingProfile:
            onSetupRequired()
        case .failed:
            if await checkPrerequisites() != nil {
                onSetupRequired()
            }
        }
    }

    /// User gesture path: verify prerequisites, elevate once, wait for ctl, start the tunnel.
    func startWithElevation() async {
        guard enabled, !isStarting else { return }
        if let missing = await checkPrerequisites() {
            switch missing {
            case .missingProfile:
                return
            case .helperMissing:
                DriftTelemetry.shared.diagnostic("tunnel_helper_missing")
                setPhase(.down(missing.userMessage))
                return
            case .invalidProfile:
                DriftTelemetry.shared.diagnostic("tunnel_profile_invalid")
                setPhase(.down(missing.userMessage))
                return
            }
        }
        manualStop = false
        isStarting = true
        defer { isStarting = false }
        startupGraceDeadline = Date().addingTimeInterval(15)
        setPhase(.starting)
        do {
            if CtlClient.ping() == nil {
                let launched = try await HelperLauncher.elevate()
                guard launched else {
                    startupGraceDeadline = nil
                    DriftTelemetry.shared.diagnostic("tunnel_elevation_declined")
                    setPhase(.down("helper declined"))
                    return
                }
            }
            guard let ping = await waitForCtl(timeout: 10) else {
                startupGraceDeadline = nil
                DriftTelemetry.shared.diagnostic("tunnel_helper_unreachable")
                setPhase(.down("helper not reachable"))
                return
            }
            guard enabled else { return }
            port = ping.socksPort
            TunnelProxy.publish(port: ping.socksPort, active: false)
            try await startTunnel()
        } catch {
            startupGraceDeadline = nil
            DriftTelemetry.shared.diagnostic("tunnel_start_rejected")
            setPhase(.down("\(error)"))
        }
    }

    func powerChanged(sleeping: Bool) {
        self.sleeping = sleeping
        lifecycle += 1
        guard enabled, !manualStop, reconnect || isStarting else { return }
        restartRequired = true
        reconnect = true
        startupGraceDeadline = nil
        retryAt = .distantPast
        deviceName = nil
        deviceDNS = nil
        deviceIndex = nil
        TunnelProxy.publish(port: 0, active: false)
        setPhase(.down(sleeping ? "Sleeping" : "Reconnecting after wake"))
        if !sleeping { startPolling() }
    }

    func stopTunnel() {
        lifecycle += 1
        restartRequired = false
        startupGraceDeadline = nil
        manualStop = true
        reconnect = false
        _ = CtlClient.send(op: "stop", profile: nil)
        TunnelProxy.publish(port: 0, active: false)
        // Cache hygiene: nothing fetched over the tunnel may linger for a
        // retry on the plain route later.
        URLCache.shared.removeAllCachedResponses()
        setPhase(enabled ? .needsElevation : .disabled)
        deviceName = nil
        receivedBytes = 0
        sentBytes = 0
    }

    // MARK: - Polling

    /// Called on entry points (Settings open / app relaunch of the surface)
    /// so the poller is alive whenever the feature is enabled.
    func refresh() {
        guard enabled else { return }
        startPolling()
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while let self, self.enabled, !Task.isCancelled {
                if self.sleeping {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                let token = self.lifecycle
                let reply = await Task.detached(priority: .utility) { CtlClient.status() }.value
                guard !Task.isCancelled, self.enabled else { return }
                guard token == self.lifecycle else { continue }
                if self.restartRequired || self.isStarting {
                    // Ignore stale status until the old adapter is retired.
                } else if let response = reply, !self.manualStop {
                    self.absorb(response)
                } else if !self.manualStop && (self.phase == .up || (self.phase == .starting && self.startupGraceDeadline.map({ Date() >= $0 }) ?? true)) {
                    self.startupGraceDeadline = nil
                    TunnelProxy.publish(port: 0, active: false)
                    DriftTelemetry.shared.diagnostic("tunnel_helper_exited")
                    self.setPhase(.down("helper exited"))
                    self.deviceName = nil
                }
                if self.reconnect, !self.isStarting, case .down = self.phase {
                    self.restartRequired = true
                }
                if self.restartRequired, self.reconnect, !self.isStarting,
                   Date() >= self.retryAt, reply != nil {
                    self.retryAt = Date().addingTimeInterval(TimeInterval(min(120, 3 << min(6, self.attempts))))
                    self.attempts = min(6, self.attempts + 1)
                    let stopped = await Task.detached { CtlClient.send(op: "stop", profile: nil) }.value
                    guard token == self.lifecycle, !Task.isCancelled else { continue }
                    guard stopped?.ok == true else {
                        try? await Task.sleep(for: .seconds(1))
                        continue
                    }
                    if self.enabled && self.reconnect {
                        do { try await self.startTunnel() }
                        catch { self.setPhase(.down("Reconnect failed")) }
                    }
                }
                let intervalNs: UInt64 = self.phase == .starting ? 750_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func absorb(_ response: CtlClient.Response) {
        port = response.socksPort
        if let raw = response.state {
            let parsed = TunnelPhaseParser.parse(raw)
            deviceName = response.deviceName
            deviceDNS = response.dns
            deviceIndex = response.interfaceIndex
            if response.receivedBytes != receivedBytes || parsed != "connected" {
                unansweredSince = nil
            } else if response.sentBytes > sentBytes && unansweredSince == nil {
                unansweredSince = .now
            }
            receivedBytes = response.receivedBytes
            sentBytes = response.sentBytes
            let active = parsed == "connected" && response.deviceName != nil && response.dns != nil &&
                response.interfaceIndex != nil && response.interfaceIndex == response.deviceName.map { if_nametoindex($0) }
            if !active, let deadline = startupGraceDeadline, Date() >= deadline {
                startupGraceDeadline = nil
                TunnelProxy.publish(port: 0, active: false)
                setPhase(.down("Waiting for WireGuard and private DNS"))
                return
            }
            if active, let unansweredSince, Date().timeIntervalSince(unansweredSince) >= 45 {
                TunnelProxy.publish(port: 0, active: false)
                setPhase(.down("No recent WireGuard reply"))
                return
            }
            TunnelProxy.publish(port: response.socksPort, active: active)
            if parsed == "connected" && response.deviceName != nil && !active {
                setPhase(.down("Restart the helper and check the profile’s IPv4 DNS."))
                return
            }
            if active {
                reconnect = true
                attempts = 0
                retryAt = Date().addingTimeInterval(3)
                startupGraceDeadline = nil
            }
            if parsed == "idle",
               phase == .starting,
               let deadline = startupGraceDeadline {
                if Date() < deadline {
                    setPhase(.starting)
                    return
                }
                startupGraceDeadline = nil
                DriftTelemetry.shared.diagnostic("tunnel_daemon_idle_timeout")
            }
            let uiPhase = TunnelPhaseParser.uiPhase(raw, device: response.deviceName)
            setPhase(uiPhase)
        }
    }

    private func setPhase(_ phase: Phase) {
        guard self.phase != phase else { return }
        let previous = self.phase
        self.phase = phase
        switch (previous, phase) {
        case (.starting, .down):
            DriftTelemetry.shared.diagnostic("tunnel_start_failed")
        case (.up, .down):
            DriftTelemetry.shared.diagnostic("tunnel_interrupted")
        default:
            break
        }
        IPLeakProbe.shared.observePhase(phase)
        VPNProtection.shared.refresh()
        NotificationCenter.default.post(name: .driftTunnelStateChanged, object: self)
    }

    private func waitForCtl(timeout: TimeInterval) async -> CtlClient.Response? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let ping = CtlClient.ping() {
                return ping
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    private func startTunnel() async throws {
        let token = lifecycle
        guard let text = storedProfileText(), !text.isEmpty else {
            throw TunnelError.noProfile
        }
        let payload = try await Task.detached(priority: .userInitiated) {
            try CProfileImport.wireguardPayload(text: text)
        }.value
        guard token == lifecycle, enabled, !manualStop, !sleeping else { return }
        // OpenVPN statics live only in the raw text (`ifconfig` directive);
        // WireGuard carries its address inside the imported payload.
        let staticSetup = CProfileImport.staticIPv4(fromProfileText: text)
        guard
            let response = CtlClient.send(op: "start", profile: payload, tunAddress: staticSetup),
            response.ok
        else {
            throw TunnelError.helperRejected(
                CtlClient.send(op: "status", profile: nil)?.message ?? "start rejected"
            )
        }
        writeProbeLog("[tunnel] start accepted (port \(response.socksPort))")
        // Up to 15s for adapter discovery plus bounded private DNS retries.
        startupGraceDeadline = Date().addingTimeInterval(35)
        restartRequired = false
        reconnect = true
        unansweredSince = nil
        // Start acknowledges the command only. Only status carries DNS
        // and interface index together with the adapter name.
        setPhase(.starting)
        startPolling()
    }

    nonisolated func storedProfileText() -> String? {
        Keychain.password(account: Self.profileAccount)
    }
}

enum TunnelError: LocalizedError, CustomStringConvertible {
    case noProfile, profileSaveFailed, invalidProfileFile
    case helperRejected(String)
    case invalidConfiguration(String)

    var description: String {
        switch self {
        case .noProfile: "Enter or choose a WireGuard profile."
        case .profileSaveFailed: "Couldn’t save the profile to the encrypted vault. Your saved profile was kept."
        case .invalidProfileFile: "Choose a readable WireGuard .conf file up to 1 MB."
        case .invalidConfiguration(let message): message
        case .helperRejected(let message): "helper rejected: \(message)"
        }
    }

    var errorDescription: String? { description }
}

/// Maps raw Partout status text to UI phases.
enum TunnelPhaseParser {
    static func parse(_ raw: String) -> String {
        switch raw {
        case "connected", "active": "connected"
        case "starting", "connecting", "connecting_wait", "connecting_wait_reply": "connecting"
        case "disconnected", "disconnecting", "idle": "idle"
        default: raw
        }
    }

    static func uiPhase(_ raw: String, device: String?) -> TunnelService.Phase {
        switch parse(raw) {
        case "connected":
            device == nil ? .starting : .up
        case "connecting":
            .starting
        case "idle":
            .down("daemon reached idle")
        case let other:
            .down("wait: \(other)")
        }
    }
}

// MARK: - Control socket client

/// Keep in sync with Sources/DriftTunnelHelper/ControlDriver.swift: the
/// daemon receives this path via `--socket`. Root-owned, outside shared /tmp.
private let tunnelHelperControlSocketPath = "/var/run/drift/tunnel-ctl.sock"

enum CtlClient {
    struct Response {
        let ok: Bool
        let message: String
        let socksPort: Int
        let state: String?
        let deviceName: String?
        let dns: String?
        let interfaceIndex: UInt32?
        let receivedBytes: UInt64
        let sentBytes: UInt64
    }

    /// The helper runs as root; its socket file has no user ownership, so
    /// the connect target is world-root-owned but sendable. Only one
    /// client touches it at a time (serialized by explicit callers).
    private static func requestRaw(line: String) -> Data? {
        guard !line.isEmpty else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // A stalled helper must not leave the app waiting indefinitely for its reply.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize) == 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(tunnelHelperControlSocketPath.utf8.prefix(103))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        // The control channel must terminate at a root process. Kernel
        // credential check before a single byte of payload flows either
        // way: a counterfeit socket owner is treated as unreachable.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == 0 else { return nil }
        var payload = Data(line.utf8)
        payload.append(UInt8(0x0a))
        var sent = 0
        while sent < payload.count {
            let wrote = payload.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!.advanced(by: sent), payload.count - sent, 0)
            }
            guard wrote > 0 else { return nil }
            sent += wrote
        }
        var received = Data()
        var block = [UInt8](repeating: 0, count: 16_384)
        while received.count < 1_000_000 {
            let n = recv(fd, &block, block.count, 0)
            guard n > 0 else { return nil }
            received.append(contentsOf: block[0..<n])
            if let newline = received.firstIndex(of: UInt8(0x0a)) {
                return received[0..<newline]
            }
        }
        return nil
    }

    private static func request(_ op: String, profile: String?, tunAddress: [String: Any]? = nil) -> Response? {
        var object: [String: Any] = ["op": op]
        if let profile { object["profile"] = profile }
        if let tunAddress { object["tunAddress"] = tunAddress }
        guard
            let data = try? JSONSerialization.data(withJSONObject: object),
            let lineData = try? String(data: data, encoding: .utf8)
        else { return nil }
        // Lines cannot contain '\n'; JSON escapes handle the rest.
        guard let raw = requestRaw(line: lineData) else { return nil }
        guard
            let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else { return nil }
        let ok = parsed["ok"] as? Bool ?? false
        let message = parsed["message"] as? String ?? ""
        let socksPort = (parsed["socksPort"] as? NSNumber)?.intValue ?? 0
        let state = parsed["state"] as? String
        let deviceName = parsed["device"] as? String
        let received = (parsed["receivedBytes"] as? NSNumber)?.uint64Value ?? 0
        let sent = (parsed["sentBytes"] as? NSNumber)?.uint64Value ?? 0
        return Response(ok: ok, message: message, socksPort: socksPort, state: state, deviceName: deviceName, dns: parsed["dns"] as? String, interfaceIndex: (parsed["interfaceIndex"] as? NSNumber)?.uint32Value, receivedBytes: received, sentBytes: sent)
    }

    static func ping() -> Response? {
        request("ping", profile: nil)
    }

    static func status() -> Response? {
        request("status", profile: nil)
    }

    static func send(op: String, profile: String?, tunAddress: [String: Any]? = nil) -> Response? {
        request(op, profile: profile, tunAddress: tunAddress)
    }
}

// MARK: - Helper launcher

enum HelperLauncher {
    /// One-time elevation via osascript. The helper outlives the privileged shell.
    static func elevate() async throws -> Bool {
        guard let helper = helperPath() else { throw TunnelError.helperRejected("helper binary missing") }
        let script = elevationScript(helperPath: helper)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try await Task.detached(priority: .userInitiated) {
            try process.run()
            process.waitUntilExit()
        }.value
        return process.terminationStatus == 0
    }

    /// POSIX shell single-quoting: wrap in `'…'` and emit embedded quotes as
    /// `'\''`. The result is safe to concatenate into a shell command.
    static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Pure command builder so the quoting can be unit-tested without
    /// launching osascript.
    static func elevationShellCommand(helperPath: String) -> String {
        // Single-instance helper: retire an older daemon (including one left
        // on the pre-2.2 /tmp socket) and clear its stale files before launch.
        // `pkill -x` matches the process name only, never this shell command.
        "pkill -x drift-tunnel-helper 2>/dev/null; "
            + "rm -f /tmp/drift-tunnel-ctl.sock /tmp/drift-tunnel-helper.log; "
            + "rm -rf /tmp/drift-tunnel-cache; "
            // The privileged shell has no controlling terminal for nohup to detach from.
            + "(trap '' HUP; exec \(shellSingleQuoted(helperPath)) --socket "
            + "\(shellSingleQuoted(tunnelHelperControlSocketPath))) </dev/null >/dev/null 2>&1 &"
    }

    static func elevationScript(helperPath: String) -> String {
        let escaped = elevationShellCommand(helperPath: helperPath)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }

    static func helperPath() -> String? {
        let candidates: [(bundle: Bool, suffix: String)] = [
            (true, "Contents/MacOS/drift-tunnel-helper"),
            (true, "MacOS/drift-tunnel-helper")
        ]
        if let bundlePath = Bundle.main.executableURL?.deletingLastPathComponent() {
            let direct = bundlePath.appendingPathComponent("drift-tunnel-helper")
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct.path
            }
        }
        // Dev layout: running bare via `swift run` — cwd is the package
        // root and the helper sits under .build/out/Products/Debug.
        if let cwd = FileManager.default.currentDirectoryPath as String? {
            let dev = cwd + "/.build/out/Products/Debug/drift-tunnel-helper"
            if FileManager.default.fileExists(atPath: dev) {
                return dev
            }
        }
        for candidate in candidates {
            guard let bundle = Bundle.main.resourceURL else { return nil }
            _ = candidate.bundle
            let path = bundle.deletingLastPathComponent().appendingPathComponent(candidate.suffix)
            if FileManager.default.fileExists(atPath: path.path) {
                return path.path
            }
        }
        return nil
    }
}

// MARK: - Proxy injection for URL sessions

/// Nonisolated, safe for any thread. URL session configuration consults the
/// live snapshot; the only writer is the status poller / lifecycle calls.
enum TunnelProxy {
    private static let enabledKey = "tunnel.enabled"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var relayPort: UInt16?
    nonisolated(unsafe) private static let sessions = NSHashTable<URLSession>.weakObjects()

    nonisolated(unsafe) private static var pinned: [UUID:NWConnection] = [:]

    nonisolated(unsafe) private static var gate = VPNMode.saved == .system || UserDefaults.standard.bool(forKey: "vpn.hold")
    nonisolated(unsafe) private static var systemDevice: String?

    static var isBlocked: Bool { lock.withLock { gate } }
    static var systemInterface: String? { lock.withLock { systemDevice } }

    static func updateGate(blocked: Bool, system: String?) {
        let obsolete = lock.withLock { () -> [URLSession] in
            guard gate != blocked || systemDevice != system else { return [] }
            gate = blocked
            systemDevice = system
            return drainSessions()
        }
        obsolete.forEach { $0.invalidateAndCancel() }
    }

    static func registerPinned(_ connection: NWConnection, via name: String) throws -> UUID {
        try lock.withLock {
            guard !isRequired, !gate, systemDevice == nil || systemDevice == name else { throw RouteError.tunnelUnavailable }
            let id = UUID()
            pinned[id] = connection
            return id
        }
    }

    static func unregisterPinned(_ id: UUID) {
        _ = lock.withLock { pinned.removeValue(forKey: id) }
    }

    static func cancelPinned() {
        lock.withLock { pinned.values.forEach { $0.cancel() } }
    }

    static var isRequired: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    static var activeRelayPort: UInt16? {
        lock.withLock { relayPort }
    }

    static func setRequired(_ required: Bool) {
        let obsoleteSessions = lock.withLock {
            relayPort = nil
            UserDefaults.standard.set(required, forKey: enabledKey)
            return drainSessions()
        }
        obsoleteSessions.forEach { $0.invalidateAndCancel() }
    }

    static func publish(port: Int, active: Bool) {
        let obsoleteSessions = lock.withLock { () -> [URLSession] in
            let newPort = active && port > 0 ? UInt16(exactly: port) : nil
            guard relayPort != newPort else { return [] }
            relayPort = newPort
            return drainSessions()
        }
        obsoleteSessions.forEach { $0.invalidateAndCancel() }
    }

    private static func drainSessions() -> [URLSession] {
        pinned.values.forEach { $0.cancel() }
        let obsoleteSessions = sessions.allObjects
        sessions.removeAllObjects()
        return obsoleteSessions
    }

    static func configure(
        _ configuration: URLSessionConfiguration, required: Bool, port: UInt16?
    ) throws {
        guard required else { return }
        guard let port, let endpointPort = NWEndpoint.Port(rawValue: port), port != 0 else {
            throw RouteError.tunnelUnavailable
        }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: endpointPort)
        var proxy = ProxyConfiguration(httpCONNECTProxy: endpoint)
        proxy.allowFailover = false
        configuration.proxyConfigurations = [proxy]
    }

    static func makeSession(
        _ configuration: URLSessionConfiguration = .ephemeral, tunnelOnly: Bool = false
    ) throws -> URLSession {
        try prepareSession(configuration, tunnelOnly: tunnelOnly) { $0 }
    }

    /// Registers a session and prepares its tasks before a route change can invalidate it.
    static func prepareSession<T>(
        _ configuration: URLSessionConfiguration, tunnelOnly: Bool = false,
        prepare: (URLSession) -> T
    ) throws -> T {
        try lock.withLock {
            guard !gate else { throw RouteError.tunnelUnavailable }
            try configure(configuration, required: tunnelOnly || isRequired, port: relayPort)
            let session = URLSession(configuration: configuration)
            sessions.add(session)
            return prepare(session)
        }
    }

    enum RouteError: LocalizedError {
        case tunnelUnavailable

        var errorDescription: String? {
            "Connect the Drift tunnel or turn it off to continue."
        }
    }
}

// MARK: - C ABI profile import (main app process)

enum CProfileImport {
    /// Converts WireGuard .conf text into the INNER profile payload JSON
    /// the daemon expects (TaggedProfile.payload). This is the exact
    /// unwrap that worked in the M6.0 spike.
    static func wireguardPayload(text: String) throws -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        guard !clean.isEmpty, !clean.utf8.contains(0), clean.utf8.count <= 1024 * 1024 else {
            throw TunnelError.invalidProfileFile
        }
        guard let result = clean.withCString({ partout_import_profile($0, "drift-profile") }) else {
            throw TunnelError.helperRejected("profile import returned nothing")
        }
        defer { free(result) }
        let envelopeText = String(cString: result)
        guard
            let envelope = try? JSONSerialization.jsonObject(with: Data(envelopeText.utf8)) as? [String: Any]
        else {
            throw TunnelError.helperRejected("profile import envelope unreadable")
        }
        // JSON null survives as NSNull; only a real code means failure.
        if let code = envelope["code"], !(code is NSNull) {
            // Partout may include the entire offending line, including keys.
            // Only display fixed messages and a verified line number.
            let issue = envelope["payload"] as? [String: Any]
            let reason: String = switch issue?["subCode"] as? String {
            case "interfaceHasInvalidPrivateKey", "interfaceHasNoPrivateKey": "Check PrivateKey in [Interface]."
            case "interfaceHasInvalidAddress": "Check the interface Address and prefix."
            case "interfaceHasInvalidDNS": "Check the DNS addresses."
            case "interfaceHasInvalidMTU": "Check MTU."
            case "interfaceHasInvalidListenPort": "Check ListenPort."
            case "interfaceHasUnrecognizedKey": "Unsupported [Interface] option. Use a standard WireGuard client export."
            case "peerHasUnrecognizedKey": "Unsupported [Peer] option. Use a standard WireGuard client export."
            case "peerHasInvalidAllowedIP": "Check AllowedIPs and network prefixes."
            case "peerHasInvalidEndpoint": "Check the peer Endpoint and port."
            case "peerHasInvalidPersistentKeepAlive": "Check PersistentKeepalive."
            case "peerHasInvalidPreSharedKey": "Check PresharedKey."
            case "peerHasInvalidPublicKey", "peerHasNoPublicKey": "Check PublicKey in [Peer]."
            case "multipleEntriesForKey", "multiplePeersWithSamePublicKey": "Remove duplicate entries."
            case "multipleInterfaces", "noInterface": "Use one [Interface] section."
            case "emptyPeers": "Add a [Peer] section."
            default: "Use a WireGuard .conf file with [Interface] and [Peer] sections."
            }
            let lines = clean.components(separatedBy: .newlines)
            if let line = issue?["line"] as? String, !line.isEmpty,
               let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == line }) {
                throw TunnelError.invalidConfiguration("Line \(index + 1). " + reason)
            }
            throw TunnelError.invalidConfiguration(reason)
        }
        guard let payload = envelope["payload"] else {
            throw TunnelError.helperRejected("profile import payload missing (code ok)")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            throw TunnelError.helperRejected("profile payload re-encode failed")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Scans a raw .ovpn profile text for a static `ifconfig <addr> <mask>`
    /// directive (OpenVPN) since server-pushed addresses are unknown to
    /// both the importer and the helper. Masks (dotted quad) → prefix.
    static func staticIPv4(fromProfileText text: String) -> [String: Any]? {
        let lines = text.split(separator: "\n")
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("ifconfig ") else { continue }
            let parts = line.split(separator: " ").dropFirst().prefix(2)
            let tokens = Array(parts)
            guard tokens.count == 2 else { continue }
            let address = String(tokens[0])
            let maskText = String(tokens[1])
            guard let addressBytes = inetAddressBytes(address) else { continue }
            var prefix: UInt8 = 32
            if let dotted = inetAddressBytes(maskText) {
                var ones: UInt8 = 0
                var done = false
                for byte in dotted {
                    switch byte {
                    case 0xff: ones += 8
                    default:
                        if !done {
                            switch byte {
                            case 0xfe: ones += 7
                            case 0xfc: ones += 6
                            case 0xf8: ones += 5
                            case 0xf0: ones += 4
                            case 0xe0: ones += 3
                            case 0xc0: ones += 2
                            case 0x80: ones += 1
                            default: break
                            }
                            done = true
                        }
                    }
                }
                prefix = ones
            } else if let parsed = UInt8(maskText) {
                prefix = parsed
            }
            return [
                "address": address,
                "prefix": Int(prefix),
                "validation": addressBytes.isEmpty ? "" : "ok"
            ]
        }
        return nil
    }

    static func inetAddressBytes(_ host: String) -> [UInt8]? {
        var addr = in_addr()
        guard inet_pton(AF_INET, host, &addr) == 1, host.contains(".") else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0.prefix(4)) }
    }
}
