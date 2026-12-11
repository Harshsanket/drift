// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network
import Observation

/// Checks the Mac's internet access independently of Drift's app-specific relay.
@MainActor
@Observable
final class InternetReachability {
    enum Status {
        case checking, online, offline

        var label: String {
            switch self {
            case .checking: "Checking internet connection"
            case .online: "Connected to the internet"
            case .offline: "Internet connection unavailable"
            }
        }
    }

    private(set) var status: Status = .checking

    func monitorConnection() async {
        let monitor = NWPathMonitor()
        let (paths, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            continuation.yield(path.status == .satisfied)
        }
        monitor.start(queue: DispatchQueue(label: "drift.internet-reachability"))
        defer {
            continuation.finish()
            monitor.cancel()
        }

        var probe: Task<Void, Never>?
        defer { probe?.cancel() }
        for await hasPath in paths {
            probe?.cancel()
            guard hasPath else {
                status = .offline
                continue
            }
            status = .checking
            probe = Task {
                while !Task.isCancelled {
                    let online = await Self.checkInternet()
                    guard !Task.isCancelled else { return }
                    status = online ? .online : .offline
                    do {
                        try await Task.sleep(for: online ? .seconds(60) : .seconds(15))
                    } catch {
                        return
                    }
                }
            }
        }
    }

    nonisolated static func checkInternet(
        configuration: URLSessionConfiguration = .ephemeral
    ) async -> Bool {
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://captive.apple.com/hotspot-detect.html")!
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
                return false
            }
            var body = Data()
            for try await byte in bytes {
                guard body.count < 512 else { return false }
                body.append(byte)
            }
            return String(decoding: body, as: UTF8.self).lowercased().contains("<title>success</title>")
        } catch {
            return false
        }
    }
}
