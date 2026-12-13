// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network

enum SpeedTest {
    struct Result: Sendable {
        let downloadMbps: Double
        let uploadMbps: Double
        let interfaceLabel: String
    }

    private static let downloadBytes = 10_000_000
    private static let uploadBytes = 4_000_000
    private static let pinnedDownloadBytes = 1_000_000
    private static let pinnedUploadBytes = 500_000

    private static let maximumSamples = 6
    private static let targetSeconds = 2.5

    static func run(interfaceName: String? = nil, interfaceLabel: String? = nil) async throws -> Result {
        if let interfaceName, !interfaceName.isEmpty {
            return try await runPinned(
                interfaceName: interfaceName,
                interfaceLabel: interfaceLabel ?? interfaceName
            )
        }

        writeProbeLog("[stats] speed test started (default route)")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        var uploadRequest = URLRequest(url: URL(string: "https://speed.cloudflare.com/__up")!)
        uploadRequest.httpMethod = "POST"
        uploadRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let payload = Data(count: uploadBytes)

        let (session, download, upload) = try TunnelProxy.prepareSession(configuration) { session in
            let downloads = (0..<maximumSamples).map { _ in
                let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(downloadBytes)&id=\(UUID())")!
                return Transfer { complete in
                    session.downloadTask(with: url) { file, response, error in
                        let receivedBytes = try? file?.resourceValues(forKeys: [.fileSizeKey]).fileSize
                        let status = (response as? HTTPURLResponse)?.statusCode
                        complete(error, status == 200 && receivedBytes == downloadBytes)
                    }
                }
            }
            let uploads = (0..<maximumSamples).map { _ in
                Transfer { complete in
                    session.uploadTask(with: uploadRequest, from: payload) { _, response, error in
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        complete(error, (200..<300).contains(status))
                    }
                }
            }
            return (session, downloads, uploads)
        }
        defer { session.invalidateAndCancel() }

        let downloadMbps = try await measure(download, bytesPerSample: downloadBytes)
        let uploadMbps = try await measure(upload, bytesPerSample: uploadBytes)
        let tunnelActive = await MainActor.run { TunnelService.shared.enabled }
        let routeLabel = tunnelActive ? "WireGuard Tunnel" : "Default Route"
        return Result(downloadMbps: downloadMbps, uploadMbps: uploadMbps, interfaceLabel: routeLabel)
    }

    // MARK: - Interface-pinned NWConnection speed test (e.g. iPhone USB tether)

    private static func runPinned(interfaceName: String, interfaceLabel: String) async throws -> Result {
        let localIP = NetworkInterfaces.activeIPv4ByBSD()[interfaceName]
        let nwInterface = await NetworkInterfaces.findNWInterface(named: interfaceName)
        guard localIP != nil || nwInterface != nil else {
            throw NSError(domain: "Drift.SpeedTest", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Interface \(interfaceLabel) is not connected with an IP address."
            ])
        }
        writeProbeLog("[stats] speed test started pinned=\(interfaceName) ip=\(localIP ?? "-")")

