// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon.HIToolbox
import Foundation
import Observation
import SwiftUI

enum ShortcutAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case openDrift
    case addTorrent
    case createTorrent
    case openDownloads
    case pauseAll
    case resumeAll
    case toggleTunnel
    case toggleAltSpeed
    case openSettings

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openDrift: "Open Drift Window"
        case .addTorrent: "Add Torrent…"
        case .createTorrent: "Create Torrent…"
        case .openDownloads: "Open Downloads…"
        case .pauseAll: "Pause All Transfers"
        case .resumeAll: "Resume All Transfers"
        case .toggleTunnel: "Toggle Built-in VPN"
        case .toggleAltSpeed: "Toggle Alternative Speed"
        case .openSettings: "Settings…"
        }
    }

    /// Two-key default bindings (1 modifier + 1 key).
    var defaultBinding: KeyBinding {
        switch self {
        case .openDrift: KeyBinding(key: "1", command: false, option: false, shift: false, control: true)
        case .addTorrent: KeyBinding(key: "o", command: false, option: false, shift: false, control: true)
        case .createTorrent: KeyBinding(key: "n", command: true, option: false, shift: false, control: false)
        case .openDownloads: KeyBinding(key: "d", command: true, option: false, shift: false, control: false)
        case .pauseAll: KeyBinding(key: "p", command: false, option: false, shift: false, control: true)
        case .resumeAll: KeyBinding(key: "r", command: false, option: false, shift: false, control: true)
        case .toggleTunnel: KeyBinding(key: "t", command: false, option: false, shift: false, control: true)
        case .toggleAltSpeed: KeyBinding(key: "s", command: false, option: false, shift: false, control: true)
        case .openSettings: KeyBinding(key: ",", command: true, option: false, shift: false, control: false)
        }
    }

    /// Actions registered system-wide so they fire even when Drift is in the background.
    var isGlobal: Bool {
        switch self {
        case .openDrift, .addTorrent, .pauseAll, .resumeAll, .toggleTunnel, .toggleAltSpeed:
            true
        case .createTorrent, .openDownloads, .openSettings:
            false
        }
    }
}

struct KeyBinding: Codable, Equatable, Sendable {
    var key: String
    var command: Bool
    var option: Bool
    var shift: Bool
    var control: Bool

    var modifierCount: Int {
        (command ? 1 : 0) + (option ? 1 : 0) + (shift ? 1 : 0) + (control ? 1 : 0)
    }

    var displayString: String {
        keyParts.joined(separator: " + ")
    }

    /// Individual modifier/key symbols in standard macOS order (1–2 modifiers + 1 key).
    var keyParts: [String] {
        var parts: [String] = []
        if control { parts.append("⌃") }
        if option { parts.append("⌥") }
        if shift { parts.append("⇧") }
        if command { parts.append("⌘") }
        parts.append(key.uppercased())
        return parts
    }

