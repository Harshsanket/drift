// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import ServiceManagement
import SwiftUI

enum Appearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "Auto"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum MenuBarBehavior: String, CaseIterable, Identifiable {
    case always
    case whenInBackground
    case never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .always: "Always show"
        case .whenInBackground: "Only when in background"
        case .never: "Hide"
        }
    }
}

enum PowerSavingAction: String, CaseIterable, Identifiable {
    case off
    case throttle
    case pause

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off (do not pause or throttle)"
        case .throttle: "Throttle to Alt Speed"
        case .pause: "Pause active transfers"
        }
    }
}

enum AllDownloadsCompleteAction: String, CaseIterable, Identifiable {
    case none
    case sleepMac
    case quitDrift

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: "Do nothing"
        case .sleepMac: "Put Mac to sleep"
        case .quitDrift: "Quit Drift"
        }
    }
}

enum SpeedUnit: String, CaseIterable, Identifiable {
    case bytes
    case bits

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bytes: "Bytes (kB/s, MB/s)"
        case .bits: "Bits (kbps, Mbps)"
        }
    }
}

enum TorrentDoubleClickAction: String, CaseIterable, Identifiable {
    case details
    case toggleStartStop
    case openInFinder

    var id: String { rawValue }

    var label: String {
        switch self {
        case .details: "Show Details Panel"
        case .toggleStartStop: "Start / Stop Torrent"
        case .openInFinder: "Open in Finder"
        }
    }
}

