import Foundation
import Testing
@testable import Drift
@Test func liveRepeatedSpeedSamples() async throws {
    let result = try await SpeedTest.run()
    #expect(result.downloadMbps > 0 && result.downloadMbps.isFinite)
    #expect(result.uploadMbps > 0 && result.uploadMbps.isFinite)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_USB_TEST"] == "1"))
func liveUSBTether() async throws {
    let choices = await NetworkInterfaces.activeChoices()
    print("Routes", choices.map(\.displayName))
    let match = choices.first(where: \.isTetherOrCellular)
    let usb = try #require(match)
    let result = try await SpeedTest.run(interfaceName: usb.id)
    print("Measured", result)
    #expect(result.downloadMbps > 0 && result.uploadMbps > 0)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DRIFT_USB_TEST"] == "1"))
@MainActor func liveDualRouteRanges() async throws {
    let choices = await NetworkInterfaces.activeChoices()
    let interfaces = await NetworkInterfaces.activeNWInterfaces()
    let names = choices.filter { $0.isTetherOrCellular || $0.displayName.contains("Wi-Fi") }.map(\.id)
    let routes = names.compactMap { name in interfaces.first { $0.name == name } }
    try #require(routes.count == 2)
    let url = try #require(URL(string: "https://www.gstatic.com/webp/gallery/1.webp"))
    let (reference, _) = try await URLSession.shared.data(from: url)
    let mid = reference.count / 2
    var assembled = Data()
    for (index, route) in routes.enumerated() {
        let start = index == 0 ? 0 : mid
        let end = index == 0 ? mid : reference.count
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end-1)", forHTTPHeaderField: "Range")
        let (chunk, response) = try await PinnedHTTP.send(request, via: route, limit: end-start, metered: true)
        try #require(response.statusCode == 206)
        print("Pinned", route.name, chunk.count)
        assembled.append(chunk)
    }
    #expect(assembled == reference)
}
