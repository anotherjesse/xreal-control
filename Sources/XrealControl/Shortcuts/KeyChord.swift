import AppKit
import Carbon.HIToolbox

struct KeyChord: Codable, Hashable, Sendable {
    let key: UInt32
    let modifiers: UInt32

    init(key: Int, modifiers: UInt32 = UInt32(controlKey | optionKey | cmdKey)) {
        self.key = UInt32(key)
        self.modifiers = modifiers
    }

    init?(event: NSEvent) {
        var flags: UInt32 = 0
        if event.modifierFlags.contains(.control) { flags |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { flags |= UInt32(optionKey) }
        if event.modifierFlags.contains(.shift) { flags |= UInt32(shiftKey) }
        if event.modifierFlags.contains(.command) { flags |= UInt32(cmdKey) }
        self.init(key: Int(event.keyCode), modifiers: flags)
        if !isValid { return nil }
    }

    static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    var isValid: Bool {
        guard key < 128, ![kVK_Escape, kVK_Delete, kVK_ForwardDelete, kVK_CapsLock,
                            kVK_Command, kVK_Control, kVK_Option, kVK_Shift, kVK_Function,
                            kVK_RightControl, kVK_RightOption, kVK_RightShift].contains(Int(key)),
              modifiers & ~UInt32(controlKey | cmdKey | shiftKey | optionKey) == 0
        else { return false }
        return modifiers & UInt32(cmdKey | controlKey | optionKey) != 0 || Self.functionKeys.contains(Int(key))
    }

    @MainActor var label: String {
        var value = ""
        if modifiers & UInt32(controlKey) != 0 { value += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { value += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { value += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { value += "⌘" }
        return value + keyName
    }

    @MainActor private var keyName: String {
        let special = [kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                       kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Home: "↖", kVK_End: "↘",
                       kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤"]
        if let label = special[Int(key)] { return label }
        if let index = Self.functionKeys.firstIndex(of: Int(key)) { return "F\(index + 1)" }

        // Display the actual keyboard layout, while registration uses the
        // physical key code even when the input source changes.
        if let input = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let raw = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            if let bytes = CFDataGetBytePtr(data) {
                let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
                var deadKey: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 8)
                let status = UCKeyTranslate(layout, UInt16(key), UInt16(kUCKeyActionDisplay), 0,
                                            UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysMask),
                                            &deadKey, chars.count, &length, &chars)
                if status == noErr, length > 0 {
                    return String(utf16CodeUnits: chars, count: length).uppercased()
                }
            }
        }
        return "Key \(key)"
    }
}

struct ShortcutBinding: Codable, Equatable, Sendable {
    var chord: KeyChord
    var enabled = true
}

struct ShortcutPreferences: Codable, Equatable, Sendable {
    var enabled = true
    var bindings: [ShortcutAction: ShortcutBinding] = [
        .panel: .init(chord: .init(key: kVK_ANSI_X)),
        .fullSBS: .init(chord: .init(key: kVK_ANSI_3)),
        .real3D: .init(chord: .init(key: kVK_ANSI_D)),
        .brighter: .init(chord: .init(key: kVK_UpArrow)),
        .dimmer: .init(chord: .init(key: kVK_DownArrow)),
        .toggleTint: .init(chord: .init(key: kVK_ANSI_T)),
        .follow: .init(chord: .init(key: kVK_ANSI_F)),
        .stabilizer: .init(chord: .init(key: kVK_ANSI_S)),
        .recenter: .init(chord: .init(key: kVK_ANSI_R)),
    ]
}
