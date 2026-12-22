// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network
import Observation

struct StreamBudget {
    let maximum: Int
    let automatic: Bool
    private(set) var available: Int
    private var successes = 0

    init(maximum: Int, automatic: Bool) {
        self.maximum = max(1, maximum)
        self.automatic = automatic
        available = automatic ? min(2, self.maximum) : self.maximum
    }

    mutating func update(backPressure: Bool) {
        guard automatic else { return }
        if backPressure {
            available = max(1, available / 2)
            successes = 0
        } else {
            successes += 1
            if successes >= available {
                available = min(maximum, available + 1)
                successes = 0
            }
        }
    }
}

@MainActor @Observable
final class BoosterRoutes {
    static let shared = BoosterRoutes()
    private static let key = "booster.selectedRoutes"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selected = Set(defaults.stringArray(forKey: Self.key) ?? [])
        profiles = defaults.dictionary(forKey: "routeProfiles") as? [String:[String]] ?? [:]
        caps = [:]
        budgets = defaults.dictionary(forKey: "routeBudgets") as? [String:Int] ?? [:]
        usage = defaults.dictionary(forKey: "routeUsage") as? [String:Int] ?? [:]
        day = defaults.object(forKey: "routeDay") as? Date
    }
    var selected: Set<String> {
        didSet {
            defaults.set(Array(selected), forKey: Self.key)
            TunnelProxy.cancelPinned()
        }
    }
    var profiles: [String:[String]] {
        didSet { defaults.set(profiles, forKey: "routeProfiles") }
    }
    var caps: [String:Int] {
        didSet { defaults.set(caps, forKey: "routeCaps") }
    }
    var budgets: [String:Int] {
        didSet { defaults.set(budgets, forKey: "routeBudgets") }
    }
    private var deadlines = [String:Date]()
    @ObservationIgnored private var usage: [String:Int]
    private var day: Date?
    private var flush: Task<Void,Never>?

    func used(_ name: String, at now: Date) -> Int {
        day == Calendar.current.startOfDay(for: now) ? usage[name, default: 0] : 0
    }

    func exhausted(_ name: String) -> Bool {
        let mb = budgets[name, default: 0]
        return mb > 0 && used(name, at: .now) / 1_000_000 >= mb
    }

    func charge(_ count: Int, on name: String) async throws {
        guard count > 0 else { return }
        let today = Calendar.current.startOfDay(for: .now)
        if today != day { day = today; usage.removeAll() }
        let blocked = exhausted(name)
        usage[name, default: 0] += count
        record(count, on: name)
        if flush == nil || exhausted(name) {
            defaults.set(usage, forKey: "routeUsage")
            defaults.set(today, forKey: "routeDay")
            if flush == nil {
                flush = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self else { return }
                    defaults.set(usage, forKey: "routeUsage")
                    defaults.set(day, forKey: "routeDay")
                    flush = nil
                }
            }
        }
        if blocked { throw DownloadError.budgetReached }
        let cap = caps[name, default: 0]
        if cap > 0 {
            let now = Date()
            let end = max(now, deadlines[name] ?? now).addingTimeInterval(Double(count) / Double(cap) / 125000)
            deadlines[name] = end
            try await Task.sleep(for: .seconds(end.timeIntervalSince(now)))
        }
    }

    private var cursor = 0
    private var interfaceSnapshot: (date: Date, interfaces: [NWInterface], choices: [NetworkInterfaceChoice])?
    @ObservationIgnored private var samples: [String: [(Date, Int)]] = [:]
    private var failedUntil: [String: Date] = [:]

    func record(_ count: Int, on name: String) {
        let now = Date()
        if let last = samples[name]?.last, now.timeIntervalSince(last.0) < 0.1 {
            let index = samples[name]!.count - 1
            samples[name]![index].1 += count
            return
        }
        samples[name, default: []].removeAll { now.timeIntervalSince($0.0) > 2 }
        samples[name, default: []].append((now, count))
    }

    func rate(_ name: String, at date: Date) -> Int64 {
        Int64((samples[name] ?? []).filter { date.timeIntervalSince($0.0) <= 2 }
            .reduce(0) { $0 + $1.1 }) / 2
    }

    static func eligible(selection: Set<String>, binding: Set<String>, active: Set<String>) throws -> [String] {
        guard !selection.isEmpty || !binding.isEmpty else { return [] }
        let requested = selection.isEmpty ? binding : selection
        let permitted = binding.isEmpty ? requested : requested.intersection(binding)
        let online = permitted.intersection(active)
        guard !online.isEmpty else { throw DownloadError.routeUnavailable }
        return online.sorted()
    }

    private func route() async throws -> NWInterface? {
        let settings = BoosterSettings.shared
        guard !TunnelProxy.isBlocked else { throw DownloadError.routeUnavailable }
        if VPNProtection.shared.mode == .system {
            guard let name = TunnelProxy.systemInterface,
                  let interface = await NetworkInterfaces.findNWInterface(named: name),
                  !TunnelProxy.isBlocked, name == TunnelProxy.systemInterface else {
                throw DownloadError.routeUnavailable
            }
            return interface
        }
        let outgoing = EngineSettingsStore.shared.applied.outgoingInterface
        let binding = Set(outgoing.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        let requested = settings.enabled ? selected : []
        guard !TunnelProxy.isRequired, !requested.isEmpty || !binding.isEmpty else { return nil }
        // Tunnel adapters are intentionally absent from the tether picker.
        // Resolve an explicitly bound one separately, never as an unbound request.
        if let vpn = EngineSettingsStore.shared.applied.vpnInterface {
            let available = await NetworkInterfaces.activeNWInterfaces()
            guard outgoing == EngineSettingsStore.shared.applied.outgoingInterface,
                  !TunnelProxy.isRequired,
                  NetworkInterfaces.activeIPv4ByBSD()[vpn] != nil,
                  let interface = available.first(where: { $0.name == vpn }) else {
                throw DownloadError.routeUnavailable
            }
            return interface
        }
        let interfaces: [NWInterface]
        let online: [NetworkInterfaceChoice]
        if let snapshot = interfaceSnapshot, Date().timeIntervalSince(snapshot.date) < 1 {
            interfaces = snapshot.interfaces
            online = snapshot.choices
        } else {
            interfaces = await NetworkInterfaces.activeNWInterfaces()
            online = await NetworkInterfaces.activeChoices()
            interfaceSnapshot = (.now, interfaces, online)
        }
        let permitted = Set(online.filter { settings.allowCellular || !$0.isTetherOrCellular }.map(\.id))
        let onlineNames = try Self.eligible(selection: requested, binding: binding,
            active: permitted.intersection(interfaces.map(\.name)))
        let names = onlineNames.filter { !exhausted($0) }
        guard !names.isEmpty else { throw DownloadError.budgetReached }
        guard outgoing == EngineSettingsStore.shared.applied.outgoingInterface,
              requested == (settings.enabled ? selected : []), !TunnelProxy.isRequired else {
            throw DownloadError.routeUnavailable
        }
        let ready = names.filter { (failedUntil[$0] ?? .distantPast) <= Date() }
        let choices = ready.isEmpty ? names : ready
        let name = choices[cursor % choices.count]
        cursor &+= 1
        guard let result = interfaces.first(where: { $0.name == name }) else { throw DownloadError.routeUnavailable }
        return result
    }

    /// Nil means the registered URLSession owns the system or Privacy Shield route.
    func pinned(_ request: URLRequest, limit: Int, headersOnly: Bool = false, spool: Bool = false) async throws -> (Data, HTTPURLResponse)? {
        guard let interface = try await route() else { return nil }
        do {
            return try await PinnedHTTP.send(request, via: interface, limit: limit,
                metered: BoosterSettings.shared.allowCellular, headersOnly: headersOnly, spool: spool)
        } catch {
            interfaceSnapshot = nil
            failedUntil[interface.name] = Date().addingTimeInterval(5)
            throw error
        }
    }
}

