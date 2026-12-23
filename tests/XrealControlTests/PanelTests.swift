import AppKit
import SwiftUI
import Testing
@testable import XrealControl

@MainActor
private final class PreviewKeys: HotKeyRegistering {
    var onPress: ((ShortcutAction) -> Void)?
    func register(_ chord: KeyChord, for action: ShortcutAction) -> Bool { true }
    func unregisterAll() {}
}

private actor TestClient: GlassesClient {
    var failure: DeviceError?
    var commands: [DeviceCommand] = []

    func fail(_ error: DeviceError?) { failure = error }

    func perform(_ command: DeviceCommand, previous: GlassesState) async throws -> DeviceUpdate {
        commands.append(command)
        if let failure { throw failure }
        var state = previous
        if state.firmware.isEmpty {
            state = GlassesState(name: "XREAL 1S", firmware: "1.9", brightness: 6, tint: .medium, lastTint: .medium,
                                 mode: .follow, modeIsLive: true, ultraWide: false, inputMode: .normal, screenSize: 105,
                                 distance: 40, features: [.stabilizer: true, .wearDetection: true])
        }
        let change = try command.resolve(in: state)
        if let change { state.record(change) }
        return DeviceUpdate(state: state, action: change)
    }
}

@MainActor
struct PanelTests {
    private func waitUntilIdle(_ model: ControlModel) async throws {
        for _ in 0..<500 {
            if !model.busy { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Device queue failed to drain")
    }

    @Test func sliderCoalescingAndConnectionLoss() async throws {
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = TestClient()
        let controls = ControlModel(client: client, defaults: defaults)
        controls.refresh()
        try await waitUntilIdle(controls)
        #expect(controls.connected)
        controls.apply(.brightness(3))
        controls.apply(.brightness(4))
        controls.apply(.brightness(5))
        controls.shortcut(.brighter)
        controls.shortcut(.brighter)
        #expect(controls.preview.brightness == 5)
        try await waitUntilIdle(controls)
        #expect(controls.state.brightness == 7)
        #expect(await client.commands == [.refresh, .set(.brightness(5)), .shortcut(.brighter), .shortcut(.brighter)])
        await client.fail(.rejected(10001))
        controls.apply(.tint(.dark))
        #expect(controls.preview.tint == .dark)
        try await waitUntilIdle(controls)
        #expect(controls.preview.tint == .medium)
        #expect(controls.connected)
        await client.fail(.offline)
        controls.apply(.tint(.dark))
        controls.apply(.inputMode(.fullSBS))
        try await waitUntilIdle(controls)
        #expect(!controls.connected)
        #expect(controls.state.lastTint == .medium)
        await client.fail(nil)
        controls.refresh()
        try await waitUntilIdle(controls)
        #expect(controls.connected && controls.state.inputMode == .normal)
        #expect(await client.commands.contains(.set(.inputMode(.fullSBS))) == false)
    }

    @Test func rejectedInputModeRollsBackBothSwitches() async throws {
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = TestClient()
        let controls = ControlModel(client: client, defaults: defaults)
        controls.refresh()
        try await waitUntilIdle(controls)
        controls.apply(.inputMode(.fullSBS))
        try await waitUntilIdle(controls)
        #expect(controls.state.inputMode == .fullSBS)
        await client.fail(.rejected(10001))
        controls.apply(.inputMode(.real3D))
        #expect(controls.preview.inputMode == .real3D)
        try await waitUntilIdle(controls)
        #expect(controls.preview.inputMode == .fullSBS)
        #expect(controls.connected)
    }

    @Test func usesAvailableSymbols() {
        let names = Set(ShortcutAction.allCases.map(\.symbol)
                        + Feature.allCases.map(\.symbol) + SpatialMode.allCases.map(\.symbol) + InputMode.allCases.map(\.symbol)
                        + ["keyboard", "sunglasses", "cable.connector", "gauge.with.dots.needle.50percent"])
        for name in names {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    #if DEBUG
    @Test func panelSwitchesAndKeyboardShortcutsShareTheSameInput() async throws {
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controls = ControlModel(client: PreviewGlasses(), defaults: defaults)
        var messages: [String] = []
        controls.feedback = { _, message in messages.append(message) }
        controls.refresh()
        try await waitUntilIdle(controls)
        #expect(controls.preview.inputMode == .normal)
        controls.apply(.inputMode(.real3D))
        #expect(controls.preview.inputMode == .real3D)
        try await waitUntilIdle(controls)
        controls.shortcut(.fullSBS)
        try await waitUntilIdle(controls)
        #expect(controls.state.inputMode == .fullSBS)
        controls.shortcut(.real3D)
        try await waitUntilIdle(controls)
        #expect(controls.state.inputMode == .real3D)
        controls.shortcut(.real3D)
        try await waitUntilIdle(controls)
        #expect(controls.state.inputMode == .normal)
        #expect(messages == ["Full SBS", "REAL 3D", "Normal 2D"])
    }

    @Test func panelAdaptsToCompactScreens() async throws {
        _ = NSApplication.shared
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = TestClient()
        let controls = ControlModel(client: client, defaults: defaults)
        let displays = DisplayController(system: PreviewDisplays())
        let shortcuts = ShortcutManager(registry: PreviewKeys(), defaults: defaults)
        controls.refresh()
        displays.refresh()
        try await waitUntilIdle(controls)
        for (name, limit, appearance) in [("light", 800, NSAppearance.Name.aqua),
                                           ("dark", 800, .darkAqua), ("short", 435, .darkAqua), ("more", 800, .darkAqua),
                                           ("depth-legacy", 800, .darkAqua), ("depth", 800, .aqua),
                                           ("depth-short", 435, .aqua),
                                           ("offline", 800, .aqua)] {
            if name == "depth-legacy" {
                controls.apply(.inputMode(.real3D))
                try await waitUntilIdle(controls)
            } else if name == "depth" {
                controls.apply(.depthEffect(.natural))
                try await waitUntilIdle(controls)
            }
            if name == "offline" {
                await client.fail(.offline)
                controls.refresh()
                try await waitUntilIdle(controls)
            }
            displays.panelHeightLimit = CGFloat(limit)
            let view = ControlPanel(controls: controls, displays: displays, shortcuts: shortcuts,
                                    openShortcuts: {}, startAtLogin: {}, more: name == "more")
            let host = NSHostingView(rootView: view.environment(\.appearsActive, true))
            host.appearance = NSAppearance(named: appearance)
            let size = host.fittingSize
            #expect(size.width == 358)
            #expect(size.height <= CGFloat(limit))
            if limit < 500 { #expect(size.height == CGFloat(limit)) }
            else if name == "offline" || name == "more" { #expect(size.height < 500) }
            else if name.hasPrefix("depth") { #expect((655...735).contains(size.height)) }
            else { #expect((545...640).contains(size.height)) }
            if let directory = ProcessInfo.processInfo.environment["XREAL_PREVIEWS"] {
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
            }
        }
    }
    #endif
}
