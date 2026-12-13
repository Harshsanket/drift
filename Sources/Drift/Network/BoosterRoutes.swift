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
    var selected = Set(UserDefaults.standard.stringArray(forKey: key) ?? []) {
        didSet {
            UserDefaults.standard.set(Array(selected), forKey: Self.key)
            TunnelProxy.cancelPinned()
        }
    }
    private var cursor = 0
    private var interfaceSnapshot: (date: Date, interfaces: [NWInterface], choices: [NetworkInterfaceChoice])?
    private var samples: [String: [(Date, Int)]] = [:]
    private var failedUntil: [String: Date] = [:]

    func record(_ count: Int, on name: String) {
        let now = Date()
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
        let outgoing = EngineSettingsStore.shared.applied.outgoingInterface
        let binding = Set(outgoing.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        let requested = settings.enabled ? selected : []
        guard !TunnelProxy.isRequired, !requested.isEmpty || !binding.isEmpty else { return nil }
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
        let names = try Self.eligible(selection: requested, binding: binding,
            active: permitted.intersection(interfaces.map(\.name)))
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
            let response = try await PinnedHTTP.send(request, via: interface, limit: limit,
                metered: BoosterSettings.shared.allowCellular, headersOnly: headersOnly, spool: spool)
            record(response.0.count, on: interface.name)
            return response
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
                     metered: Bool, headersOnly: Bool = false, spool: Bool = false) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let host = url.host, let scheme = url.scheme?.lowercased(),
              ["http","https"].contains(scheme), url.user == nil, url.password == nil,
              let rawPort = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)),
              let port = NWEndpoint.Port(rawValue: rawPort) else { throw URLError(.badURL) }
        let parameters: NWParameters = scheme == "https" ? .tls : .tcp
        parameters.requiredInterface = interface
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
        let token = try TunnelProxy.registerPinned(connection)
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
                if response == nil {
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
