// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

enum BrowserBridge: String, CaseIterable, Identifiable {
    case chrome = "Google/Chrome"
    case edge = "Microsoft Edge"
    case brave = "BraveSoftware/Brave-Browser"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .chrome: "Chrome"
        case .edge: "Edge"
        case .brave: "Brave"
        }
    }

    static let origin = "chrome-extension://apkhdhmpkdpplkfbofaiacmndgpnifbe/"
    static let name = "com.harshsanket.drift"

    func manifest(host: URL) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "name": Self.name, "type": "stdio", "description": "Review links in Drift",
            "path": host.path, "allowed_origins": [Self.origin]
        ], options: [.prettyPrinted, .sortedKeys])
    }

    @MainActor func connect() throws {
        let fm = FileManager.default
        let host = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/drift-browser-host")
        guard fm.isExecutableFile(atPath: host.path), let resources = Bundle.main.resourceURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent(rawValue).appendingPathComponent("NativeMessagingHosts")
        let target = support.appendingPathComponent("Drift/BrowserExtension")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for item in ["manifest.json","background.js"] {
            let data = try Data(contentsOf: resources.appendingPathComponent("BrowserExtension/" + item))
            try data.write(to: target.appendingPathComponent(item), options: .atomic)
        }
        try manifest(host: host).write(to: folder.appendingPathComponent(Self.name + ".json"), options: .atomic)
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }
}
