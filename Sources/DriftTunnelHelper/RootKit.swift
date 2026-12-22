// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Root operations for the private utun device. The daemon creates the
/// device itself (its C fallback path succeeds in an elevated helper).
/// This file configures that device for interface-bound relay connections.

enum HelperError: Error, CustomStringConvertible, LocalizedError {
    case ioctlFailed(Int32, String)
    case scopedRouteFailed(Int32)
    case daemonStart(Int32)
    case noTunnel
    case profileBad(String)
    case notRoot

    var description: String {
        switch self {
        case .ioctlFailed(let code, let call): "ioctl[\(call)] failed \(code)"
        case .scopedRouteFailed(let code): "tunnel route failed (exit \(code))"
        case .daemonStart(let code): "daemon start failed \(code)"
        case .noTunnel: "tunnel device did not appear"
        case .profileBad(let detail): "profile parse failed: \(detail)"
        case .notRoot: "helper must run as root"
        }
    }

    var errorDescription: String? { description }
}

struct TunnelDevice: Hashable, Sendable {
    let name: String
    let interfaceIndex: UInt32
    var dnsServers: [String] = []
}

enum RootKit {
    struct IPv4Setup: Sendable {
        let address: String
        let prefix: UInt8
        var dnsServers: [String] = []
    }

    enum RouteClass: Sendable {
        case loopback
        case privateLAN
        case global
    }

    static func bypassClass(host: String) -> RouteClass {
        if host == "localhost" || host == "::1" { return .loopback }
        if let bytes = numericBytes(host) {
            if bytes[0] == 127 { return .loopback }
            if bytes[0] == 10 { return .privateLAN }
            if bytes[0] == 172 && (bytes[1] & 0xf0) == 16 { return .privateLAN }
            if bytes[0] == 192 && bytes[1] == 168 { return .privateLAN }
            if bytes[0] == 169 && bytes[1] == 254 { return .privateLAN }
        }
        return .global
    }

    static func numericBytes(_ host: String) -> [UInt8]? {
        var addr = in_addr()
        guard inet_pton(AF_INET, host, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0.prefix(4)) }
    }

    static func currentUTunInterfaces() -> Set<String> {
        var names: Set<String> = []
        var ifap: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifap) == 0, let head = ifap else { return names }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let node = cursor {
            if let name = node.pointee.ifa_name {
                let text = String(cString: name)
                if text.hasPrefix("utun") { names.insert(text) }
            }
            cursor = node.pointee.ifa_next
        }
        return names
    }

    static func discoverNewUTun(known: Set<String>, timeout: TimeInterval) async throws -> TunnelDevice {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = currentUTunInterfaces()
            let candidates = current.subtracting(known)
            guard candidates.count <= 1 else { throw HelperError.noTunnel }
            if let added = candidates.first {
                return TunnelDevice(name: added, interfaceIndex: if_nametoindex(added))
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw HelperError.noTunnel
    }

    /// Extracts the first IPv4 address+prefix from a serialized profile
    /// payload. WireGuard modules always carry interface addresses;
    /// OpenVPN modules generally don't (addr comes from the server push),
    /// in which case supplying a static `ifconfig` directive client-side
    /// or falling back to the placeholder below is required.
    static func extractIPv4(fromProfilePayload data: Data) throws -> IPv4Setup {
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let modules = object["modules"] as? [[String: Any]]
        else {
            throw HelperError.profileBad("modules missing")
        }
        for module in modules {
            guard module["type"] as? String == "WireGuard" else { continue }
            guard
                let value = module["value"] as? [String: Any],
                let configuration = value["configuration"] as? [String: Any],
                let interface = configuration["interface"] as? [String: Any],
                let addresses = interface["addresses"] as? [String]
            else { continue }
            for address in addresses {
                let parts = address.split(separator: "/")
                guard parts.count >= 1 else { continue }
                var prefix: UInt8 = 32
                if parts.count >= 2, let parsed = UInt8(parts[1]) { prefix = parsed }
                if numericBytes(String(parts[0])) != nil {
                    let dns = interface["dns"] as? [String: Any]
                    let servers = (dns?["servers"] as? [String] ?? []).filter {
                        guard let ip = numericBytes($0) else { return false }
                        return ip[0] != 0 && ip[0] != 127 && ip[0] < 224
                    }
                    return IPv4Setup(address: String(parts[0]), prefix: prefix,
                                     dnsServers: Array(servers.prefix(2)))
                }
            }
        }
        throw HelperError.profileBad("no IPv4 address in WireGuard profile")
    }

    /// Placeholder address for OpenVPN profiles whose tunnel IP is pushed
    /// by the server (no static `ifconfig` directive). Egress binds to the
    /// utun interface regardless of source address; the placeholder only
    /// gives the kernel something to emit from.
    static let placeholderSetup = IPv4Setup(address: "10.222.58.2", prefix: 32)

    /// Darwin's `_IOW('i', 26, struct ifaliasreq)` is unavailable in Swift.
    private static let siocaifaddr: u_long = 0x8000_691a | (u_long(MemoryLayout<ifaliasreq>.size) << 16)

    static func assignIPv4(device: TunnelDevice, setup: IPv4Setup) throws {
        guard getuid() == 0 else { throw HelperError.notRoot }
        var address = in_addr()
        guard inet_pton(AF_INET, setup.address, &address) == 1, setup.prefix <= 32 else {
            throw HelperError.profileBad("invalid tunnel IPv4 address or prefix")
        }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw HelperError.ioctlFailed(errno, "open") }
        defer { close(fd) }

        var request = ifaliasreq()
        withUnsafeMutableBytes(of: &request.ifra_name) { name in
            name.copyBytes(from: device.name.utf8.prefix(name.count - 1))
        }
        request.ifra_addr = ipv4SocketAddress(address)
        // utun is point-to-point. Use the local address as its peer address.
        request.ifra_broadaddr = request.ifra_addr
        let mask = UInt32.max << (32 - Int(setup.prefix))
        request.ifra_mask = ipv4SocketAddress(in_addr(s_addr: mask.bigEndian))

        let result = ioctl(fd, siocaifaddr, &request)
        guard result == 0 else {
            throw HelperError.ioctlFailed(errno, "SIOCAIFADDR")
        }
    }

    private static func ipv4SocketAddress(_ address: in_addr) -> sockaddr {
        var socketAddress = sockaddr_in()
        socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socketAddress.sin_family = UInt8(AF_INET)
        socketAddress.sin_addr = address
        return withUnsafeBytes(of: socketAddress) { $0.load(as: sockaddr.self) }
    }

    /// The kernel removes this interface-scoped route when the utun closes.
    static func installScopedRoute(device: TunnelDevice) throws {
        let route = Process()
        route.executableURL = URL(fileURLWithPath: "/sbin/route")
        route.arguments = ["-n", "add", "-inet", "-ifscope", device.name, "default", "-interface", device.name]
        route.standardOutput = FileHandle.nullDevice
        route.standardError = FileHandle.nullDevice
        try route.run()
        route.waitUntilExit()
        guard route.terminationStatus == 0 else {
            throw HelperError.scopedRouteFailed(route.terminationStatus)
        }
    }
}
