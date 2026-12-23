import AppKit
import Carbon.HIToolbox
import Testing
@testable import XrealControl

@MainActor
private final class FakeKeys: HotKeyRegistering {
    var onPress: ((ShortcutAction) -> Void)?
    var assigned: [ShortcutAction: KeyChord] = [:]
    var blocked: KeyChord?

    func register(_ chord: KeyChord, for action: ShortcutAction) -> Bool {
        guard blocked != chord, !assigned.values.contains(chord) else { return false }
        assigned[action] = chord
        return true
    }
    func unregisterAll() { assigned.removeAll() }
}

@MainActor
struct ShortcutTests {
    private func settings(_ test: (FakeKeys, UserDefaults, ShortcutManager) -> Void) {
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = FakeKeys()
        let manager = ShortcutManager(registry: registry, defaults: defaults)
        test(registry, defaults, manager)
    }

    @Test func shortcutsCanBeDisabledWithoutLosingAssignments() {
        settings { registry, defaults, manager in
            #expect(registry.assigned[.fullSBS]?.key == UInt32(kVK_ANSI_3))
            #expect(registry.assigned[.real3D] == KeyChord(key: kVK_ANSI_D))
            let chord = KeyChord(key: kVK_ANSI_J, modifiers: UInt32(controlKey | shiftKey))
            manager.beginRecording(.cycleTint)
            #expect(registry.assigned.isEmpty)
            manager.assign(chord, to: .cycleTint)
            #expect(registry.assigned[.cycleTint] == chord)
            manager.setEnabled(false, for: .cycleTint)
            #expect(registry.assigned[.cycleTint] == nil)
            #expect(manager.preferences.bindings[.cycleTint]?.chord == chord)
            manager.setEnabled(false)
            #expect(registry.assigned.isEmpty)
            let restored = ShortcutManager(registry: registry, defaults: defaults)
            #expect(restored.preferences == manager.preferences)
            #expect(registry.assigned.isEmpty)
            restored.setEnabled(true)
            #expect(registry.assigned[.fullSBS] != nil && registry.assigned[.cycleTint] == nil)
            restored.setEnabled(true, for: .cycleTint)
            #expect(registry.assigned[.cycleTint] == chord)
            restored.clear(.cycleTint)
            #expect(restored.preferences.bindings[.cycleTint] == nil)
        }
    }

    @Test func upgradePreservesExistingKeysAndAClearedReal3DShortcutStaysCleared() throws {
        for conflict in [true, false] {
            let suite = "Test.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var old = ShortcutPreferences()
            old.bindings[.real3D] = nil
            old.bindings[.follow] = nil
            old.enabled = false
            let custom = KeyChord(key: conflict ? kVK_ANSI_D : kVK_ANSI_J)
            old.bindings[.cycleTint] = ShortcutBinding(chord: custom, enabled: false)
            defaults.set(try JSONEncoder().encode(old), forKey: "shortcutPreferences.v1")
            let registry = FakeKeys()
            let upgraded = ShortcutManager(registry: registry, defaults: defaults)
            #expect(registry.assigned.isEmpty)
            var expected = old
            if !conflict { expected.bindings[.real3D] = ShortcutBinding(chord: KeyChord(key: kVK_ANSI_D)) }
            #expect(upgraded.preferences == expected)
            upgraded.setEnabled(true)
            #expect((registry.assigned[.real3D] != nil) == !conflict)
            #expect(registry.assigned[.fullSBS] == KeyChord(key: kVK_ANSI_3))
            upgraded.clear(.real3D)
            let restored = ShortcutManager(registry: registry, defaults: defaults)
            #expect(restored.preferences.bindings[.real3D] == nil)
            #expect(restored.preferences.bindings[.cycleTint] == old.bindings[.cycleTint])
        }
    }

    @Test func real3DCanBeReboundAndPausedWithoutDisablingFullSBS() {
        settings { registry, defaults, manager in
            let chord = KeyChord(key: kVK_ANSI_J, modifiers: UInt32(controlKey | optionKey))
            manager.beginRecording(.real3D)
            manager.assign(chord, to: .real3D)
            #expect(registry.assigned[.real3D] == chord)
            manager.setEnabled(false, for: .real3D)
            let restored = ShortcutManager(registry: registry, defaults: defaults)
            #expect(restored.label(for: .real3D) == nil)
            #expect(restored.preferences.bindings[.real3D]?.chord == chord)
            #expect(registry.assigned[.fullSBS] == KeyChord(key: kVK_ANSI_3))
        }
    }

    @Test func duplicateAndSystemConflictsKeepOriginalSettings() {
        settings { registry, _, manager in
            let initial = registry.assigned
            manager.beginRecording(.fullSBS)
            manager.assign(initial[.panel]!, to: .fullSBS)
            #expect(manager.message != nil && manager.recording == .fullSBS)
            manager.cancelRecording()
            #expect(registry.assigned == initial)
            registry.blocked = KeyChord(key: kVK_ANSI_V)
            manager.beginRecording(.toggleTint)
            manager.assign(registry.blocked!, to: .toggleTint)
            #expect(manager.message != nil && manager.recording == nil)
            #expect(registry.assigned == initial)
            manager.clear(.panel)
            #expect(registry.assigned[.panel] == nil)
            manager.restoreDefaults()
            #expect(registry.assigned == initial)
        }
    }

    @Test func editsWhilePausedStayInactiveUntilReenabled() {
        settings { registry, defaults, manager in
            manager.setEnabled(false)
            manager.beginRecording(.mirroring)
            let alternate = KeyChord(key: kVK_ANSI_M)
            manager.assign(alternate, to: .mirroring)
            #expect(registry.assigned.isEmpty)
            let restored = ShortcutManager(registry: registry, defaults: defaults)
            #expect(!restored.preferences.enabled && restored.label(for: .mirroring) == nil)
            restored.setEnabled(true)
            #expect(registry.assigned[.mirroring] == alternate)
        }
    }

    @Test func unsafeBareKeysAreRejected() {
        #expect(!KeyChord(key: kVK_ANSI_A, modifiers: 0).isValid)
        #expect(!KeyChord(key: kVK_ANSI_A, modifiers: UInt32(shiftKey)).isValid)
        #expect(!KeyChord(key: kVK_Escape).isValid)
        #expect(!KeyChord(key: kVK_Delete).isValid)
        #expect(!KeyChord(key: 130).isValid)
        #expect(KeyChord(key: kVK_F14, modifiers: 0).isValid)
        #expect(KeyChord(key: kVK_DownArrow).label == "⌃⌥⌘↓")
    }
}
