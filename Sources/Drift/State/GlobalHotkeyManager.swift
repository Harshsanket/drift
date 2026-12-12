// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon.HIToolbox
import Foundation

/// Registers system-wide Carbon hotkeys so essential Drift shortcuts (such as
/// Quick Add Torrent from clipboard) work even while Drift is in the background.
@MainActor
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    private static let signature: OSType = 0x44524654 // 'DRFT'
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var actionByID: [UInt32: ShortcutAction] = [:]
    private var handlerRef: EventHandlerRef?
    private weak var model: ListViewModel?
    private var installed = false

    func install(model: ListViewModel) {
        self.model = model
        guard !installed else {
            reregister()
            return
        }
        installed = true

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let id = hotKeyID.id
                Task { @MainActor in
                    GlobalHotkeyManager.shared.handleHotKey(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &handlerRef
        )

        NotificationCenter.default.addObserver(
            forName: .driftShortcutsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reregister() }
        }

        reregister()
    }

    private func reregister() {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        actionByID.removeAll()

        guard AppSettings.shared.runInBackground,
              ShortcutSettings.shared.globalShortcutsEnabled else { return }

        var nextID: UInt32 = 1
        for action in ShortcutAction.allCases where action.isGlobal {
            guard let binding = ShortcutSettings.shared.binding(for: action),
                  let keyCode = binding.carbonKeyCode else { continue }
            let id = nextID
            nextID += 1
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                keyCode,
                binding.carbonModifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs[id] = ref
                actionByID[id] = action
            }
        }
    }

    private func handleHotKey(id: UInt32) {
        guard let action = actionByID[id] else { return }
        switch action {
        case .addTorrent:
            NSApp.activate(ignoringOtherApps: true)
            if let openQuickAdd = WindowOpener.openQuickAdd {
                openQuickAdd()
            } else {
                WindowOpener.openMain?()
                model?.showAddSheet = true
            }
        case .openDrift:
            NSApp.activate(ignoringOtherApps: true)
            WindowOpener.openMain?()
        case .pauseAll:
            model?.pauseAll()
        case .resumeAll:
            model?.resumeAll()
        case .toggleTunnel:
            let tunnel = TunnelService.shared
            if !tunnel.enabled, tunnel.storedProfileText() == nil {
                NSApp.activate(ignoringOtherApps: true)
                model?.tunnelSettingsRequest += 1
                WindowOpener.openSettings?()
            } else {
                tunnel.enabled.toggle()
            }
        case .toggleAltSpeed:
            model?.toggleAlternativeSpeed()
        case .createTorrent, .openDownloads, .openSettings:
            break
        }
    }
}
