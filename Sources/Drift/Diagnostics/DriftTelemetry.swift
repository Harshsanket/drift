// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MetricKit
import Observation
@preconcurrency import Sentry

@MainActor
@Observable
final class DriftTelemetry {
    enum UsageEvent: String, Codable {
        case appSessionEnded = "app_session_ended"
        case pluginStatus = "plugin_status"
        case metricKitReport = "metrickit_report"
        case unexpectedShutdown = "unexpected_shutdown"
        case diagnosticReport = "diagnostic_report"
    }

    private struct UsageRecord: Codable {
        let id: UUID
        let date: Date
        let event: UsageEvent
        let detail: String?
        let appVersion: String
        let build: String
        let osMajor: Int
        let osVersion: String
        let arch: String
        let metrics: [String: Double]?

        enum CodingKeys: String, CodingKey {
            case id, date, event, detail, appVersion, build, osMajor, osVersion, arch, metrics
        }

        init(event: UsageEvent, detail: String?, metrics: [String: Double]? = nil) {
            id = UUID()
            date = .now
            self.event = event
            self.detail = detail
            appVersion = LaunchPresentation.version
            build = LaunchPresentation.build
            let os = ProcessInfo.processInfo.operatingSystemVersion
            osMajor = os.majorVersion
            osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            #if arch(arm64)
            arch = "arm64"
            #else
            arch = "x86_64"
            #endif
            self.metrics = metrics
        }
    }

    static let shared = DriftTelemetry()
    private static let usageKey = "telemetry.shareUsage"
    nonisolated fileprivate static let diagnosticsKey = "telemetry.shareDiagnostics"
    private static let queueKey = "telemetry.pendingUsage"
    private static let identityKey = "telemetry.usageIdentity"
    private static let diagnosticsQueueKey = "telemetry.pendingDiagnostics"
    private static let diagnosticsIdentityKey = "telemetry.diagnosticsIdentity"
    private static let sessionKey = "telemetry.openBuild"
    private static let telemetryURL: URL? = {
        let value = Bundle.main.object(forInfoDictionaryKey: "DriftTelemetryURL") as? String
            ?? ProcessInfo.processInfo.environment["DRIFT_TELEMETRY_URL"]
        guard let value, let url = URL(string: value),
              url.scheme == "https", url.host != nil, url.path == "/telemetry",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return url
    }()

    var usageAvailable: Bool { Self.telemetryURL != nil }

    private let defaults = UserDefaults.standard
    private let sentryDSN: String? = {
        let candidate = Bundle.main.object(forInfoDictionaryKey: "DriftSentryDSN") as? String
            ?? ProcessInfo.processInfo.environment["DRIFT_SENTRY_DSN"]
        guard let candidate, let url = URL(string: candidate),
              url.scheme == "https", url.host != nil, url.user?.isEmpty == false else { return nil }
        return candidate
    }()

    private(set) var usageEnabled = UserDefaults.standard.bool(forKey: usageKey)
    private(set) var diagnosticsEnabled = false
    private var usageTask: Task<Void, Never>?
    private var usageGeneration = 0
    private var pending: [UsageRecord] = []
    private var diagnosticsTask: Task<Void, Never>?
    private var diagnosticsGeneration = 0
    private var pendingDiagnostics: [UsageRecord] = []
    private var sentrySession: URLSession?
    private var started = false
    private var sessionStart: Date?
    private var metricKitSubscriber: MetricKitSubscriber?
    private var sessionPhase = "launch"
    private var timeline: [String] = []
    private var engineStartAttempts = 0
    private var engineStartFailures = 0
    private var engineIPCDisconnects = 0
    private var engineUnexpectedExits = 0
    private var engineSignalExits = 0
    private var engineRecoveries = 0
    private var lastEngineReadySeconds: Double?
    private var lastEngineRecoverySeconds: Double?
    private var diagnosticCounts: [String: Int] = [:]

    var diagnosticsAvailable: Bool { sentryDSN != nil || usageAvailable }
    var feedbackAvailable: Bool { sentryDSN != nil }

