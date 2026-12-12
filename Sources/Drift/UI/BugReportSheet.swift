// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct UsageSharingToggle: View {
    @Bindable private var telemetry = DriftTelemetry.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Share usage details", isOn: Binding(
                get: { telemetry.usageEnabled }, set: telemetry.setUsageEnabled
            ))
            .disabled(!telemetry.usageAvailable && !telemetry.usageEnabled)
            Text("Helps us make Drift better.")
                .font(.caption).foregroundStyle(.secondary)
            if !telemetry.usageAvailable {
                Text("Usage sharing is unavailable in this build.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct TelemetryPreferences: View {
    @Bindable private var telemetry = DriftTelemetry.shared
    @State private var showingPrivacyInfo = false

    var body: some View {
        UsageSharingToggle()
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Share crash and diagnostic reports", isOn: Binding(
                get: { telemetry.diagnosticsEnabled }, set: telemetry.setDiagnosticsEnabled
            ))
            .disabled(!telemetry.diagnosticsAvailable && !telemetry.diagnosticsEnabled)
            Text("Helps us fix crashes and improve stability.")
                .font(.caption).foregroundStyle(.secondary)
            if !telemetry.diagnosticsAvailable {
                Text("Crash sharing is unavailable in this build.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Button {
            showingPrivacyInfo = true
        } label: {
            Label("About Telemetry & Privacy…", systemImage: "info.circle")
        }
        .buttonStyle(.link)
        .font(.caption)
        .sheet(isPresented: $showingPrivacyInfo) {
            TelemetryPrivacySheet()
        }
    }
}

private struct TelemetryPrivacySheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.circle.fill")
                    .font(.title)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Telemetry & Privacy")
                        .font(.title2.bold())
                    Text("Anonymous, opt-in, and encrypted in transit.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section(
                        title: "What Usage Details Collect",
                        items: [
                            "App session duration (how long Drift was open).",
                            "Anonymous session transfer totals (downloaded, uploaded, and Booster byte counts).",
                            "Plugin health and sync outcomes (enabled/disabled and sync success or failure).",
                            "App version, build number, macOS version, and CPU architecture (Apple Silicon or Intel).",
                        ]
                    )

                    section(
                        title: "What Crash & Diagnostic Reports Collect",
                        items: [
                            "Crash logs, unexpected shutdown indicators, and sanitized error/failure codes.",
                            "Engine stability and tunnel failure metrics (startups, restarts, disconnects, recovery times, engine uptime, and tunnel failure codes—never profiles or keys).",
                            "Apple MetricKit performance summaries (CPU time, peak memory, disk write totals, hangs, and abnormal exits).",
                        ]
                    )

                    section(
                        title: "Why We Collect This",
                        items: [
                            "To spot crashes and regressions across macOS releases.",
                            "To keep built-in plugins reliable and measure real-world app performance.",
                        ]
                    )

                    section(
                        title: "How Your Privacy Is Protected",
                        items: [
                            "Always opt-in: Both options are off by default. Turning an option off immediately cancels pending uploads and deletes queued data and random IDs.",
                            "Anonymous & no user profiles: Reports use random per-install UUIDs with user profiles and GeoIP disabled—no names, emails, or IP addresses are stored.",
                            "Zero torrent data: Torrent names, magnet links, tracker URLs, peer IPs, and local file paths are never collected. Crash paths are scrubbed of user directories before leaving your Mac.",
                            "Encrypted in transit: Every report is sent over HTTPS/TLS through Drift’s validating relay.",
                        ]
                    )
                }
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520, height: 460)
    }

    private func section(title: String, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(item).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct BugReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var description = ""
    @State private var expected = ""
    @State private var steps = ""
    @State private var includeDiagnostics = false
    @State private var notice: String?
    @State private var submitted = false
    @State private var sending = false
    @State private var reportID = UUID()

    private var summary: String { DriftTelemetry.shared.supportSummary }

    private var report: String {
        var sections = ["What happened\n" + description]
        if !expected.isEmpty { sections.append("Expected result\n" + expected) }
        if !steps.isEmpty { sections.append("Steps to reproduce\n" + steps) }
        if includeDiagnostics { sections.append(summary) }
        return sections.joined(separator: "\n\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Report a Bug").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            TextField("What happened?", text: $description, axis: .vertical).lineLimit(2...4)
            TextField("What did you expect?", text: $expected, axis: .vertical).lineLimit(1...3)
            TextField("Steps to reproduce", text: $steps, axis: .vertical).lineLimit(2...4)
            Toggle("Include a diagnostic summary", isOn: $includeDiagnostics)
            if includeDiagnostics {
                Text(summary)
                    .textSelection(.enabled)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Link("Open GitHub Issues", destination: URL(string: "https://github.com/Harshsanket/drift/issues")!)
                Spacer()
                Button("Export…", action: export)
                if DriftTelemetry.shared.diagnosticsAvailable {
                    Button(sending ? "Sending…" : "Send Report") { Task { await send() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(sending || submitted || description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(sending)
            }
        }
        .padding(24).frame(width: 520)
        .interactiveDismissDisabled(sending)
    }

    private func send() async {
        sending = true
        defer { sending = false }
        do {
            try await DriftTelemetry.shared.sendFeedback(report, id: reportID)
            submitted = true
            notice = "Report sent. ID: \(reportID.uuidString.lowercased())"
        } catch TunnelProxy.RouteError.tunnelUnavailable {
            notice = "Connect the tunnel to send your report, or export a copy."
        } catch {
            notice = "Couldn’t send the report. Try again or export a copy."
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Drift Bug Report.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            notice = "Report exported."
        } catch {
            notice = "Couldn’t export the report."
        }
    }
}
