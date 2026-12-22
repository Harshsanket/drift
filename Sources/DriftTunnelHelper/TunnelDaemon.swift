// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import DriftDNS
import Partout
import PartoutNative

/// Bridges this elevated helper into the Partout C daemon ABI. The whole
/// protocol engine lives HERE (no NetworkExtension involvement).

enum HelperState: CustomStringConvertible {
    case idle, starting, connecting, connected, dropped(String)

    var description: String {
        switch self {
        case .idle: "idle"
        case .starting: "starting"
        case .connecting: "connecting"
        case .connected: "connected"
        case .dropped(let reason): "dropped(\(reason))"
        }
    }

    static func parse(_ raw: String) -> HelperState {
        switch raw {
        case "connecting", "connecting_wait", "connecting_wait_reply":
            .connecting
        case "connected", "active":
            .connected
        case "disconnected", "disconnecting":
            .idle
        default:
            (raw.isEmpty || raw == "(none)") ? .idle : .dropped(raw)
        }
    }
}

struct TunnelSnapshot: Sendable {
    let generation = UUID()
    var state: HelperState = .idle
    var receivedBytes: UInt64 = 0
    var sentBytes: UInt64 = 0
    var device: TunnelDevice? = nil
    var lastError: String? = nil
}

// MARK: - C ABI trampolines (must not capture context)

private func driftLibLogger(_ ctx: UnsafeMutableRawPointer?, _ level: Int32, _ message: UnsafePointer<CChar>?) -> Void {
    // Native diagnostics can contain peer addresses and profile material.
}

private func driftStatus(_ ctx: UnsafeMutableRawPointer?, _ status: UnsafePointer<CChar>?) -> Void {
    guard let status else { return }
    let text = String(cString: status)
    HelperLog.shared.write("daemon state changed")
    TunnelDaemon.snapshot.state = HelperState.parse(text)
    TunnelDaemon.onUpdate?()
}

private func driftDataCount(_ ctx: UnsafeMutableRawPointer?, _ received: UInt64, _ sent: UInt64) -> Void {
    TunnelDaemon.snapshot.receivedBytes = received
    TunnelDaemon.snapshot.sentBytes = sent
}

private func driftLastError(_ ctx: UnsafeMutableRawPointer?, _ code: UnsafePointer<CChar>?) -> Void {
    guard let code else { return }
    TunnelDaemon.snapshot.lastError = String(cString: code)
    TunnelDaemon.onUpdate?()
}

private func driftRemove(_ ctx: UnsafeMutableRawPointer?, _ code: UnsafePointer<CChar>?) -> Void {}

private func driftRelease(_ bindings: UnsafeMutablePointer<partout_daemon_bindings>?) -> Void {}

enum TunnelDaemon {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current = TunnelSnapshot()
    static var snapshot: TunnelSnapshot {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
        _modify {
            lock.lock()
            defer { lock.unlock() }
            yield &current
        }
    }
    nonisolated(unsafe) static var onUpdate: (@Sendable () -> Void)? = nil

    private static let logger = HelperLog.shared

    // MARK: - Runtime bootstrap

    nonisolated(unsafe) private static var ready = false

    static func initRuntime() {
        guard !ready else { return }
        var initArgs = partout_init_args(
            logs_private_data: false,
            logger_fn: driftLibLogger,
            logger_ctx: nil
        )
        partout_init(&initArgs)
        ready = true
        logger.write("partout initialized (version \(String(cString: partout_version())))")
    }

    // MARK: - Daemon lifecycle