    func start() {
        guard !started else { return }
        started = true
        sessionStart = .now
        let subscriber = MetricKitSubscriber()
        MXMetricManager.shared.add(subscriber)
        metricKitSubscriber = subscriber
        if usageEnabled, let data = defaults.data(forKey: Self.queueKey) {
            pending = (try? JSONDecoder().decode([UsageRecord].self, from: data)) ?? []
            persistQueue()
            flushUsage()
        }
        if defaults.bool(forKey: Self.diagnosticsKey), diagnosticsAvailable {
            diagnosticsEnabled = true
            if let data = defaults.data(forKey: Self.diagnosticsQueueKey) {
                pendingDiagnostics = (try? JSONDecoder().decode([UsageRecord].self, from: data)) ?? []
            }
            let lastBuild = defaults.string(forKey: Self.sessionKey)
            let lastPhase = defaults.string(forKey: "telemetry.openPhase")
            if let lastBuild {
                enqueueDiagnostic(.unexpectedShutdown, detail: "build:\(lastBuild)|phase:\(lastPhase ?? "unknown")", metrics: nil)
            }
            startSentry(previousBuild: lastBuild, previousPhase: lastPhase)
            writeSession()
            if sentryDSN != nil {
                SentrySDK.metrics.count("drift.app.launch")
            }
            persistDiagnosticsQueue()
            flushDiagnostics()
        }
    }

    func setUsageEnabled(_ enabled: Bool) {
        guard usageAvailable || !enabled, usageEnabled != enabled else { return }
        usageEnabled = enabled
        defaults.set(enabled, forKey: Self.usageKey)
        if enabled {
            flushUsage()
        } else {
            usageGeneration += 1
            usageTask?.cancel()
            usageTask = nil
            pending.removeAll()
            defaults.removeObject(forKey: Self.queueKey)
            defaults.removeObject(forKey: Self.identityKey)
        }
    }

    func recordPluginStatus(plugin: String, status: String) {
        enqueueUsage(.pluginStatus, detail: "\(plugin):\(status)", metrics: nil)
    }

    func recordMetricKit(summary: String, metrics: [String: Double]) {
        guard diagnosticsEnabled else { return }
        enqueueDiagnostic(.metricKitReport, detail: summary, metrics: metrics)
        if sentryDSN != nil {
            for (key, value) in metrics {
                SentrySDK.metrics.distribution("drift.metrickit.\(key)", value: value)
            }
        }
    }

    private func enqueueUsage(_ event: UsageEvent, detail: String?, metrics: [String: Double]?) {
        guard usageAvailable, usageEnabled else { return }
        let record = UsageRecord(event: event, detail: detail, metrics: metrics)
        pending.append(record)
        persistQueue()
        flushUsage()
    }

    private func enqueueDiagnostic(_ event: UsageEvent, detail: String?, metrics: [String: Double]?) {
        guard usageAvailable, diagnosticsEnabled else { return }
        let record = UsageRecord(event: event, detail: detail, metrics: metrics)
        pendingDiagnostics.append(record)
        persistDiagnosticsQueue()
        flushDiagnostics()
    }

    func setDiagnosticsEnabled(_ enabled: Bool) {
        guard diagnosticsAvailable || !enabled, enabled != diagnosticsEnabled else { return }
        diagnosticsEnabled = enabled
        defaults.set(enabled, forKey: Self.diagnosticsKey)
        if enabled {
            startSentry()
            writeSession()
            flushDiagnostics()
        } else {
            diagnosticsGeneration += 1
            diagnosticsTask?.cancel()
            diagnosticsTask = nil
            pendingDiagnostics.removeAll()
            defaults.removeObject(forKey: Self.diagnosticsQueueKey)
            defaults.removeObject(forKey: Self.diagnosticsIdentityKey)
            sentrySession?.invalidateAndCancel()
            sentrySession = nil
            if sentryDSN != nil {
                SentrySDK.close()
            }
            defaults.removeObject(forKey: Self.sessionKey)
            defaults.removeObject(forKey: "telemetry.openPhase")
            try? FileManager.default.removeItem(at: sentryCache)
        }
    }

