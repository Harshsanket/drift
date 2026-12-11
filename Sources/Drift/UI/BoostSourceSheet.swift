// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Asked when a torrent has no usable HTTP web seed. A piece booster cannot
/// invent bytes; the user must point it at a direct HTTP(S) mirror.
struct BoostSourceSheet: View {
    @Bindable var model: ListViewModel
    @FocusState private var mirrorFocused: Bool

    private var mirrorText: String {
        model.boostMirrorText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var mirrorIsValid: Bool {
        guard !mirrorText.contains(where: \.isNewline), let url = URL(string: mirrorText),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return false }
        return url.host != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Boost \(model.boostTarget?.name ?? "torrent")")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
            Text("Enter a direct HTTP(S) file URL or a web seed directory URL ending in /. Drift verifies each piece before the torrent engine writes it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Mirror URL", text: $model.boostMirrorText,
                      prompt: Text("https://mirror.example/file.iso"))
                .textFieldStyle(.roundedBorder)
                .focused($mirrorFocused)
                .onSubmit { if mirrorIsValid { model.confirmBoostMirror() } }
            if !mirrorText.isEmpty && !mirrorIsValid {
                Label("Enter a valid HTTP or HTTPS mirror URL.", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text("A directory mirror must contain the torrent's original paths. The host must support HTTP byte ranges.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.cancelBoostMirror() }
                    .keyboardShortcut(.cancelAction)
                Button("Boost") { model.confirmBoostMirror() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!mirrorIsValid)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { mirrorFocused = true }
    }
}