    /// Fixed 3-slot keycap representation: `[mod1, mod2, key]`, where slot 0 is
    /// empty (`""`) for 2-key shortcuts.
    var threeSlotTokens: [String] {
        let parts = keyParts
        if parts.count == 2 {
            return ["", parts[0], parts[1]]
        }
        if parts.count >= 3 {
            return [parts[0], parts[1], parts[2]]
        }
        return ["", "", parts.first ?? ""]
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var mods: SwiftUI.EventModifiers = []
        if command { mods.insert(.command) }
        if option { mods.insert(.option) }
        if shift { mods.insert(.shift) }
        if control { mods.insert(.control) }
        return mods
    }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if command { flags.insert(.command) }
        if option { flags.insert(.option) }
        if shift { flags.insert(.shift) }
        if control { flags.insert(.control) }
        return flags
    }

    var carbonModifiers: UInt32 {
        var mods: UInt32 = 0
        if command { mods |= UInt32(cmdKey) }
        if option { mods |= UInt32(optionKey) }
        if shift { mods |= UInt32(shiftKey) }
        if control { mods |= UInt32(controlKey) }
        return mods
    }

    var carbonKeyCode: UInt32? {
        Self.keyCodeMap[key.lowercased()]
    }

    var keyEquivalent: KeyEquivalent? {
        guard let ch = key.lowercased().first else { return nil }
        return KeyEquivalent(ch)
    }

    init(key: String, command: Bool, option: Bool, shift: Bool, control: Bool) {
        self.key = key.lowercased()
        self.command = command
        self.option = option
        self.shift = shift
        self.control = control
    }

    /// Requires 1–2 modifiers + 1 key (2 to 3 keys total).
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let count = (flags.contains(.command) ? 1 : 0)
            + (flags.contains(.option) ? 1 : 0)
            + (flags.contains(.shift) ? 1 : 0)
            + (flags.contains(.control) ? 1 : 0)
        guard (1...2).contains(count),
              flags.contains(.command) || flags.contains(.option) || flags.contains(.control) else {
            return nil
        }
        guard let chars = event.charactersIgnoringModifiers?.lowercased(),
              let ch = chars.first,
              !ch.isWhitespace,
              ch.isASCII,
              Self.keyCodeMap[String(ch)] != nil else {
            return nil
        }
        self.init(
            key: String(ch),
            command: flags.contains(.command),
            option: flags.contains(.option),
            shift: flags.contains(.shift),
            control: flags.contains(.control)
        )
    }

    private static let keyCodeMap: [String: UInt32] = [
        "a": UInt32(kVK_ANSI_A), "b": UInt32(kVK_ANSI_B), "c": UInt32(kVK_ANSI_C),
        "d": UInt32(kVK_ANSI_D), "e": UInt32(kVK_ANSI_E), "f": UInt32(kVK_ANSI_F),
        "g": UInt32(kVK_ANSI_G), "h": UInt32(kVK_ANSI_H), "i": UInt32(kVK_ANSI_I),
        "j": UInt32(kVK_ANSI_J), "k": UInt32(kVK_ANSI_K), "l": UInt32(kVK_ANSI_L),
        "m": UInt32(kVK_ANSI_M), "n": UInt32(kVK_ANSI_N), "o": UInt32(kVK_ANSI_O),
        "p": UInt32(kVK_ANSI_P), "q": UInt32(kVK_ANSI_Q), "r": UInt32(kVK_ANSI_R),
        "s": UInt32(kVK_ANSI_S), "t": UInt32(kVK_ANSI_T), "u": UInt32(kVK_ANSI_U),
        "v": UInt32(kVK_ANSI_V), "w": UInt32(kVK_ANSI_W), "x": UInt32(kVK_ANSI_X),
        "y": UInt32(kVK_ANSI_Y), "z": UInt32(kVK_ANSI_Z),
        "0": UInt32(kVK_ANSI_0), "1": UInt32(kVK_ANSI_1), "2": UInt32(kVK_ANSI_2),
        "3": UInt32(kVK_ANSI_3), "4": UInt32(kVK_ANSI_4), "5": UInt32(kVK_ANSI_5),
        "6": UInt32(kVK_ANSI_6), "7": UInt32(kVK_ANSI_7), "8": UInt32(kVK_ANSI_8),
        "9": UInt32(kVK_ANSI_9),
        ",": UInt32(kVK_ANSI_Comma), ".": UInt32(kVK_ANSI_Period), "/": UInt32(kVK_ANSI_Slash),
        "-": UInt32(kVK_ANSI_Minus), "=": UInt32(kVK_ANSI_Equal), "[": UInt32(kVK_ANSI_LeftBracket),
        "]": UInt32(kVK_ANSI_RightBracket), ";": UInt32(kVK_ANSI_Semicolon), "'": UInt32(kVK_ANSI_Quote),
        "\\": UInt32(kVK_ANSI_Backslash), "`": UInt32(kVK_ANSI_Grave),
    ]
}

@MainActor
@Observable
final class ShortcutSettings {
    static let shared = ShortcutSettings()

    private static let storageKey = "drift.shortcuts.v2"
    private static let globalEnabledKey = "drift.shortcuts.globalEnabled"
    private let defaults: UserDefaults
    private(set) var bindings: [String: KeyBinding]
    var globalShortcutsEnabled: Bool {
        didSet {
            guard oldValue != globalShortcutsEnabled else { return }
            defaults.set(globalShortcutsEnabled, forKey: Self.globalEnabledKey)
            NotificationCenter.default.post(name: .driftShortcutsChanged, object: nil)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.globalEnabledKey) != nil {
            globalShortcutsEnabled = defaults.bool(forKey: Self.globalEnabledKey)
        } else {
            globalShortcutsEnabled = true
        }
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: KeyBinding].self, from: data) {
            bindings = decoded
        } else {
            var initial: [String: KeyBinding] = [:]
            for action in ShortcutAction.allCases {
                initial[action.rawValue] = action.defaultBinding
            }
            bindings = initial
        }
    }

    func binding(for action: ShortcutAction) -> KeyBinding? {
        if let explicit = bindings[action.rawValue] {
            return explicit
        }
        if bindings["cleared.\(action.rawValue)"] != nil {
            return nil
        }
        return action.defaultBinding
    }

    func setBinding(_ binding: KeyBinding?, for action: ShortcutAction) {
        if let binding {
            bindings.removeValue(forKey: "cleared.\(action.rawValue)")
            for other in ShortcutAction.allCases where other != action {
                if self.binding(for: other) == binding {
                    bindings.removeValue(forKey: other.rawValue)
                    bindings["cleared.\(other.rawValue)"] = KeyBinding(key: "", command: false, option: false, shift: false, control: false)
                }
            }
            bindings[action.rawValue] = binding
        } else {
            bindings.removeValue(forKey: action.rawValue)
            bindings["cleared.\(action.rawValue)"] = KeyBinding(key: "", command: false, option: false, shift: false, control: false)
        }
        persist()
    }

    func resetAll() {
        var fresh: [String: KeyBinding] = [:]
        for action in ShortcutAction.allCases {
            fresh[action.rawValue] = action.defaultBinding
        }
        bindings = fresh
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(bindings) {
            defaults.set(data, forKey: Self.storageKey)
        }
        NotificationCenter.default.post(name: .driftShortcutsChanged, object: nil)
    }
}

extension Notification.Name {
    static let driftShortcutsChanged = Notification.Name("drift.shortcutsChanged")
}