    func stage(_ stage: String) {
        sessionPhase = stage
        if diagnosticsEnabled { writeSession() }
    }

    func markCleanExit() {
        if let sessionStart {
            let duration = max(0, Date.now.timeIntervalSince(sessionStart))
            let stats = AppStats.shared
            enqueueUsage(.appSessionEnded, detail: nil, metrics: [
                "duration_seconds": duration,
                "downloaded_bytes": Double(stats.sessionReceivedBytes),
                "uploaded_bytes": Double(stats.sessionSentBytes),
                "booster_bytes": Double(stats.sessionBoosterBytes),
            ])
            self.sessionStart = nil
        }
        if diagnosticsEnabled, engineStartAttempts > 0 || !diagnosticCounts.isEmpty {
            var stability: [String: Double] = [
                "engine_start_attempts": Double(engineStartAttempts),
                "engine_start_failures": Double(engineStartFailures),
                "engine_ipc_disconnects": Double(engineIPCDisconnects),
                "engine_unexpected_exits": Double(engineUnexpectedExits),
                "engine_signal_exits": Double(engineSignalExits),
                "engine_recoveries": Double(engineRecoveries),
                "diagnostic_error_count": Double(diagnosticCounts.values.reduce(0, +)),
            ]
            if let ready = lastEngineReadySeconds { stability["engine_ready_seconds"] = ready }
            if let recovery = lastEngineRecoverySeconds { stability["engine_recovery_seconds"] = recovery }
            if let uptime = EmbeddedEngine.shared.engineStatistics()?.uptimeSeconds, uptime > 0 {
                stability["engine_uptime_seconds"] = Double(uptime)
            }
            enqueueDiagnostic(.diagnosticReport, detail: "engine_session_stability", metrics: stability)
        }
        defaults.removeObject(forKey: Self.sessionKey)
        defaults.removeObject(forKey: "telemetry.openPhase")
    }

    func diagnostic(
        _ code: String,
        failure: Bool = true,
        exitStatus: Int32? = nil,
        metrics extraMetrics: [String: Double]? = nil
    ) {
        timeline.append(code)
        if timeline.count > 12 { timeline.removeFirst() }
        switch code {
        case "engine_start_attempt": engineStartAttempts += 1
        case "engine_start_failed": engineStartFailures += 1
        case "engine_ipc_disconnected": engineIPCDisconnects += 1
        case "engine_unexpected_exit": engineUnexpectedExits += 1
        case "engine_terminated_by_signal": engineSignalExits += 1
        case "engine_recovered": engineRecoveries += 1
        default: break
        }
        guard diagnosticsEnabled else { return }
        if failure {
            let countKey = exitStatus.map { "\(code):\($0)" } ?? code
            let seen = diagnosticCounts[countKey, default: 0]
            diagnosticCounts[countKey] = seen + 1
            if seen < 3 {
                var metrics = extraMetrics ?? [:]
                if let exitStatus { metrics["exit_status"] = Double(exitStatus) }
                enqueueDiagnostic(
                    .diagnosticReport,
                    detail: code,
                    metrics: metrics.isEmpty ? nil : metrics
                )
            }
        }
        guard sentryDSN != nil else { return }
        SentrySDK.metrics.count("drift.operation", value: 1, options: .init(attributes: ["outcome": code]))
        if failure {
            let event = Event(level: .warning)
            event.message = SentryMessage(formatted: code)
            if let exitStatus { event.tags = ["exit_status": String(exitStatus)] }
            SentrySDK.capture(event: event)
        }
    }

    func timing(_ code: String, seconds: Double) {
        switch code {
        case "engine_ready_seconds": lastEngineReadySeconds = seconds
        case "engine_recovery_seconds": lastEngineRecoverySeconds = seconds
        default: break
        }
        guard diagnosticsEnabled else { return }
        enqueueDiagnostic(.diagnosticReport, detail: code, metrics: ["seconds": seconds])
        guard sentryDSN != nil else { return }
        SentrySDK.metrics.distribution("drift.\(code)", value: seconds, options: .init(unit: .second))
    }

