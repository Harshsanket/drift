// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

@Suite("Signed update feed")
struct UpdateServiceTests {
    @Test func resolvesDefaultAndExplicitSettings() throws {
        let name = "DriftTests.feed.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(AppSettings.savedUpdateFeed(in: defaults) == AppSettings.defaultUpdateFeedURL)
        #expect(UpdateService.feedURL(in: defaults) == AppSettings.defaultUpdateFeedURL)

        defaults.set("  https://updates.example.test/appcast.xml\n", forKey: "update.feedURL")
        #expect(UpdateService.feedURL(in: defaults) == "https://updates.example.test/appcast.xml")
        defaults.set(" \n", forKey: "update.feedURL")
        #expect(UpdateService.feedURL(in: defaults) == nil)
        defaults.set("file:///tmp/appcast.xml", forKey: "update.feedURL")
        #expect(UpdateService.feedURL(in: defaults) == nil)
    }
}