        let downMbps = try await measurePinned(bytesPerSample: pinnedDownloadBytes) {
            try await pinnedDownloadSample(interface: nwInterface, localIP: localIP, bytes: pinnedDownloadBytes)
        }
        let payload = Data(count: pinnedUploadBytes)
        let upMbps = try await measurePinned(bytesPerSample: pinnedUploadBytes) {
            try await pinnedUploadSample(interface: nwInterface, localIP: localIP, payload: payload)
        }
        return Result(downloadMbps: downMbps, uploadMbps: upMbps, interfaceLabel: interfaceLabel)
    }

    private static func measurePinned(bytesPerSample: Int, sample: () async throws -> Double) async throws -> Double {
        var elapsed = 0.0
        var count = 0
        for _ in 0..<maximumSamples {
            elapsed += try await sample()
            count += 1
            if count >= 1, elapsed >= targetSeconds { break }
        }
        return Double(bytesPerSample * count) * 8 / 1_000_000 / max(elapsed, 0.001)
    }

    private static func pinnedDownloadSample(interface: NWInterface?, localIP: String?, bytes: Int) async throws -> Double {
        let req = "GET /__down?bytes=\(bytes)&id=\(UUID().uuidString) HTTP/1.1\r\n"
            + "Host: speed.cloudflare.com\r\n"
            + "Connection: close\r\n\r\n"
        return try await executePinnedHTTP(
            interface: interface,
            localIP: localIP,
            requestData: Data(req.utf8),
            expectedBodyBytes: bytes
        )
    }

    private static func pinnedUploadSample(interface: NWInterface?, localIP: String?, payload: Data) async throws -> Double {
        let header = "POST /__up HTTP/1.1\r\n"
            + "Host: speed.cloudflare.com\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Content-Length: \(payload.count)\r\n"
            + "Connection: close\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(payload)
        return try await executePinnedHTTP(
            interface: interface,
            localIP: localIP,
            requestData: packet,
            expectedBodyBytes: 0
        )
    }

    private static func executePinnedHTTP(
        interface: NWInterface?,
        localIP: String?,
        requestData: Data,
        expectedBodyBytes: Int
    ) async throws -> Double {
        try Task.checkCancellation()
        let params = NWParameters.tls
        if let interface {
            params.requiredInterface = interface
        } else if let localIP {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(localIP), port: 0)
        }
        params.prohibitedInterfaceTypes = []

        let connection = NWConnection(host: "speed.cloudflare.com", port: .https, using: params)
        let queue = DispatchQueue(label: "drift.speedtest.pinned.\(interface?.name ?? localIP ?? "if")")

        let deadline = Task {
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            connection.cancel()
        }
        defer { deadline.cancel(); connection.cancel() }

        let clock = ContinuousClock()
        let start = clock.now

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = ConnectionGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.tryFinish() { cont.resume() }
                case .failed(let err):
                    if gate.tryFinish() { cont.resume(throwing: err) }
                case .cancelled:
                    if gate.tryFinish() { cont.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 12) {
                if gate.tryFinish() {
                    cont.resume(throwing: URLError(.timedOut))
                }
            }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: requestData, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            })
        }

        var buffer = Data()
        var headerEndOffset: Int?
        let separator = Data("\r\n\r\n".utf8)

        while true {
            try Task.checkCancellation()
            let (chunk, isComplete) = try await receiveChunk(on: connection)
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
                if headerEndOffset == nil, let range = buffer.range(of: separator) {
                    headerEndOffset = range.upperBound
                    let headerStr = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    let statusLine = headerStr.split(separator: "\r\n", maxSplits: 1).first ?? ""
                    guard statusLine.contains(" 200") || statusLine.contains(" 204") else {
                        throw URLError(.badServerResponse)
                    }
                }
            }
            if let offset = headerEndOffset {
                let bodyCount = buffer.count - offset
                if expectedBodyBytes == 0 || bodyCount >= expectedBodyBytes || isComplete {
                    if expectedBodyBytes > 0 && bodyCount < expectedBodyBytes && isComplete {
                        throw URLError(.networkConnectionLost)
                    }
                    break
                }
            } else if isComplete {
                throw URLError(.badServerResponse)
            }
        }

        let components = start.duration(to: clock.now).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private static func receiveChunk(on connection: NWConnection) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (data, isComplete))
                }
            }
        }
    }

    private final class ConnectionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func tryFinish() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !done else { return false }
            done = true
            return true
        }
    }

    private static func measure(_ transfers: [Transfer], bytesPerSample: Int) async throws -> Double {
        var elapsed = 0.0
        var samples = 0
        for transfer in transfers {
            elapsed += try await transfer.measureSeconds()
            samples += 1
            if samples >= 1, elapsed >= targetSeconds { break }
        }
        return Double(bytesPerSample * samples) * 8 / 1_000_000 / max(elapsed, 0.001)
    }

    private struct Transfer {
        let task: URLSessionTask
        let completion: AsyncThrowingStream<Void, Error>

        init(makeTask: (@escaping @Sendable (Error?, Bool) -> Void) -> URLSessionTask) {
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: Void.self)
            completion = stream
            task = makeTask { error, success in
                if success, error == nil {
                    continuation.yield(())
                    continuation.finish()
                } else {
                    continuation.finish(throwing: error ?? URLError(.badServerResponse))
                }
            }
        }

        func measureSeconds() async throws -> Double {
            try Task.checkCancellation()
            let clock = ContinuousClock()
            let start = clock.now
            task.resume()
            var iterator = completion.makeAsyncIterator()
            guard try await iterator.next() != nil else { throw CancellationError() }
            let components = start.duration(to: clock.now).components
            return Double(components.seconds) + Double(components.attoseconds) / 1e18
        }
    }
}