    var supportSummary: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let engine = EmbeddedEngine.shared.engineVersionInfo()
        let recent = timeline.isEmpty ? "None recorded" : timeline.joined(separator: " → ")
        return """
        Drift \(LaunchPresentation.version) (\(LaunchPresentation.build))
        macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        Engine \(engine.1) · libtorrent \(engine.2)
        Recent outcomes: \(recent)
        """
    }

    /// A user-initiated feedback envelope can be sent without starting crash collection.
    func sendFeedback(_ report: String, id: UUID) async throws {
        guard let sentryDSN, var destination = URLComponents(string: sentryDSN),
              let project = destination.path.split(separator: "/").last,
              project.allSatisfy(\.isNumber) else { throw URLError(.unsupportedURL) }
        let prefix = destination.path.split(separator: "/").dropLast().joined(separator: "/")
        destination.user = nil
        destination.password = nil
        destination.query = nil
        destination.fragment = nil
        destination.path = (prefix.isEmpty ? "" : "/" + prefix) + "/api/\(project)/envelope/"
        guard let url = destination.url else { throw URLError(.badURL) }

        let eventID = id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let feedback = SentryFeedback(message: report, name: nil, email: nil, source: .custom)
        let payload = try JSONSerialization.data(withJSONObject: [
            "type": "feedback",
            "event_id": eventID,
            "platform": "cocoa",
            "contexts": ["feedback": feedback.serialize()],
        ])
        var body = try JSONSerialization.data(withJSONObject: ["event_id": eventID, "dsn": sentryDSN])
        body.append(UInt8(10))
        body.append(try JSONSerialization.data(withJSONObject: ["type": "feedback", "length": payload.count]))
        body.append(UInt8(10))
        body.append(payload)

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-sentry-envelope", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (_, response) = try await telemetryData(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode,
              (200..<300).contains(status) else { throw URLError(.badServerResponse) }
    }

    private func writeSession() {
        defaults.set(LaunchPresentation.build, forKey: Self.sessionKey)
        defaults.set(sessionPhase, forKey: "telemetry.openPhase")
    }

    private var sentryCache: URL {
        URL.cachesDirectory.appending(path: "Drift/Sentry", directoryHint: .isDirectory)
    }

    private func startSentry(previousBuild: String? = nil, previousPhase: String? = nil) {
        guard let sentryDSN else { return }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SentryTunnelProtocol.self]
        let session = URLSession(configuration: config)
        sentrySession = session
        let release = "drift@\(LaunchPresentation.version)+\(LaunchPresentation.build)"
        let cachePath = sentryCache.path
        SentrySDK.start { options in
            options.dsn = sentryDSN
            options.releaseName = release
            options.cacheDirectoryPath = cachePath
            options.urlSession = session
            options.sendDefaultPii = false
            options.enableAutoBreadcrumbTracking = false
            options.attachStacktrace = false
            options.enableAutoSessionTracking = false
            options.enableNetworkTracking = false
            options.enableAutoPerformanceTracing = false
            options.enableSwizzling = false
            options.appHangTimeoutInterval = 0
            options.experimental.metrickit.enabledDiagnosticReports = [.hang]
            options.experimental.metrickit.enabledMetricReports = [
                .launchTimeToFirstDraw, .cpuCumulativeTime, .memoryPeakUsage, .diskIOLogicalWrites,
            ]
            options.onLastRunStatusDetermined = { status, _ in
                guard status == .didNotCrash, let previousBuild,
                      UserDefaults.standard.bool(forKey: Self.diagnosticsKey) else { return }
                let event = Event(level: .warning)
                event.message = SentryMessage(formatted: "unclean_exit")
                event.tags = ["previous_build": previousBuild, "previous_phase": previousPhase ?? "unknown"]
                SentrySDK.capture(event: event)
            }
            options.beforeSend = { event in
                event.request = nil
                event.user = nil
                event.serverName = nil
                event.breadcrumbs = nil
                event.extra = nil
                let os = event.context?["os"]?.filter { ["name", "version", "build"].contains($0.key) }
                event.context = os.map { ["os": $0] }
                event.exceptions?.forEach { $0.value = $0.type }
                for image in event.debugMeta ?? [] {
                    if let file = image.codeFile, file.hasPrefix("/Users/") {
                        image.codeFile = URL(fileURLWithPath: file).lastPathComponent
                    }
                }
                let traces = [event.stacktrace] + (event.threads ?? []).map(\.stacktrace)
                    + (event.exceptions ?? []).map(\.stacktrace)
                for trace in traces.compactMap({ $0 }) {
                    for frame in trace.frames {
                        if let file = frame.fileName, file.hasPrefix("/") {
                            frame.fileName = URL(fileURLWithPath: file).lastPathComponent
                        }
                        if let file = frame.package, file.hasPrefix("/Users/") {
                            frame.package = URL(fileURLWithPath: file).lastPathComponent
                        }
                    }
                }
                return event
            }
        }
    }

    private func persistQueue() {
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
        pending.removeAll { $0.date < cutoff }
        if pending.count > 200 { pending.removeFirst(pending.count - 200) }
        defaults.set(try? JSONEncoder().encode(pending), forKey: Self.queueKey)
    }

    private func persistDiagnosticsQueue() {
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
        pendingDiagnostics.removeAll { $0.date < cutoff }
        if pendingDiagnostics.count > 200 { pendingDiagnostics.removeFirst(pendingDiagnostics.count - 200) }
        defaults.set(try? JSONEncoder().encode(pendingDiagnostics), forKey: Self.diagnosticsQueueKey)
    }

    private func flushUsage() {
        guard let endpoint = Self.telemetryURL, usageEnabled, usageTask == nil, !pending.isEmpty else { return }
        let generation = usageGeneration
        let id = defaults.string(forKey: Self.identityKey) ?? UUID().uuidString
        defaults.set(id, forKey: Self.identityKey)
        usageTask = Task { [weak self] in
            guard let self else { return }
            defer { if generation == usageGeneration { usageTask = nil } }
            var retrySeconds = 5
            while usageEnabled, !Task.isCancelled, let record = pending.first {
                do {
                    try await Self.upload(record, distinctID: id, endpoint: endpoint)
                    guard generation == usageGeneration else { return }
                    pending.removeAll { $0.id == record.id }
                    persistQueue()
                    retrySeconds = 5
                } catch {
                    try? await Task.sleep(for: .seconds(retrySeconds))
                    retrySeconds = min(60, retrySeconds * 2)
                    if generation == usageGeneration { persistQueue() }
                }
            }
        }
    }

    private func flushDiagnostics() {
        guard let endpoint = Self.telemetryURL, diagnosticsEnabled, diagnosticsTask == nil, !pendingDiagnostics.isEmpty else { return }
        let generation = diagnosticsGeneration
        let id = defaults.string(forKey: Self.diagnosticsIdentityKey) ?? UUID().uuidString
        defaults.set(id, forKey: Self.diagnosticsIdentityKey)
        diagnosticsTask = Task { [weak self] in
            guard let self else { return }
            defer { if generation == diagnosticsGeneration { diagnosticsTask = nil } }
            var retrySeconds = 5
            while diagnosticsEnabled, !Task.isCancelled, let record = pendingDiagnostics.first {
                do {
                    try await Self.upload(record, distinctID: id, endpoint: endpoint)
                    guard generation == diagnosticsGeneration else { return }
                    pendingDiagnostics.removeAll { $0.id == record.id }
                    persistDiagnosticsQueue()
                    retrySeconds = 5
                } catch {
                    try? await Task.sleep(for: .seconds(retrySeconds))
                    retrySeconds = min(60, retrySeconds * 2)
                    if generation == diagnosticsGeneration { persistDiagnosticsQueue() }
                }
            }
        }
    }

    private static func upload(_ record: UsageRecord, distinctID: String, endpoint: URL) async throws {
        var event: [String: Any] = [
            "id": record.id.uuidString,
            "distinct_id": distinctID,
            "event": record.event.rawValue,
            "app_version": record.appVersion,
            "build": record.build,
            "macos_major": record.osMajor,
            "macos_version": record.osVersion,
            "arch": record.arch,
            "timestamp": ISO8601DateFormatter().string(from: record.date),
        ]
        if let detail = record.detail { event["detail"] = detail }
        if let metrics = record.metrics { event["metrics"] = metrics }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: event)

        let (_, response) = try await telemetryData(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw URLError(.badServerResponse)
        }
        // Unprocessable events cannot succeed on retry. Keep queued events on
        // throttling and temporary failures.
        guard status == 204 || status == 400 || status == 413 || status == 415 else {
            throw URLError(.badServerResponse)
        }
    }
}

