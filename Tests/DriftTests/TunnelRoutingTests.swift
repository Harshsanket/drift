// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network
import Testing
@testable import Drift

struct TunnelRoutingTests {
    @Test @MainActor func automaticTunnelRecognition() throws {
        let suite = "DriftTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for name in ["ipsec0", "utun12", "ppp0", "tun1", "tap2", "wg0"] {
            var settings = SessionSettingsPayload()
            settings.outgoingInterface = "en0, " + name
            settings.enforceTunnelBinding()
            #expect(settings.listenInterface == name)
            #expect(settings.outgoingInterface == name)
        }
        for name in ["en0", "bridge0", "utun", "ipsec0x", "wg-1", "awdl0"] {
            #expect(!SessionSettingsPayload.isVPNAdapter(name))
        }
        let store = EngineSettingsStore(defaults: defaults)
        store.draft.listenPort = 7890
        store.observeVPNBinding("ipsec0")
        store.observeVPNBinding(nil)
        store.observeVPNBinding("utun4")
        #expect(store.applied.listenInterface == "ipsec0")
        #expect(store.draft.listenPort == 7890)
        #expect(EngineSettingsStore(defaults: defaults).applied.outgoingInterface == "ipsec0")
    }

    @Test func tunnelBindingIsExclusiveAndSurvivesOfflineSettings() {
        var settings = SessionSettingsPayload()
        settings.outgoingInterface = "en0,en5"
        settings.selectListener("utun7")
        #expect(settings.outgoingInterface == "utun7")
        #expect(settings.listenInterface == "utun7")
        settings.selectListener("")
        #expect(settings.outgoingInterface.isEmpty)
        settings.outgoingInterface = "en0, utun3"
        settings.enforceTunnelBinding()
        #expect(settings.listenInterface == "utun3")
        #expect(settings.outgoingInterface == "utun3")
        settings.selectListener("en0")
        #expect(settings.vpnInterface == nil)
        settings.outgoingInterface = "en0,en5"
        settings.enforceTunnelBinding()
        #expect(settings.outgoingInterface == "en0,en5")
    }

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

@Test func wireGuardProfileDiagnostics() throws {
    let fixture = """
    [Interface]
    PrivateKey = \(Data(repeating: 7, count: 32).base64EncodedString())
    Address = 10.0.0.2/32
    [Peer]
    PublicKey = \(Data(repeating: 8, count: 32).base64EncodedString())
    Endpoint = 192.0.2.1:51820
    AllowedIPs = 0.0.0.0/0
    """
    let data = try CProfileImport.wireguardPayload(text: "\u{feff}" + fixture)
    #expect(!data.isEmpty)
    do {
        _ = try CProfileImport.wireguardPayload(text: fixture + "\nUnknown = sensitive-value")
        Issue.record("Expected invalid option")
    } catch {
        #expect(error.localizedDescription.contains("Line 8"))
        #expect(!error.localizedDescription.contains("sensitive-value"))
    }
    #expect(throws: TunnelError.self) {
        try CProfileImport.wireguardPayload(text: fixture + "\0extra")
    }
}