@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private init() {}

    /// Shared key with the Add sheet's last-used destination — Settings seeds it.
    var defaultSavePath: String =
        UserDefaults.standard.string(forKey: "addTorrent.destination") ?? "~/Downloads" {
        didSet {
            UserDefaults.standard.set(defaultSavePath, forKey: "addTorrent.destination")
            writeProbeLog("[settings] defaultSavePath=\(defaultSavePath)")
        }
    }

    var appearance: Appearance =
        Appearance(
            rawValue: UserDefaults.standard.string(forKey: "settings.appearance") ?? "system"
        ) ?? .system {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "settings.appearance")
            writeProbeLog("[settings] appearance=\(appearance.rawValue)")
        }
    }

    var speedUnit: SpeedUnit =
        SpeedUnit(
            rawValue: UserDefaults.standard.string(forKey: "display.speedUnit") ?? "bytes"
        ) ?? .bytes {
        didSet {
            guard oldValue != speedUnit else { return }
            UserDefaults.standard.set(speedUnit.rawValue, forKey: "display.speedUnit")
            writeProbeLog("[settings] speedUnit=\(speedUnit.rawValue)")
        }
    }

    var preventIdleSleep: Bool =
        UserDefaults.standard.bool(forKey: "sleepPrevention.enabled") {
        didSet {
            UserDefaults.standard.set(preventIdleSleep, forKey: "sleepPrevention.enabled")
            PowerManagementManager.shared.settingsChanged()
        }
    }

    var batteryAction: PowerSavingAction = {
        if let raw = UserDefaults.standard.string(forKey: "power.batteryAction"),
           let parsed = PowerSavingAction(rawValue: raw) {
            return parsed
        }
        return .off
    }() {
        didSet {
            UserDefaults.standard.set(batteryAction.rawValue, forKey: "power.batteryAction")
            PowerManagementManager.shared.settingsChanged()
        }
    }

    var lowPowerAction: PowerSavingAction = {
        if let raw = UserDefaults.standard.string(forKey: "power.lowPowerAction"),
           let parsed = PowerSavingAction(rawValue: raw) {
            return parsed
        }
        return .off
    }() {
        didSet {
            UserDefaults.standard.set(lowPowerAction.rawValue, forKey: "power.lowPowerAction")
            PowerManagementManager.shared.settingsChanged()
        }
    }

    var onAllDownloadsComplete: AllDownloadsCompleteAction =
        AllDownloadsCompleteAction(
            rawValue: UserDefaults.standard.string(forKey: "transfers.allDoneAction") ?? "none"
        ) ?? .none {
        didSet {
            UserDefaults.standard.set(onAllDownloadsComplete.rawValue, forKey: "transfers.allDoneAction")
        }
    }

    var showMenuBarItem: Bool {
        get { menuBarBehavior != .never }
        set { menuBarBehavior = newValue ? .always : .never }
    }

    var menuBarBehavior: MenuBarBehavior = {
        if let raw = UserDefaults.standard.string(forKey: "menuBar.behavior"),
           let parsed = MenuBarBehavior(rawValue: raw) {
            return parsed
        }
        let legacyEnabled = UserDefaults.standard.object(forKey: "menuBar.enabled") as? Bool ?? true
        return legacyEnabled ? .always : .never
    }() {
        didSet {
            UserDefaults.standard.set(menuBarBehavior.rawValue, forKey: "menuBar.behavior")
            UserDefaults.standard.set(menuBarBehavior != .never, forKey: "menuBar.enabled")
            writeProbeLog("[settings] menuBarBehavior=\(menuBarBehavior.rawValue)")
            NotificationCenter.default.post(name: .driftMenuBarSettingChanged, object: nil)
        }
    }



    var runInBackground: Bool =
        UserDefaults.standard.object(forKey: "app.runInBackground") as? Bool ?? true {
        didSet {
            guard oldValue != runInBackground else { return }
            UserDefaults.standard.set(runInBackground, forKey: "app.runInBackground")
            writeProbeLog("[settings] runInBackground=\(runInBackground)")
            NotificationCenter.default.post(name: .driftShortcutsChanged, object: nil)
            NotificationCenter.default.post(name: .driftMenuBarSettingChanged, object: nil)
        }
    }

    var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    var launchAtLoginError: String?

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled) || enabled
            UserDefaults.standard.set(launchAtLogin, forKey: "app.launchAtLogin")
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginError = error.localizedDescription
        }
    }

    var notificationTag = UserDefaults.standard.string(forKey:"notifications.tag") ?? "" {
        didSet { UserDefaults.standard.set(notificationTag,forKey:"notifications.tag") }
    }
    var completionNotifications: Bool =
        UserDefaults.standard.object(forKey: "notifications.completion") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(completionNotifications, forKey: "notifications.completion")
            writeProbeLog("[settings] completionNotifications=\(completionNotifications ? "on" : "off")")
        }
    }

    /// Sidebar Statistics page on/off (Settings → Tools). Disabling also
    /// closes the pane if it happens to be open.
    var statsEnabled: Bool =
        UserDefaults.standard.object(forKey: "stats.sidebarEnabled") as? Bool ?? true {
        didSet {
            guard oldValue != statsEnabled else { return }
            UserDefaults.standard.set(statsEnabled, forKey: "stats.sidebarEnabled")
        }
    }

    var rssEnabled: Bool =
        UserDefaults.standard.object(forKey: "drift.rss.sidebarEnabled") as? Bool ?? true {
        didSet {
            guard oldValue != rssEnabled else { return }
            UserDefaults.standard.set(rssEnabled, forKey: "drift.rss.sidebarEnabled")
        }
    }

    var confirmDeleteTorrents: Bool =
        UserDefaults.standard.object(forKey: "confirmations.deleteTorrents") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(confirmDeleteTorrents, forKey: "confirmations.deleteTorrents")
        }
    }

    var confirmDeleteFiles: Bool =
        UserDefaults.standard.object(forKey: "confirmations.deleteFiles") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(confirmDeleteFiles, forKey: "confirmations.deleteFiles")
        }
    }

    var confirmExitWhenActive: Bool =
        UserDefaults.standard.object(forKey: "confirmations.exitWhenActive") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(confirmExitWhenActive, forKey: "confirmations.exitWhenActive")
        }
    }

    var doubleClickAction: TorrentDoubleClickAction =
        TorrentDoubleClickAction(
            rawValue: UserDefaults.standard.string(forKey: "behavior.doubleClickAction") ?? "details"
        ) ?? .details {
        didSet {
            UserDefaults.standard.set(doubleClickAction.rawValue, forKey: "behavior.doubleClickAction")
        }
    }

    var runExternalProgramEnabled: Bool =
        UserDefaults.standard.bool(forKey: "completion.externalProgramEnabled") {
        didSet {
            UserDefaults.standard.set(runExternalProgramEnabled, forKey: "completion.externalProgramEnabled")
        }
    }

    var externalProgramCommand: String =
        UserDefaults.standard.string(forKey: "completion.externalProgramCommand") ?? "" {
        didSet {
            UserDefaults.standard.set(externalProgramCommand, forKey: "completion.externalProgramCommand")
        }
    }

    /// Update feed (appcast.xml root URL). Release builds publish the appcast
    /// as a GitHub Release asset; clearing the field disables Sparkle checks.
    nonisolated static let defaultUpdateFeedURL =
        "https://github.com/Harshsanket/drift/releases/latest/download/appcast.xml"

    nonisolated static func savedUpdateFeed(in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: "update.feedURL") ?? defaultUpdateFeedURL
    }

    var updateFeedURL: String = AppSettings.savedUpdateFeed() {
        didSet {
            UserDefaults.standard.set(updateFeedURL, forKey: "update.feedURL")
            writeProbeLog("[settings] updateFeedURL set=\(!updateFeedURL.isEmpty)")
        }
    }

    /// Whether Sparkle schedules signed update checks in the background.
    var updateAuto: Bool =
        (UserDefaults.standard.object(forKey: "updates.autoCheckOnLaunch") as? Bool)
            ?? UserDefaults.standard.object(forKey: "update.auto") as? Bool ?? true {
        didSet {
            guard oldValue != updateAuto else { return }
            UserDefaults.standard.set(updateAuto, forKey: "update.auto")
            UserDefaults.standard.removeObject(forKey: "updates.autoCheckOnLaunch")
            writeProbeLog("[settings] updateAuto=\(updateAuto ? "on" : "off")")
            UpdateService.shared.automaticChecksChanged()
        }
    }
}
