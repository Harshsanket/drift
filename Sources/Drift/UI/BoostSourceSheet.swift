// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Asked when a torrent has no usable HTTP web seed. A piece booster cannot
/// invent bytes; the user must point it at a direct HTTP(S) mirror.
struct BoostSourceSheet: View {
    @Bindable var model: ListViewModel
    @Bindable private var booster = BoosterSettings.shared
    @FocusState private var mirrorFocused: Bool
    @State private var tether: NetworkInterfaceChoice?
    @State private var androidDeviceName: String?

    private var mirrorText: String {
        model.boostMirrorText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasExistingWebSeeds: Bool {
        guard let id = model.boostTarget?.id else { return false }
        return DownloadCenter.shared.eligibility(for: id)?.boostable == true
    }

    private var mirrorIsValid: Bool {
        guard !mirrorText.contains(where: \.isNewline), let url = URL(string: mirrorText),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return false }
        return url.host != nil
    }

    private var canConfirm: Bool {
        mirrorIsValid || (hasExistingWebSeeds && mirrorText.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Boost \(model.boostTarget?.name ?? "torrent")")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)

            if !booster.enabled {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.slash")
                        .foregroundStyle(.orange)
                    Text("Connection Booster is currently off. Confirming Boost will turn it on.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            Text(hasExistingWebSeeds
                 ? "This torrent already has web seeds configured. Click Boost to start, or add another HTTP(S) mirror URL."
                 : "To use Wi-Fi and USB without a web seed, select both in Settings → Connection → Outgoing peer networks. For an HTTP boost, enter a matching file URL or web seed directory ending in /.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Web seed or mirror URL", text: $model.boostMirrorText,
                      prompt: Text("https://mirror.example/file.iso"))
                .textFieldStyle(.roundedBorder)
                .focused($mirrorFocused)
                .onSubmit { if canConfirm { model.confirmBoostMirror() } }
            if !mirrorText.isEmpty && !mirrorIsValid {
                Label("Enter a valid HTTP or HTTPS mirror URL.", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text("A directory mirror must contain the torrent's original paths. The host must support HTTP byte ranges.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Label(
                tether.map { "Tether ready: \($0.displayName)" } ?? "No active phone tether detected (will use your Mac's current route).",
                systemImage: tether == nil ? "iphone.slash" : "iphone"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if let androidDeviceName, tether == nil {
                HStack(spacing: 8) {
                    Image(systemName: "candybarphone")
                        .foregroundStyle(.orange)
                    Text("\(androidDeviceName) detected over USB. Install TetherKit if Android USB tethering isn't showing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Link("Get TetherKit…", destination: NetworkInterfaces.tetherKitURL)
                        .font(.caption)
                }
                .padding(8)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Spacer()
                Button("Cancel") { model.cancelBoostMirror() }
                    .keyboardShortcut(.cancelAction)
                Button(!booster.enabled ? "Enable & Boost" : "Boost") { model.confirmBoostMirror() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canConfirm)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { mirrorFocused = true }
        .task {
            tether = await NetworkInterfaces.activeChoices().first(where: \.isTetherOrCellular)
            androidDeviceName = tether == nil ? NetworkInterfaces.connectedAndroidUSBDeviceName() : nil
        }
    }
}
