import Foundation
import Testing
@testable import Drift

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_POWER_TEST"] == "1"))
func livePowerTransition() async throws {
    let manager = PowerManagementManager.shared
    let settings = AppSettings.shared
    let old = (settings.batteryAction, settings.lowPowerAction)
    defer {
        settings.batteryAction = old.0
        settings.lowPowerAction = old.1
        manager.shutdown()
    }
    var calls: [String] = []
    var active = ["test"]
    manager.activeTorrentIDs = { active }
    manager.pauseTorrents = { ids in calls.append("pause"); active = [] }
    manager.resumeTorrents = { ids in calls.append("resume"); active = ids }
    manager.setThrottle = { calls.append($0 ? "throttle" : "restore") }
    settings.lowPowerAction = .off
    settings.batteryAction = .pause
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DRIFT_POWER_LOG"]))
    func log(_ message: String) throws { try Data(message.utf8).write(to: root, options: .atomic) }
    try log("ready")
    for _ in 0..<360 where !manager.isPowerPaused { try await Task.sleep(for: .milliseconds(500)) }
    try #require(manager.isPowerPaused && active.isEmpty)
    settings.batteryAction = .throttle
    try #require(manager.isPowerThrottled && active == ["test"])
    try log("reconnect")
    for _ in 0..<360 where manager.isPowerThrottled { try await Task.sleep(for: .milliseconds(500)) }
    #expect(calls == ["pause","throttle","resume","restore"])
    try log(calls.joined(separator: " "))
}
