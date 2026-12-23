import AppKit
import Carbon.HIToolbox
import Observation

@MainActor @Observable
final class ShortcutManager {
    private let defaults: UserDefaults
    // The CLI only edits preferences. The menu bar owns all active bindings.
    private let registry: (any HotKeyRegistering)?
    private static let storageKey = "shortcutPreferences.v2"
    private(set) var preferences: ShortcutPreferences
    private(set) var recording: ShortcutAction?
    private(set) var unavailable: Set<ShortcutAction> = []
    private(set) var message: String?

    init(registry: (any HotKeyRegistering)?, defaults: UserDefaults = .standard) {
        self.registry = registry
        self.defaults = defaults
        func load(_ key: String) -> ShortcutPreferences? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ShortcutPreferences.self, from: $0) }
        }
        if let saved = load(Self.storageKey) {
            preferences = saved
        } else if var previous = load("shortcutPreferences.v1") {
            // Preserve custom keys (including paused ones) when upgrading.
            if let new = ShortcutPreferences().bindings[.real3D],
               !previous.bindings.values.contains(where: { $0.chord == new.chord }) {
                previous.bindings[.real3D] = new
            }
            preferences = previous
            persist()
        } else {
            preferences = ShortcutPreferences()
        }
        register()
    }

    func reload() {
        guard let data = defaults.data(forKey: Self.storageKey),
              let updated = try? JSONDecoder().decode(ShortcutPreferences.self, from: data),
              updated != preferences else { return }
        recording = nil
        message = nil
        preferences = updated
        register()
    }

    func label(for action: ShortcutAction) -> String? {
        guard preferences.enabled, let binding = preferences.bindings[action],
              binding.enabled, !unavailable.contains(action) else { return nil }
        return binding.chord.label
    }

    func setEnabled(_ enabled: Bool, for action: ShortcutAction? = nil) {
        if let action { preferences.bindings[action]?.enabled = enabled }
        else { preferences.enabled = enabled }
        save()
    }

    func beginRecording(_ action: ShortcutAction) {
        message = nil
        recording = action
        registry?.unregisterAll()
    }

    func cancelRecording() {
        guard recording != nil else { return }
        recording = nil
        message = nil
        register()
    }

    func capture(_ event: NSEvent) {
        guard let action = recording, !event.isARepeat else { return }
        switch Int(event.keyCode) {
        case kVK_Escape: cancelRecording()
        case kVK_Delete, kVK_ForwardDelete: clear(action)
        default:
            guard let chord = KeyChord(event: event) else {
                message = "Include Control, Option or Command, or press a function key."
                return
            }
            assign(chord, to: action)
        }
    }

    func assign(_ chord: KeyChord, to action: ShortcutAction) {
        guard chord.isValid else { return }
        if let duplicate = preferences.bindings.first(where: { $0.key != action && $0.value.chord == chord }) {
            message = "Already assigned to “\(duplicate.key.title)”. Try another combination."
            return
        }
        let previous = preferences.bindings[action]
        preferences.bindings[action] = ShortcutBinding(chord: chord)
        recording = nil
        message = nil
        register()
        if unavailable.contains(action) {
            preferences.bindings[action] = previous
            register()
            message = "That shortcut is unavailable. Your previous settings are unchanged."
        } else { persist() }
    }

    func clear(_ action: ShortcutAction) {
        preferences.bindings[action] = nil
        save()
    }

    func restoreDefaults() {
        preferences.bindings = ShortcutPreferences().bindings
        save()
    }

    private func save() {
        recording = nil
        message = nil
        register()
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.storageKey) }
    }

    private func register() {
        guard let registry else { return }
        registry.unregisterAll()
        unavailable.removeAll()
        guard preferences.enabled else { return }
        for action in ShortcutAction.allCases {
            guard let binding = preferences.bindings[action], binding.enabled else { continue }
            if !registry.register(binding.chord, for: action) { unavailable.insert(action) }
        }
    }
}
