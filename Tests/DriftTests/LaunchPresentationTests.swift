// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import Drift

@MainActor
struct LaunchPresentationTests {
    @Test func welcomeReturnsAfterQuittingBeforeCompletion() {
        withDefaults { defaults in
            let firstLaunch = LaunchPresentation(defaults: defaults)
            firstLaunch.presentOnLaunch()
            #expect(firstLaunch.sheet == .welcome)

            defaults.set(true, forKey: "legacy.qbCredentialCleanupDone")
            let restarted = LaunchPresentation(defaults: defaults)
            restarted.presentOnLaunch()
            #expect(restarted.sheet == .welcome)
            restarted.finish()

            let later = LaunchPresentation(defaults: defaults)
            later.presentOnLaunch()
            #expect(later.sheet == nil)
        }
    }

    @Test func successfulUpdateShowsOnce() {
        withDefaults { defaults in
            defaults.set("100", forKey: "launch.lastBuild")
            defaults.set("101", forKey: "launch.pendingUpdateBuild")
            let updated = LaunchPresentation(defaults: defaults, currentBuild: "101")
            updated.presentOnLaunch()
            #expect(updated.sheet == .updated)
            updated.finish()

            let later = LaunchPresentation(defaults: defaults, currentBuild: "101")
            later.presentOnLaunch()
            #expect(later.sheet == nil)
        }
    }

    @Test func attemptedUpdateWithoutReplacementDoesNotShowSuccess() {
        withDefaults { defaults in
            defaults.set(LaunchPresentation.build, forKey: "launch.lastBuild")
            defaults.set("99999", forKey: "launch.pendingUpdateBuild")
            let later = LaunchPresentation(defaults: defaults)
            later.presentOnLaunch()
            #expect(later.sheet == nil)
        }
    }

    private func withDefaults(_ run: (UserDefaults) -> Void) {
        let name = "drift-launch-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        run(defaults)
    }
}
