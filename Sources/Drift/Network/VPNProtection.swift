// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Darwin
import Network
import AppKit
import UserNotifications

enum VPNMode: String, CaseIterable, Sendable {
    case off, automatic, system, builtin

    var title: String {
        switch self {
        case .off: "Off"
        case .automatic: "Automatic"
        case .system: "System VPN"
        case .builtin: "Built-in VPN"
        }
    }

    nonisolated static var saved: VPNMode {
        if UserDefaults.standard.bool(forKey: "tunnel.enabled") { return .builtin }
        return VPNMode(rawValue: UserDefaults.standard.string(forKey: "vpn.mode") ?? "") ?? .automatic
    }
}

struct VPNAllowance: Codable, Equatable {
    var megabytes = 0
    var resetDay = 1
    var pauseAtLimit = true
    var received: Int64 = 0
    var sent: Int64 = 0
    var period: Date?
    var warned = 0

    var used: Int64 { received + sent }
    var limit: Int64 { Int64(max(0, min(megabytes, 100_000_000))) * 1_000_000 }
    var exhausted: Bool { pauseAtLimit && limit > 0 && used >= limit }

    static func start(_ date: Date, day: Int, calendar: Calendar = .current) -> Date {
        let month = calendar.dateInterval(of: .month, for: date)!.start
        func boundary(_ month: Date) -> Date {
            let days = calendar.range(of: .day, in: .month, for: month)!.count
            return calendar.date(byAdding: .day, value: max(1, min(days, day)) - 1, to: month)!
        }
        let current = boundary(month)
        return date >= current ? current : boundary(calendar.date(byAdding: .month, value: -1, to: month)!)
    }

    mutating func record(_ incoming: Int64, _ outgoing: Int64, now: Date = .now) -> Int? {
        let start = Self.start(now, day: resetDay)
        if let period, start > period {
            received = 0
            sent = 0
            warned = 0
        }
        if start > (period ?? .distantPast) { period = start }
        received += max(0, incoming)
        sent += max(0, outgoing)
        guard limit > 0 else { return nil }
        for level in [100, 95, 80] where used >= (limit / 100) * Int64(level) && warned < level {
            warned = level
            return level
        }
        return nil
    }
}

struct VPNLink: Equatable, Sendable {
    let name: String
    let index: UInt32
    let incoming: UInt32
    let outgoing: UInt32

    // Reading the kernel-selected source for a UDP socket sends no packets.
    private static func source(_ address: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var peer = sockaddr_in()
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_port = UInt16(443).bigEndian
        guard inet_pton(AF_INET, address, &peer.sin_addr) == 1 else { return nil }
        var length = socklen_t(peer.sin_len)
        let ok = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard ok else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &peer.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func system() -> VPNLink? {
        let adapters = NetworkInterfaces.activeIPv4ByBSD().filter { SessionSettingsPayload.isVPNAdapter($0.key) }
        guard !adapters.isEmpty, let first = source("1.1.1.1"), first == source("208.67.222.222") else { return nil }
        let matches = adapters.filter { $0.value == first }
        guard matches.count == 1, let name = matches.keys.first else { return nil }
        return read(name)
    }

    static func read(_ name: String) -> VPNLink? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var item = list
        while let node = item {
            defer { item = node.pointee.ifa_next }
            let entry = node.pointee
            guard entry.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK), String(cString: entry.ifa_name) == name,
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let counters = entry.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            let index = if_nametoindex(name)
            guard index > 0 else { return nil }
            return VPNLink(name: name, index: index, incoming: counters.ifi_ibytes, outgoing: counters.ifi_obytes)
        }
        return nil
    }

    func delta(from previous: VPNLink?) -> (Int64, Int64) {
        guard let previous, previous.index == index, previous.name == name else { return (0, 0) }
        return (Int64(incoming &- previous.incoming), Int64(outgoing &- previous.outgoing))
    }
}

@MainActor @Observable
final class VPNProtection {
    static let shared = VPNProtection()
    private(set) var mode = VPNMode.saved
    private(set) var device: String?
    private(set) var blocked = false
    private(set) var checking = false
    private(set) var verification: String?
    private(set) var verifiedAt: Date?
    private(set) var allowance = (UserDefaults.standard.data(forKey: "vpn.allowance")
        .flatMap { try? JSONDecoder().decode(VPNAllowance.self, from: $0) }) ?? VPNAllowance()
    private var lastLink: VPNLink?
    private var generation = 0
    private var monitor: NWPathMonitor?
    private var timer: Task<Void, Never>?
    private var sleeping = false
    private var lastPolicy: Policy?
    private var updating = false
    private var pending = false
    private weak var lastEngine: EmbeddedEngine?

