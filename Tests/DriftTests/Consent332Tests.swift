// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_QA_CONSENT"] == "1"))
func consentIsolation332() async throws {
    let env = ProcessInfo.processInfo.environment
    try #require(env["DRIFT_TELEMETRY_URL"] == "https://127.0.0.1:1/telemetry")
    try #require(env["DRIFT_SENTRY_DSN"] == nil)
    try #require(Bundle.main.object(forInfoDictionaryKey: "DriftTelemetryURL") == nil)
    try #require(Bundle.main.object(forInfoDictionaryKey: "DriftSentryDSN") == nil)
    let home = try #require(env["CFFIXED_USER_HOME"])
    try #require(home.hasSuffix("/DriftConsentQA") && URL.cachesDirectory.path.hasPrefix(home + "/"))
    let service = DriftTelemetry.shared
    let defaults = UserDefaults.standard
    service.setUsageEnabled(true)
    service.setDiagnosticsEnabled(true)
    service.recordPluginStatus(plugin: "test", status: "enabled")
    service.recordMetricKit(summary: "test", metrics: ["example": 1])
    let usage = ["pendingUsage", "usageIdentity"]
    let diagnostics = ["pendingDiagnostics", "diagnosticsIdentity", "openBuild"]
    func saved(_ key: String) -> Bool { defaults.object(forKey: "telemetry." + key) != nil }
    for key in usage + diagnostics { #expect(saved(key)) }
    service.setUsageEnabled(false)
    for key in usage { #expect(!saved(key)) }
    for key in diagnostics { #expect(saved(key)) }
    service.setDiagnosticsEnabled(false)
    service.recordPluginStatus(plugin: "test", status: "disabled")
    service.recordMetricKit(summary: "test", metrics: [:])
    try await Task.sleep(for: .milliseconds(150))
    for key in usage + diagnostics { #expect(!saved(key)) }
}
