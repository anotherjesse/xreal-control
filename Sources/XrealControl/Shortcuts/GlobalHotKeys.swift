import AppKit
import Carbon.HIToolbox

@MainActor
protocol HotKeyRegistering: AnyObject {
    var onPress: ((ShortcutAction) -> Void)? { get set }
    func register(_ chord: KeyChord, for action: ShortcutAction) -> Bool
    func unregisterAll()
}

/// Register specific combinations with the system. No global event monitor,
/// Accessibility access or keyboard input recording is required.
@MainActor
final class GlobalHotKeys: HotKeyRegistering {
    private nonisolated static let signature: UInt32 = 0x58524354 // XRCT
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var down: Set<UInt32> = []
    private var handler: EventHandlerRef?
    var onPress: ((ShortcutAction) -> Void)?

    init() {
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == GlobalHotKeys.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let registry = Unmanaged<GlobalHotKeys>.fromOpaque(context).takeUnretainedValue()
            let number = id.id
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { registry.handle(id: number, pressed: pressed) }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func register(_ chord: KeyChord, for action: ShortcutAction) -> Bool {
        guard handler != nil, chord.isValid,
              let index = ShortcutAction.allCases.firstIndex(of: action) else { return false }
        let id = EventHotKeyID(signature: Self.signature, id: UInt32(index + 1))
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(chord.key, chord.modifiers, id, GetApplicationEventTarget(),
                                         UInt32(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else { return false }
        refs[id.id] = ref
        return true
    }

    private func handle(id: UInt32, pressed: Bool) {
        guard refs[id] != nil else { return }
        if !pressed { down.remove(id); return }
        let action = ShortcutAction.allCases[Int(id) - 1]
        guard down.insert(id).inserted || action == .brighter || action == .dimmer else { return }
        onPress?(action)
    }

    func unregisterAll() {
        refs.values.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        down.removeAll()
    }

    func stop() {
        unregisterAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