    struct Policy: Equatable, Sendable {
        let mode: VPNMode
        let name: String
        let index: UInt32
        let dns: String
        let hold: Bool
    }

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { _ in Task { @MainActor in VPNProtection.shared.refresh() } }
        monitor.start(queue: DispatchQueue(label: "drift.protection"))
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            center.addObserver(forName: event, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    let protection = VPNProtection.shared
                    protection.sleeping = event == NSWorkspace.willSleepNotification
                    TunnelService.shared.powerChanged(sleeping: protection.sleeping)
                    protection.refresh()
                }
            }
        }
        timer = Task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func select(_ mode: VPNMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "vpn.mode")
        if TunnelService.shared.enabled != (mode == .builtin) {
            TunnelService.shared.enabled = mode == .builtin
        }
        refresh()
    }

    func configure(megabytes: Int, day: Int, pause: Bool) {
        if megabytes != allowance.megabytes { allowance.warned = 0 }
        allowance.megabytes = max(0, min(megabytes, 100_000_000))
        allowance.resetDay = min(31, max(1, day))
        allowance.period = VPNAllowance.start(.now, day: allowance.resetDay)
        allowance.pauseAtLimit = pause
        save()
        refresh()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(allowance) {
            UserDefaults.standard.set(data, forKey: "vpn.allowance")
        }
    }

    func refresh() {
        let tunnel = TunnelService.shared
        let link: VPNLink?
        var dns = ""
        switch mode {
        case .builtin:
            if tunnel.phase == .up, let name = tunnel.deviceName,
               let current = VPNLink.read(name), current.index == tunnel.deviceIndex,
               let resolver = tunnel.deviceDNS {
                link = current
                dns = resolver
            } else { link = nil }
        case .system: link = VPNLink.system()
        case .automatic, .off:
            link = EngineSettingsStore.shared.applied.vpnInterface.flatMap(VPNLink.read)
        }
        let previous = allowance
        let delta = link?.delta(from: lastLink) ?? (0, 0)
        lastLink = link
        if let level = allowance.record(delta.0, delta.1) {
            let content = UNMutableNotificationContent()
            content.title = "VPN allowance"
            content.body = allowance.exhausted ? "Transfers paused at your monthly limit." : "You’ve used \(level)% of your monthly limit."
            UNUserNotificationCenter.current().add(.init(identifier: "vpn.\(level)", content: content, trigger: nil))
        }
        if allowance != previous { save() }
        let strict = mode == .builtin || mode == .system
        let hold = (strict && (sleeping || link == nil)) || (allowance.exhausted && (strict || link != nil))
        let policy = Policy(mode: mode, name: strict ? link?.name ?? "" : "",
                            index: strict ? link?.index ?? 0 : 0, dns: dns, hold: hold)
        let changed = lastPolicy != policy
        if changed {
            generation += 1
            lastPolicy = policy
            verification = nil
            verifiedAt = nil
            device = link?.name
            blocked = hold || strict
            UserDefaults.standard.set(hold, forKey: "vpn.hold")
            TunnelProxy.updateGate(blocked: blocked, system: mode == .system ? link?.name : nil)
            if strict || hold {
                for boost in DownloadCenter.shared.boosts where boost.status != .done { boost.cancel() }
            }
            for file in DownloadCenter.shared.downloads { file.protectionChanged(blocked: blocked) }
        }
        if !strict && device != link?.name {
            generation += 1
            verification = nil
            verifiedAt = nil
            device = link?.name
        }
        guard let engine = EngineHolder.shared.current as? EmbeddedEngine, engine.isConnected else {
            lastEngine = nil
            if strict && !blocked {
                blocked = true
                TunnelProxy.updateGate(blocked: true, system: nil)
                for file in DownloadCenter.shared.downloads { file.protectionChanged(blocked: true) }
            }
            return
        }
        if !changed && !strict && lastEngine === engine && !pending && !hold && !updating { return }
        if updating { pending = true; lastEngine = nil; return }
        lastEngine = engine
        updating = true
        let version = generation
        Task {
            defer {
                updating = false
                if pending { pending = false; refresh() }
            }
            let refused = await engine.setProtection(policy)
            guard version == generation, strict, engine.isConnected,
                  EngineHolder.shared.current as? EmbeddedEngine === engine else { return }
            let stopped = hold || refused
            if stopped != blocked {
                blocked = stopped
                TunnelProxy.updateGate(blocked: stopped, system: mode == .system ? link?.name : nil)
                for file in DownloadCenter.shared.downloads { file.protectionChanged(blocked: stopped) }
            }
        }
    }

    func verify() async {
        guard !checking else { return }
        refresh()
        guard !blocked, let device, let link = VPNLink.read(device),
              let engine = EngineHolder.shared.current as? EmbeddedEngine,
              let policy = lastPolicy else {
            verification = "Waiting for a VPN interface and torrent engine."
            return
        }
        checking = true
        defer { checking = false }
        let version = generation
        let routeOK = await engine.checkProtection(device)
        let confirmed: Bool
        if mode == .builtin {
            confirmed = await IPLeakProbe.tunnelExitEcho().confirmed
        } else {
            var answers: [String] = []
            for host in ["https://api.ipify.org", "https://ifconfig.me/ip"] {
                guard let url = URL(string: host), let interface = await NetworkInterfaces.findNWInterface(named: device),
                      let (data, response) = try? await PinnedHTTP.send(URLRequest(url: url), via: interface, limit: 128, metered: true),
                      response.statusCode == 200, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      CProfileImport.inetAddressBytes(text) != nil else { continue }
                answers.append(text)
            }
            confirmed = answers.count == 2 && answers[0] == answers[1]
        }
        guard generation == version, policy == lastPolicy, !blocked, VPNLink.read(device)?.index == link.index else { return }
        verifiedAt = .now
        verification = routeOK && confirmed
            ? "Engine binding and HTTP exit confirmed. DNS leaks have not been independently tested."
            : "Couldn’t confirm both the engine binding and the HTTP exit."
    }
}
