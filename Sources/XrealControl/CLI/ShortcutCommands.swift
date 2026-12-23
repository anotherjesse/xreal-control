import AppKit
import Carbon.HIToolbox

extension ShortcutAction {
    var cliName: String {
        switch self {
        case .panel: "panel"
        case .toggleTint: "tint"
        case .cycleTint: "cycle-tint"
        case .fullSBS: "sbs"
        case .real3D: "real3d"
        case .sideView: "side-view"
        case .ultraWide: "ultrawide"
        case .wearDetection: "wear"
        case .mirroring: "mirror"
        default: rawValue
        }
    }
}

extension KeyChord {
    // Stable physical names for scripts, even when the user's input source
    // changes. The graphical editor still displays the current layout.
    private static let keys: [String: Int] = {
        let codes = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                     kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                     kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                     kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                     kVK_ANSI_Y, kVK_ANSI_Z, kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3,
                     kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        var keys = Dictionary(uniqueKeysWithValues: zip("abcdefghijklmnopqrstuvwxyz0123456789".map(String.init), codes))
        for (index, key) in functionKeys.enumerated() { keys["f\(index + 1)"] = key }
        keys.merge(["up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
                    "space": kVK_Space, "tab": kVK_Tab, "return": kVK_Return, "home": kVK_Home, "end": kVK_End,
                    "pageup": kVK_PageUp, "pagedown": kVK_PageDown, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
                    "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "/": kVK_ANSI_Slash, ".": kVK_ANSI_Period,
                    ",": kVK_ANSI_Comma, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "\\": kVK_ANSI_Backslash]) { a, _ in a }
        return keys
    }()

    private static let flags = [("ctrl", controlKey), ("opt", optionKey), ("shift", shiftKey), ("cmd", cmdKey)]

    init?(combination: String) {
        var parts = combination.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.popLast(),
              let code = Self.keys[name] ?? (name.hasPrefix("key") ? Int(name.dropFirst(3)) : nil),
              (0..<128).contains(code) else { return nil }
        var mask: UInt32 = 0
        for part in parts {
            let alias = ["control": "ctrl", "option": "opt", "alt": "opt", "command": "cmd"][part] ?? part
            guard let flag = Self.flags.first(where: { $0.0 == alias })?.1, mask & UInt32(flag) == 0 else { return nil }
            mask |= UInt32(flag)
        }
        self.init(key: code, modifiers: mask)
        if !isValid { return nil }
    }

    var combination: String {
        let prefix = Self.flags.compactMap { modifiers & UInt32($0.1) != 0 ? $0.0 : nil }
        let name = Self.keys.first { $0.value == Int(key) }?.key ?? "key\(key)"
        return (prefix + [name]).joined(separator: "+")
    }
}

@MainActor
enum ShortcutCommands {
    static func run(_ args: [String], defaults: UserDefaults, checkAvailability: Bool = true) throws -> CLIOutput {
        let manager = ShortcutManager(registry: nil, defaults: defaults)
        let old = manager.preferences
        var filter: ShortcutAction?
        switch args {
        case [], ["list"]: break
        case ["on"], ["off"]: manager.setEnabled(args[0] == "on")
        case ["reset"]: manager.restoreDefaults()
        default:
            guard args.count <= 2, let name = args.first,
                  let action = ShortcutAction.allCases.first(where: { $0.cliName == name }) else {
                throw CLIError.usage("Run xreal shortcuts to list actions and their bindings.")
            }
            filter = action
            if args.count == 2 {
                switch args[1] {
                case "on", "off":
                    guard old.bindings[action] != nil else { throw CLIError.usage("Assign a key combination first.") }
                    manager.setEnabled(args[1] == "on", for: action)
                case "clear": manager.clear(action)
                default:
                    guard let chord = KeyChord(combination: args[1]) else {
                        throw CLIError.usage("Use a combination such as ctrl+opt+cmd+d, or a function key.")
                    }
                    if checkAvailability, old.enabled, old.bindings[action]?.chord != chord,
                       !old.bindings.values.contains(where: { $0.chord == chord }) {
                        let probe = GlobalHotKeys()
                        defer { probe.stop() }
                        guard probe.register(chord, for: action) else {
                            throw CLIError.operation("This shortcut is in use. Choose a different combination.")
                        }
                    }
                    manager.assign(chord, to: action)
                    if let message = manager.message { throw CLIError.usage(message) }
                }
            }
        }
        let prefs = manager.preferences
        if old != prefs {
            defaults.synchronize()
            if checkAvailability { DesktopBridge.post(.reloadShortcuts) }
        }
        var lines = ["Global shortcuts " + (prefs.enabled ? "on" : "off")]
        var records = [[String: Any]]()
        for action in ShortcutAction.allCases where filter == nil || filter == action {
            let binding = prefs.bindings[action]
            let enabled = binding?.enabled == true
            let chord = binding?.chord.combination
            let label = (chord ?? "unassigned") + (binding != nil && !enabled ? " (off)" : "")
            lines.append(CLIOutput.row(action.cliName, label))
            records.append(["action": action.cliName, "keys": chord as Any? ?? NSNull(), "enabled": enabled])
        }
        return CLIOutput(lines.joined(separator: "\n"), ["enabled": prefs.enabled, "bindings": records])
    }
}
