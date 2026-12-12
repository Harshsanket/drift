// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation
import IOKit
import IOKit.usb
import Network
import SystemConfiguration

struct NetworkInterfaceChoice: Identifiable, Hashable, Sendable {
    let id: String           // BSD name, e.g. "en0", "en5"
    let displayName: String  // e.g. "iPhone USB (en5)"
    let ipv4Address: String  // e.g. "172.20.10.2"
    let isTetherOrCellular: Bool
}

enum NetworkInterfaces {
    static func localNames() -> [String] {
        activeIPv4ByBSD().keys.sorted()
    }

    static func friendlyNamesByBSD() -> [String: String] {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return [:]
        }
        var map: [String: String] = [:]
        for iface in interfaces {
            if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
               let display = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                map[bsd] = display
            }
        }
        return map
    }

    /// Returns all active (UP + RUNNING) non-loopback, non-link-local IPv4
    /// addresses keyed by BSD interface name (e.g. "en0", "en5").
    static func activeIPv4ByBSD() -> [String: String] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [:] }
        defer { freeifaddrs(first) }
        var map: [String: String] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback,
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                        let name = String(cString: current.pointee.ifa_name)
                        if map[name] == nil { map[name] = ip }
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        return map
    }

    static func activeNWInterfaces() async -> [NWInterface] {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "drift.ifaces.monitor")
            let gate = ResumeGate()
            monitor.pathUpdateHandler = { path in
                let ifaces = path.availableInterfaces
                if gate.tryResume() {
                    monitor.cancel()
                    continuation.resume(returning: ifaces)
                }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.4) {
                if gate.tryResume() {
                    monitor.cancel()
                    continuation.resume(returning: [])
                }
            }
        }
    }

    static func activeChoices() async -> [NetworkInterfaceChoice] {
        let friendly = friendlyNamesByBSD()
        let ipv4Map = activeIPv4ByBSD()

        var choices: [NetworkInterfaceChoice] = []
        for (bsd, ip) in ipv4Map {
            // Skip virtual tunnel interfaces (utun*) for tether selection.
            if bsd.hasPrefix("utun") { continue }
            let rawLabel = friendly[bsd] ?? (bsd.hasPrefix("en") ? "USB / Ethernet" : bsd)
            let isTether = rawLabel.localizedCaseInsensitiveContains("iPhone")
                || rawLabel.localizedCaseInsensitiveContains("Tether")
                || rawLabel.localizedCaseInsensitiveContains("RNDIS")
                || rawLabel.localizedCaseInsensitiveContains("Cellular")
            choices.append(NetworkInterfaceChoice(
                id: bsd,
                displayName: "\(rawLabel) (\(bsd))",
                ipv4Address: ip,
                isTetherOrCellular: isTether
            ))
        }
        return choices.sorted {
            if $0.isTetherOrCellular != $1.isTetherOrCellular {
                return $0.isTetherOrCellular
            }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    static let tetherKitURL = URL(string: "https://github.com/XiaoMiku01/TetherKit")!

    private static let androidUSBVendorIDs: Set<Int> = [
        0x18d1, // Google / Pixel / Nexus
        0x04e8, // Samsung
        0x2a70, // OnePlus
        0x2717, // Xiaomi
        0x2970, // Nothing
        0x22b8, // Motorola
        0x0fce, // Sony
        0x1004, // LG
        0x12d1, // Huawei
        0x22d9, // Oppo / Realme
        0x0b05, // Asus
        0x0e8d, // MediaTek
    ]

    /// Inspects USB device registry for a connected Android phone so Connection
    /// Booster can surface the TetherKit driver notice when no tether network
    /// interface is active.
    static func connectedAndroidUSBDeviceName() -> String? {
        guard let matching = IOServiceMatching("IOUSBHostDevice") ?? IOServiceMatching("IOUSBDevice") else {
            return nil
        }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            let vendor = (IORegistryEntryCreateCFProperty(service, "idVendor" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
            let product = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
                ?? (IORegistryEntryCreateCFProperty(service, "kUSBProductString" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String)
            if let vendor, androidUSBVendorIDs.contains(vendor) {
                return product ?? "Android USB device"
            }
            if let product {
                let lower = product.lowercased()
                if lower.contains("android") || lower.contains("pixel") || lower.contains("galaxy")
                    || lower.contains("oneplus") || lower.contains("xiaomi") || lower.contains("rndis") {
                    return product
                }
            }
        }
        return nil
    }

    static func findNWInterface(named bsdName: String) async -> NWInterface? {
        let all = await activeNWInterfaces()
        return all.first { $0.name == bsdName }
    }

    private final class ResumeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        func tryResume() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return false }
            resumed = true
            return true
        }
    }
}