/// Strict single-response HTTP/1.1 for selected interfaces. Never retry a bound
/// request over the default route. TLS trust and host validation belong to Network.
enum PinnedHTTP {
    static func send(_ request: URLRequest, via interface: NWInterface, limit: Int,
                     metered: Bool, headersOnly: Bool = false, spool: Bool = false, meter: BoosterRoutes? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let host = url.host, let scheme = url.scheme?.lowercased(),
              ["http","https"].contains(scheme), url.user == nil, url.password == nil,
              let rawPort = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)),
              let port = NWEndpoint.Port(rawValue: rawPort) else { throw URLError(.badURL) }
        let accounting = await MainActor.run { meter ?? BoosterRoutes.shared }
        let parameters: NWParameters = scheme == "https" ? .tls : .tcp
        parameters.requiredInterface = interface
        if SessionSettingsPayload.isVPNAdapter(interface.name) {
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        }
        parameters.prohibitExpensivePaths = !metered
        parameters.prohibitConstrainedPaths = !metered
        let connection = NWConnection(host: .init(host), port: port, using: parameters)
        let method = request.httpMethod == "HEAD" ? "HEAD" : "GET"
        let path = url.path(percentEncoded: true)
        let target = (path.isEmpty ? "/" : path) + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
        var lines = ["\(method) \(target) HTTP/1.1", "Host: " + host + (url.port.map { ":\($0)" } ?? ""),
                     "Connection: close", "Accept-Encoding: identity"]
        for key in ["Range", "If-Range"] {
            if let value = request.value(forHTTPHeaderField: key) { lines.append(key + ": " + value) }
        }
        guard !lines.contains(where: { $0.contains("\r") || $0.contains("\n") }) else { throw URLError(.badURL) }
        let wire = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        let token = try TunnelProxy.registerPinned(connection, via: interface.name)
        defer { connection.cancel(); TunnelProxy.unregisterPinned(token) }
        // Time out stalled I/O, not an entire large or deliberately paced file.
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watchdog.setEventHandler { connection.cancel() }
        watchdog.schedule(deadline: .now() + 30)
        watchdog.resume()
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            connection.start(queue: .global(qos: .utility))
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                connection.send(content: wire, completion: .contentProcessed { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                })
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var output: FileHandle?
            if spool {
                guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw DownloadError.diskFull }
                output = try FileHandle(forWritingTo: temp)
            }
            defer {
                if spool {
                    try? output?.close()
                    try? FileManager.default.removeItem(at: temp)
                }
            }
            var received = 0
            var data = Data()
            var response: HTTPURLResponse?
            while true {
                watchdog.schedule(deadline: .now() + 30)
                let (part, done): (Data?, Bool) = try await withCheckedThrowingContinuation { c in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                        if let error { c.resume(throwing: error) } else { c.resume(returning: (data, done)) }
                    }
                }
                if let part { data.append(part) }
                let readingHeaders = response == nil
                if readingHeaders {
                    guard let divider = data.range(of: Data("\r\n\r\n".utf8)) else {
                        guard !done, data.count < 65536 else { throw URLError(.badServerResponse) }
                        continue
                    }
                    let header = String(decoding: data[..<divider.lowerBound], as: UTF8.self)
                    let fields = header.components(separatedBy: "\r\n")
                    guard let code = fields.first?.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
                        throw URLError(.badServerResponse)
                    }
                    var values: [String:String] = [:]
                    for line in fields.dropFirst() {
                        guard let colon = line.firstIndex(of: ":") else { continue }
                        values[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    }
                    guard values["transfer-encoding"] == nil else { throw DownloadError.rangeRejected }
                    response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: values)
                    data = Data(data[divider.upperBound...])
                }
                if headersOnly, let response { return (Data(), response) }
                guard let response, data.count <= limit - received else { throw DownloadError.rangeRejected }
                watchdog.schedule(deadline: .distantFuture)
                try await accounting.charge(readingHeaders ? data.count : part?.count ?? 0, on: interface.name)
                if let output {
                    watchdog.schedule(deadline: .distantFuture)
                    try await PowerManagementManager.shared.paceHTTP(bytes: Int64(data.count))
                    try output.write(contentsOf: data)
                    received += data.count
                    data.removeAll(keepingCapacity: true)
                }
                if method == "HEAD" || done || received + data.count == response.expectedContentLength {
                    if let output {
                        try output.synchronize()
                        return (try Data(contentsOf: temp, options: .alwaysMapped), response)
                    }
                    return (data, response)
                }
            }
        } onCancel: { connection.cancel() }
    }
}

final class RangeResponseGuard: NSObject, URLSessionDataDelegate {
    let limit: Int64
    init(limit: Int64) { self.limit = limit }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.expectedContentLength == limit else { return .cancel }
        return .allow
    }
}
