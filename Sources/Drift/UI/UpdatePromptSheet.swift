// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Splash-level decision surface for updates: nothing auto-installs
/// silently; the user explicitly picks "Update now" (which hands off to
/// Sparkle's verified download + install flow) or "Later" (re-asks once per
/// session).
struct UpdatePromptSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch UpdateService.shared.state {
            case .available(let version):
                Text("Drift \(version) is available")
                    .font(.headline)
                Text("""
                    Sparkle checks the downloaded package against the release key before installation.
                    """)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Later", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Update Now") {
                        UpdateService.shared.install()
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            case .checking:
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking for updates…")
                }
                Button("Later", role: .cancel) { dismiss() }
            case .idle, .none:
                Text("You are up to date.")
                    .font(.headline)
                Text("Sparkle found no newer verified update on the configured feed.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Close", role: .cancel) { dismiss() }
            case .error(let message):
                Text("Update check failed")
                    .font(.headline)
                Text(message.isEmpty ? "Unknown error." : message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Try again") {
                        UpdateService.shared.check()
                    }
                    Button("Close", role: .cancel) { dismiss() }
                }
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}
