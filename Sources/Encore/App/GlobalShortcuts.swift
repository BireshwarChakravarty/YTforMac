import AppKit
import Carbon.HIToolbox

/// System-wide shortcuts that work while another app is in front:
/// Control-Option-Command with P (play/pause), → (next), ← (previous),
/// ↑ / ↓ (volume). Carbon hot keys need no Accessibility permission.
@MainActor
final class GlobalShortcuts {
    static let shared = GlobalShortcuts()

    private var refs: [EventHotKeyRef?] = []
    private var handler: EventHandlerRef?
    private var actions: [UInt32: @MainActor () -> Void] = [:]

    func setEnabled(_ on: Bool) {
        on ? register() : unregister()
    }

    private func register() {
        guard refs.isEmpty else { return }
        let model = AppModel.shared
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let keys: [(UInt32, @MainActor () -> Void)] = [
            (UInt32(kVK_ANSI_P), { model.player.togglePlayPause() }),
            (UInt32(kVK_RightArrow), { model.player.next() }),
            (UInt32(kVK_LeftArrow), { model.player.previous() }),
            (UInt32(kVK_UpArrow), { model.player.setVolume(model.player.volume + 8) }),
            (UInt32(kVK_DownArrow), { model.player.setVolume(model.player.volume - 8) }),
        ]
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                let key = id.id
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { GlobalShortcuts.shared.actions[key]?() }
                }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        for (i, (code, action)) in keys.enumerated() {
            let id = UInt32(i + 1)
            actions[id] = action
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: OSType(0x456E_6372), id: id)   // "Encr"
            if RegisterEventHotKey(code, mods, hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr {
                refs.append(ref)
            }
        }
    }

    private func unregister() {
        for ref in refs { if let ref { UnregisterEventHotKey(ref) } }
        refs = []
        actions = [:]
    }
}
