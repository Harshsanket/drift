// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network
import Testing
@testable import Drift

struct TunnelRoutingTests {
    @Test func selectedProfileIsReadAsTextAndInvalidFilesAreRejected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = directory.appendingPathComponent("fixture.conf")
        let fixture = "[Interface]\nAddress = 192.0.2.1/32\n"
        try Data(fixture.utf8).write(to: profile)
        #expect(try TunnelService.readWireGuardProfile(at: profile) == fixture)

        try Data([0xc0, 0xaf]).write(to: profile)
        #expect(throws: TunnelError.self) { try TunnelService.readWireGuardProfile(at: profile) }
        try Data([0]).write(to: profile)
        #expect(throws: TunnelError.self) { try TunnelService.readWireGuardProfile(at: profile) }
    }

    @Test func disabledTunnelAllowsTheNormalRoute() throws {
        let configuration = URLSessionConfiguration.ephemeral
        try TunnelProxy.configure(configuration, required: false, port: nil)
        #expect(configuration.proxyConfigurations.isEmpty)
    }

    @Test func enabledTunnelRequiresAnAvailableRelay() {
        let configuration = URLSessionConfiguration.ephemeral
        #expect(throws: TunnelProxy.RouteError.tunnelUnavailable) {
            try TunnelProxy.configure(configuration, required: true, port: nil)
        }
    }

    @Test func configuredRelayCannotFallBackToTheHostRoute() throws {
        let configuration = URLSessionConfiguration.ephemeral
        try TunnelProxy.configure(configuration, required: true, port: 54321)
        let proxy = try #require(configuration.proxyConfigurations.first)
        #expect(configuration.proxyConfigurations.count == 1)
        #expect(!proxy.allowFailover)
    }
}
