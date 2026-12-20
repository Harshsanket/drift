// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct SpotlightSection: View {
    var library = SpotlightLibrary.shared
    var body: some View {
        Section("Spotlight") {
            Toggle("Show Drift Add in Spotlight", isOn: Binding(
                get: { library.launcherEnabled }, set: { library.setLauncher($0) }
            ))
            Text("Search for Drift Add in Spotlight. The launcher installs in /Applications when writable, otherwise in ~/Applications. For the system-wide installation, try saying “Siri, open Drift Add”.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Allow selected downloads in Spotlight", isOn: Binding(
                get: { library.enabled },
                set: { value in Task { await library.setEnabled(value) } }
            ))
            Text("Use the magnifying glass beside a completed download or in a torrent’s Files tab. Drift creates local shortcuts in ~/Drift Spotlight. Turning this off removes the shortcuts and keeps your downloads.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !library.entries.isEmpty {
                LabeledContent("\(library.entries.count) selected") {
                    Button("Remove All from Spotlight") { Task { await library.clear() } }
                }
            }
            if let message = library.message { Text(message).foregroundStyle(.orange) }
        }.disabled(library.busy)
    }
}

struct SpotlightButton: View {
    let root: String
    let name: String
    let size: Int64
    var library = SpotlightLibrary.shared
    @State private var failure: String?
    var body: some View {
        if library.enabled && !root.isEmpty {
            let selected = library.entries[URL(fileURLWithPath: root).appendingPathComponent(name).path] != nil
            let title = selected ? "Remove from Spotlight" : "Add to Spotlight"
            Button(title, systemImage: selected ? "minus.magnifyingglass" : "plus.magnifyingglass") {
                Task {
                    await library.toggle(root: root, name: name, size: size)
                    failure = library.message
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.plain).help(title).disabled(library.busy)
            .alert("Spotlight", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { failure = nil }
            } message: { Text(failure ?? "") }
        }
    }
}
