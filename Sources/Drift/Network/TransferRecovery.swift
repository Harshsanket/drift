// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Network

/// A satisfied path may change without going offline (VPN, Wi-Fi roaming).
/// Coalesce bursts and wake events before asking the engine to retry.
@MainActor
final class TransferRecovery {
    private var pending: Task<Void, Never>?
    private var online: Bool?
    private var sleeping = false
    private var lastRetry: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    private let delay: Duration
    private let changed: @MainActor (Bool) -> Void
    private let retry: @MainActor () async -> Void

    init(delay: Duration = .seconds(2), now: @escaping () -> ContinuousClock.Instant = { .now },
         changed: @escaping @MainActor (Bool) -> Void,
         retry: @escaping @MainActor () async -> Void) {
        self.now = now
        self.delay = delay
        self.changed = changed
        self.retry = retry
    }

    func update(available: Bool) {
        let previous = online
        online = available
        if previous != available { changed(available) }
        guard available else {
            pending?.cancel()
            return
        }
        guard previous != nil, !sleeping else { return }
        // macOS emits several satisfied paths while DNS and interfaces
        // settle. Preserve a real offline transition or wake immediately.
        if previous == true, let lastRetry, now() - lastRetry < .seconds(30) { return }
        scheduleRetry()
    }

    func willSleep() {
        sleeping = true
        pending?.cancel()
    }

    func wake() {
        sleeping = false
        if online == true { scheduleRetry() }
    }

    private func scheduleRetry() {
        pending?.cancel()
        pending = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, !self.sleeping, self.online == true else { return }
            self.lastRetry = self.now()
            await self.retry()
        }
    }

    func monitor(cost: @MainActor (Bool, Bool) -> Void = { _,_ in }) async {
        let monitor = NWPathMonitor()
        let (stream, sink) = AsyncStream.makeStream(of: (Bool,Bool,Bool).self)
        monitor.pathUpdateHandler = { sink.yield(($0.status == .satisfied, $0.isExpensive, $0.isConstrained)) }
        monitor.start(queue: DispatchQueue(label: "drift.transfer.path"))
        let center = NSWorkspace.shared.notificationCenter
        let sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }
        let wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake() }
        }
        defer {
            center.removeObserver(sleepObserver)
            center.removeObserver(wakeObserver)
            monitor.cancel()
            pending?.cancel()
            sink.finish()
        }
        for await (available, expensive, constrained) in stream {
            if available { cost(expensive, constrained) }
            update(available: available)
        }
    }
}