private func telemetryData(for request: URLRequest) async throws -> (Data, URLResponse) {
    try Task.checkCancellation()
    let pair = AsyncStream.makeStream(of: Result<(Data, URLResponse), any Error>.self)
    let task = try TunnelProxy.prepareSession(.ephemeral) { session in
        let task = session.dataTask(with: request) { data, response, error in
            if let error { pair.continuation.yield(.failure(error)) }
            else if let response { pair.continuation.yield(.success((data ?? Data(), response))) }
            else { pair.continuation.yield(.failure(URLError(.badServerResponse))) }
            pair.continuation.finish()
            session.finishTasksAndInvalidate()
        }
        task.resume()
        return task
    }
    return try await withTaskCancellationHandler {
        for await result in pair.stream { return try result.get() }
        throw CancellationError()
    } onCancel: {
        task.cancel()
    }
}

/// Uses the current Drift route on every Sentry attempt, including SDK retries.
private final class SentryTunnelProtocol: URLProtocol, @unchecked Sendable {
    private let taskLock = NSLock()
    private var uploadTask: Task<Void, Never>?
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        taskLock.withLock {
            guard !stopped else { return }
            uploadTask = Task {
                do {
                    guard UserDefaults.standard.bool(forKey: DriftTelemetry.diagnosticsKey),
                          request.url?.scheme == "https" else { throw URLError(.cancelled) }
                    let (data, response) = try await telemetryData(for: request)
                    guard !Task.isCancelled else { return }
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    if !Task.isCancelled { client?.urlProtocol(self, didFailWithError: error) }
                }
            }
        }
    }

    override func stopLoading() {
        taskLock.withLock {
            stopped = true
            uploadTask?.cancel()
            uploadTask = nil
        }
    }
}