    static func start(profilePayload: Data, staticSetup: RootKit.IPv4Setup?) throws {
        guard case .idle = snapshot.state else {
            throw HelperError.daemonStart(-997)
        }
        initRuntime()

        let previous = RootKit.currentUTunInterfaces()
        snapshot = TunnelSnapshot(state: .connecting)
        onUpdate?()
        logger.write("daemon starting; known utun set: \(previous.sorted().joined(separator: ","))")

        let events = partout_daemon_events(
            ctx: nil,
            set_connection_status: driftStatus,
            set_data_count: driftDataCount,
            set_last_error_code: driftLastError,
            remove: driftRemove
        )
        let bindings = partout_daemon_bindings(controller: nil, events: events, release: driftRelease)

        let profileJSON = String(data: profilePayload, encoding: .utf8) ?? ""
        var rc: Int32 = -1
        let flags: UInt64 = (1 << 0) | (1 << 1) | (1 << 2)
        // Keep in sync with TunnelService.swift (app side): both live under
        // the root-owned /var/run/drift directory, not shared /tmp.
        let cacheRoot = "/var/run/drift/tunnel-cache"
        do {
            try? FileManager.default.createDirectory(
                atPath: cacheRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
        }

        cacheRoot.withCString { cachePtr in
            profileJSON.withCString { profilePtr in
                let options = partout_daemon_options(
                    // The helper owns the process. Partout's standalone daemon
                    // mode blocks this call until stop, holding the control socket.
                    is_daemon: false,
                    starts_immediately: true,
                    cancels_unrecoverable: true,
                    cache_dir: cachePtr,
                    min_data_count_delta: 1024,
                    crypto: PartoutCryptoNative,
                    feature_flags: flags
                )
                rc = withUnsafePointer(to: bindings) { bindingsPtr in
                    var startArgs = partout_daemon_start_args(
                        profile: profilePtr,
                        options: options,
                        bindings: bindingsPtr
                    )
                    return partout_daemon_start(&startArgs)
                }
            }
        }
        guard rc == 0 else {
            logger.write("daemon start rc=\(rc)")
            snapshot.state = .dropped("daemon start failed rc=\(rc)")
            onUpdate?()
            throw HelperError.daemonStart(rc)
        }

        // The daemon created its own utun via the C fallback path. Discover
        // it and assign an IPv4 for bound egress: app-provided static
        // address (OpenVPN `ifconfig`) > profile-embedded (WireGuard) >
        // placeholder.
        let generation = snapshot.generation
        Task {
            await finishSetup(generation: generation, previousInterfaces: previous, payload: profilePayload, staticSetup: staticSetup)
        }
        onUpdate?()
    }

    private static func finishSetup(generation: UUID, previousInterfaces: Set<String>, payload: Data, staticSetup: RootKit.IPv4Setup?) async {
        do {
            let setup = staticSetup
                ?? (try? RootKit.extractIPv4(fromProfilePayload: payload))
                ?? RootKit.placeholderSetup
            var device = try await RootKit.discoverNewUTun(known: previousInterfaces, timeout: 15)
            guard snapshot.generation == generation else { return }
            guard !setup.dnsServers.isEmpty else { throw HelperError.profileBad("IPv4 DNS required") }
            device.dnsServers = setup.dnsServers
            try RootKit.assignIPv4(device: device, setup: setup)
            try RootKit.installScopedRoute(device: device)
            // A new utun can appear before the first WireGuard handshake.
            // Confirm one DNS reply through the private adapter before handing
            // it to clients. Never ask the system resolver to perform this check.
            var resolved = [UInt8](repeating: 0, count: 4)
            var selected: String?
            // The first datagrams may be lost during handshake. Bound both
            // elapsed time and packet count, even for a long resolver list.
            let deadline = ContinuousClock.now.advanced(by: .seconds(14))
            for attempt in 0..<5 {
                if attempt > 0 {
                    try await Task.sleep(for: .milliseconds(250 << (attempt - 1)))
                }
                guard snapshot.generation == generation else { return }
                guard ContinuousClock.now < deadline else { break }
                guard device.interfaceIndex != 0,
                      if_nametoindex(device.name) == device.interfaceIndex else { throw HelperError.noTunnel }
                let dns = setup.dnsServers[attempt % setup.dnsServers.count]
                if drift_dns_ipv4("example.org", dns, device.interfaceIndex, &resolved) == 1 {
                    selected = dns
                    break
                }
                logger.write("private DNS readiness attempt \(attempt + 1) failed")
            }
            guard let selected else { throw HelperError.profileBad("Private DNS did not respond") }
            device.dnsServers = [selected] + setup.dnsServers.filter { $0 != selected }
            lock.withLock { if current.generation == generation { current.device = device } }
            logger.write("tunnel device \(device.name) is ready")
        } catch {
            lock.withLock {
                guard current.generation == generation else { return }
                current.lastError = "\(error)"
                current.state = .dropped("\(error)")
            }
            logger.write("tunnel setup failed: \(error)")
        }
        onUpdate?()
    }

    static func stop() {
        logger.write("daemon stop requested")
        partout_daemon_stop()
        snapshot = TunnelSnapshot()
        onUpdate?()
    }
}
