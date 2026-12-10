// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Asked when a torrent has no usable HTTP web seed. A piece booster cannot
/// invent bytes; the user must point it at a direct HTTP(S) mirror.
struct BoostSourceSheet: View {
    @Bindable var model: ListViewModel

    private var mirrorIsValid: Bool {
        let text = model.boostMirrorText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return false }
        return url.host != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Boost \(model.boostTarget?.name ?? "torrent")")
                .font(.headline)
            Text("Enter a direct HTTP(S) file URL or a web seed directory URL ending in /. Drift verifies each piece before the torrent engine writes it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://mirror.example/file.iso", text: $model.boostMirrorText)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if mirrorIsValid { model.confirmBoostMirror() } }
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
    }
}