private final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            var metrics: [String: Double] = [:]
            if let cpu = payload.cpuMetrics {
                metrics["cpu_seconds"] = cpu.cumulativeCPUTime.converted(to: .seconds).value
            }
            if let memory = payload.memoryMetrics {
                metrics["peak_memory_mb"] = memory.peakMemoryUsage.converted(to: .megabytes).value
            }
            if let disk = payload.diskIOMetrics {
                metrics["disk_writes_mb"] = disk.cumulativeLogicalWrites.converted(to: .megabytes).value
            }
            if let appExit = payload.applicationExitMetrics?.backgroundExitData {
                let abnormal = appExit.cumulativeAbnormalExitCount
                    + appExit.cumulativeAppWatchdogExitCount
                    + appExit.cumulativeMemoryResourceLimitExitCount
                metrics["abnormal_exits"] = Double(abnormal)
            }
            guard !metrics.isEmpty else { continue }
            let snapshot = metrics
            Task { @MainActor in
                DriftTelemetry.shared.recordMetricKit(summary: "metrics", metrics: snapshot)
            }
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            var metrics: [String: Double] = [:]
            if let crashes = payload.crashDiagnostics { metrics["crashes"] = Double(crashes.count) }
            if let hangs = payload.hangDiagnostics { metrics["hangs"] = Double(hangs.count) }
            if let diskWrites = payload.diskWriteExceptionDiagnostics {
                metrics["disk_write_exceptions"] = Double(diskWrites.count)
            }
            if let cpuExceptions = payload.cpuExceptionDiagnostics {
                metrics["cpu_exceptions"] = Double(cpuExceptions.count)
            }
            guard !metrics.isEmpty else { continue }
            let snapshot = metrics
            Task { @MainActor in
                DriftTelemetry.shared.recordMetricKit(summary: "diagnostics", metrics: snapshot)
            }
        }
    }
}
