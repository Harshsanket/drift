// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

// One message per process. No network access, persistent queue or link logging.
func readExactly(_ count: Int) -> Data? {
    var result = Data()
    while result.count < count {
        guard let bytes = try? FileHandle.standardInput.read(upToCount: count - result.count),
              !bytes.isEmpty else { return nil }
        result.append(bytes)
    }
    return result
}

func reply(_ ok: Bool) -> Never {
    let data = Data((ok ? "{\"ok\":true}" : "{\"ok\":false}").utf8)
    var size = UInt32(data.count).littleEndian
    FileHandle.standardOutput.write(withUnsafeBytes(of: &size) { Data($0) } + data)
    exit(0)
}

guard CommandLine.arguments.dropFirst().first == "chrome-extension://apkhdhmpkdpplkfbofaiacmndgpnifbe/",
      let prefix = readExactly(4) else { reply(false) }
let length = Int(UInt32(littleEndian: prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
guard (1...32768).contains(length), let bytes = readExactly(length),
      let request = try? JSONDecoder().decode([String:String].self, from: bytes),
      let raw = request["url"], raw.utf8.count <= 8192,
      let link = URL(string: raw), let scheme = link.scheme?.lowercased(),
      link.user == nil, link.password == nil,
      scheme == "magnet" || (["https","http"].contains(scheme) && link.host?.isEmpty == false)
else { reply(false) }
let bundle = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.harshsanket.drift")
    .contains(where: { $0.bundleURL?.resolvingSymlinksInPath().path == bundle.path }),
    // Inside Drift.app the executable shares the app's defaults domain.
    // Creating a suite with our own bundle ID returns nil on macOS.
    Bundle.main.bundleIdentifier == "com.harshsanket.drift",
    UserDefaults.standard.bool(forKey: "drift.browserIntegration")
else { reply(false) }
var components = URLComponents()
components.scheme = "drift"
components.host = "add"
components.queryItems = [URLQueryItem(name: "url", value: raw)]
guard let handoff = components.url else { reply(false) }
NSWorkspace.shared.open([handoff], withApplicationAt: bundle, configuration: .init()) { app, error in
    reply(app != nil && error == nil)
}
RunLoop.main.run(until: Date().addingTimeInterval(8))
reply(false)
