// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct VPNSettings: View {
    @Bindable private var protection = VPNProtection.shared

    var body: some View {
        Picker("Protection", selection: Binding(get: { protection.mode }, set: protection.select)) {
            ForEach(VPNMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
        }
        .pickerStyle(.menu)
        Text(description).font(.caption).foregroundStyle(.secondary)
        if protection.blocked {
            Label(protection.allowance.exhausted ? "Paused at the monthly limit" :
                    "Transfers paused. Waiting for a usable VPN and torrent engine.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
        if let name = protection.device {
            LabeledContent("Adapter", value: name)
            if !protection.blocked {
                LabeledContent("Torrent DNS", value: protection.mode == .builtin ? "WireGuard profile" : "Interface-scoped")
                LabeledContent("Torrent IPv6", value: "Blocked")
                HStack {
                    Button(protection.checking ? "Checking…" : "Verify Protection") {
                        Task { await protection.verify() }
                    }
                    .disabled(protection.checking)
                    Spacer()
                    if let date = protection.verifiedAt { Text(date, style: .time).foregroundStyle(.secondary) }
                }
                Text(protection.verification ?? "Checks the engine binding and compares two HTTPS exit addresses using ipify and ifconfig.me.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var description: String {
        switch protection.mode {
        case .off: "No automatic VPN protection. Manual connection settings still apply."
        case .automatic: "Starts on your normal network. When a full-route VPN appears, Drift remembers its adapter for torrents. Choose System VPN to require a VPN from startup."
        case .system: "Requires a system IPv4 VPN for torrents and direct downloads. Transfers wait when the VPN disconnects. Local discovery and network aggregation are suspended."
        case .builtin: "Uses your WireGuard profile for torrents, web seeds and direct downloads. Transfers wait until the private adapter and DNS are ready. Stopping the tunnel keeps the kill switch on."
        }
    }
}

struct VPNUsageSettings: View {
    @Bindable private var protection = VPNProtection.shared
    @State private var limit = ""
    private var usage: VPNAllowance { protection.allowance }

    var body: some View {
        Section("VPN data allowance") {
            HStack {
                Text("Monthly limit (MB)")
                Spacer()
                TextField("Monthly limit in MB", text: $limit, prompt: Text("Unlimited"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing).frame(width: 110)
                    .onSubmit(save)
                Button("Apply", action: save)
                    .disabled(!valid)
            }
            Stepper("Reset on day \(usage.resetDay)", value: Binding(
                get: { usage.resetDay },
                set: { protection.configure(megabytes: usage.megabytes, day: $0, pause: usage.pauseAtLimit) }
            ), in: 1...31)
            Toggle("Pause transfers at the limit", isOn: Binding(
                get: { usage.pauseAtLimit },
                set: { protection.configure(megabytes: usage.megabytes, day: usage.resetDay, pause: $0) }
            ))
            LabeledContent("Estimated usage", value: "\(bytes(usage.received)) down · \(bytes(usage.sent)) up")
            if usage.limit > 0 {
                ProgressView(value: min(1, Double(usage.used) / Double(usage.limit)))
                if usage.warned >= 80 {
                    Label("At least \(usage.warned)% used", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            Text("Zero means unlimited. Counts both directions on the VPN adapter while Drift runs, including other apps on a system VPN. Alerts at 80% and 95%. In-flight data can exceed the limit. Short months reset on their last day.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { limit = String(usage.megabytes) }
    }

    private var valid: Bool { (0...100_000_000).contains(Int(limit) ?? -1) }
    private func save() {
        guard valid, let value = Int(limit) else { return }
        protection.configure(megabytes: value, day: usage.resetDay, pause: usage.pauseAtLimit)
    }
    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .decimal)
    }
}
