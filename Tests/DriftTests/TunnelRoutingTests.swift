// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network
import Testing
@testable import Drift

struct TunnelRoutingTests {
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
