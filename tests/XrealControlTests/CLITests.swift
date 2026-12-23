import AppKit
import Carbon.HIToolbox
import Testing
@testable import XrealControl

@MainActor
struct CLITests {
    private func parse(_ words: String) throws -> CLICommand {
        try CLIArguments(words.split(separator: " ").map(String.init)).command
    }

    @Test func deviceCommandsUseTheSameActionsAsThePanel() throws {
        let cases: [(String, DeviceField, DeviceCommand)] = [
            ("brightness 9", .brightness, .set(.brightness(9))),
            ("brightness up", .brightness, .shortcut(.brighter)),
            ("brightness down", .brightness, .shortcut(.dimmer)),
            ("tint medium", .tint, .set(.tint(.medium))),
            ("tint toggle", .tint, .shortcut(.toggleTint)),
            ("tint cycle", .tint, .shortcut(.cycleTint)),
            ("mode Follow", .mode, .set(.mode(.follow))),
            ("mode anchor", .mode, .set(.mode(.anchor))),
            ("mode side-view", .mode, .set(.mode(.sideView))),
            ("mode UltraWide", .mode, .set(.mode(.ultraWide))),
            ("mode toggle", .mode, .shortcut(.follow)),
            ("toggle follow", .mode, .shortcut(.follow)),
            ("toggle side-view", .mode, .shortcut(.sideView)),
            ("toggle ultrawide", .mode, .shortcut(.ultraWide)),
            ("toggle sbs", .sbs, .shortcut(.fullSBS)),
            ("stabilizer toggle", .stabilizer, .shortcut(.stabilizer)),
            ("sbs on", .sbs, .set(.inputMode(.fullSBS))),
            ("sbs off", .sbs, .disableInput(.fullSBS)),
            ("full-sbs toggle", .sbs, .shortcut(.fullSBS)),
            ("real3d on", .real3d, .set(.inputMode(.real3D))),
            ("real3d off", .real3d, .disableInput(.real3D)),
            ("real-3d toggle", .real3d, .shortcut(.real3D)),
            ("input 2d", .input, .set(.inputMode(.normal))),
            ("input sbs", .input, .set(.inputMode(.fullSBS))),
            ("input real3d", .input, .set(.inputMode(.real3D))),
            ("depth soft", .depth, .set(.depthEffect(.soft))),
            ("depth NATURAL", .depth, .set(.depthEffect(.natural))),
            ("depth enhanced", .depth, .set(.depthEffect(.enhanced))),
            ("depth furious", .depth, .set(.depthEffect(.furious))),
            ("size 130%", .size, .set(.size(130))),
            ("distance 4.1m", .distance, .set(.distance(41))),
            ("wear on", .wear, .set(.feature(.wearDetection, true))),
            ("buttons off", .buttons, .set(.feature(.frameButtons, false))),
        ]
        for (input, field, command) in cases {
            #expect(try parse(input) == .device(field, command))
        }
        for field in DeviceField.allCases {
            #expect(try parse(field.rawValue) == .device(field, .refresh))
        }
        #expect(try parse("recenter") == .device(nil, .set(.recenter)))
        #expect(try parse("") == .status)
        #expect(try parse("status --json") == .status)
    }

    @Test func displayAndApplicationCommands() throws {
        #expect(try parse("resolutions") == .display(.resolutions))
        #expect(try parse("resolution 1728x1117 hidpi --keep") == .display(.resolution(width: 1728, height: 1117, hiDPI: true)))
        #expect(try parse("resolution 1920×1200 standard") == .display(.resolution(width: 1920, height: 1200, hiDPI: false)))
        #expect(try parse("rate 59.94Hz") == .display(.rate(milliHertz: 59940)))
        #expect(try parse("refresh-rate list") == .display(.rates))
        #expect(try parse("mirror toggle") == .display(.mirror(nil)))
        #expect(try parse("mirror off") == .display(.mirror(false)))
        #expect(try parse("login on") == .desktop(.login(true)))
        #expect(try parse("login") == .desktop(.login(nil)))
        #expect(try parse("shortcuts edit") == .desktop(.shortcutEditor))
        #expect(try parse("panel") == .desktop(.panel))
        #expect(try parse("quit") == .desktop(.quit))
        #expect(try parse("display-settings") == .desktop(.displaySettings))
        #expect(try parse("firmware-updates") == .desktop(.firmwareUpdates))
        #expect(try parse("toggle mirror") == .display(.mirror(nil)))
        #expect(try CLIArguments(["--json", "sbs", "toggle"]).json)
    }

    @Test func malformedInputsFailBeforeTouchingTheDevice() {
        let invalid = ["brightness -1", "brightness +1", "brightness 10", "brightness 0.5", "size 35.1", "distance nan", "distance 0.1",
                       "distance -inf", "distance 4.15", "distance 10.1", "real3d yes", "tint purple", "depth 0", "mode 3",
                       "rate 0", "rate 0.0001", "rate nan", "rate inf", "rate 9e99", "resolution x100", "resolution 4x4x4",
                       "toggle", "toggle brightness", "toggle side-view on", "firmware 2", "firmware-updates install",
                       "resolution -1x100", "resolution 1920x1080 bogus", "rate 60 extra", "buttons toggle", "sbs on --keep",
                       "panel extra", "recenter 1", "login toggle", "erase", "--unknown", "mirror true", "quit now"]
        for input in invalid {
            #expect(throws: CLIError.self, "\(input)") { try parse(input) }
        }
    }

    @Test func confirmationRequiresExplicitConsentAndHonorsCancellation() throws {
        func answer(_ input: String, cancel: Bool = false) throws -> Bool {
            let stdin = Pipe(), interrupt = Pipe()
            if !input.isEmpty { try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
            if cancel { try interrupt.fileHandleForWriting.write(contentsOf: Data([1])) }
            return TerminalConfirmation.readAnswer(input: stdin.fileHandleForReading.fileDescriptor,
                                                   cancel: interrupt.fileHandleForReading.fileDescriptor,
                                                   timeoutMS: 10)
        }
        #expect(try answer("y\n"))
        #expect(try answer("YES\n"))
        #expect(try !answer("\n"))
        #expect(try !answer("no\n"))
        #expect(try !answer(""))
        #expect(try !answer("yes\n", cancel: true))
    }

    @Test func allDefaultShortcutNamesRoundTrip() throws {
        let bindings = ShortcutPreferences().bindings
        #expect(Set(ShortcutAction.allCases.map(\.cliName)).count == ShortcutAction.allCases.count)
        for binding in bindings.values {
            #expect(KeyChord(combination: binding.chord.combination) == binding.chord)
        }
        #expect(KeyChord(combination: "control+option+command+3") == KeyChord(key: kVK_ANSI_3))
        #expect(KeyChord(combination: "F16") == KeyChord(key: kVK_F16, modifiers: 0))
        for invalid in ["", "a", "shift+a", "ctrl+esc", "cmd+cmd+w", "ctrl++d", "fn+tab", "ctrl+key999"] {
            #expect(KeyChord(combination: invalid) == nil)
        }
    }

    @Test func terminalAndMenuShareShortcutEditsAndRejectDuplicateBindings() throws {
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let gui = ShortcutManager(registry: nil, defaults: defaults)
        func run(_ args: String...) throws -> CLIOutput {
            try ShortcutCommands.run(args, defaults: defaults, checkAvailability: false)
        }
        _ = try run("real3d", "ctrl+opt+j")
        gui.reload()
        #expect(gui.preferences.bindings[.real3D]?.chord == KeyChord(combination: "ctrl+opt+j"))
        #expect(throws: CLIError.self) { try run("sbs", "ctrl+opt+j") }
        #expect(throws: CLIError.self) { try run("sbs", "q") }
        #expect(throws: CLIError.self) { try run("wear", "on") }
        _ = try run("real3d", "off")
        gui.reload()
        #expect(gui.preferences.bindings[.real3D]?.enabled == false)
        #expect(gui.preferences.bindings[.fullSBS]?.enabled == true)
        gui.setEnabled(false)
        #expect(try run().text.hasPrefix("Global shortcuts off"))
        _ = try run("real3d", "clear")
        gui.reload()
        #expect(gui.preferences.bindings[.real3D] == nil)
        _ = try run("on")
        _ = try run("reset")
        gui.reload()
        #expect(gui.preferences == ShortcutPreferences())
        let listing = try run().render(json: true)
        #expect(try JSONSerialization.jsonObject(with: Data(listing.utf8)) is [String: Any])
    }

    @Test func explicitOffCannotTurnOffTheOther3DMode() throws {
        for mode in [InputMode.fullSBS, .real3D] {
            let other: InputMode = mode == .fullSBS ? .real3D : .fullSBS
            let state = GlassesState(inputMode: mode)
            #expect(try DeviceCommand.disableInput(mode).resolve(in: state) == .inputMode(.normal))
            #expect(try DeviceCommand.disableInput(other).resolve(in: state) == nil)
        }
        #expect(throws: DeviceError.unknownState) {
            try DeviceCommand.disableInput(.real3D).resolve(in: GlassesState())
        }
    }

    @Test func commandMemoryExpiresOnReconnectAndKeepsTintPreference() {
        let suite = "Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = DeviceMemory(connection: "a", defaults: defaults)
        let last = GlassesState(firmware: "test", lastTint: .medium, mode: .anchor, features: [.frameButtons: true])
        memory.remember(DeviceUpdate(state: last, action: .mode(.anchor)))
        let recalled = DeviceMemory(connection: "a", defaults: defaults).recalling(GlassesState())
        #expect(recalled.mode == .anchor && recalled.features[.frameButtons] == true)
        #expect(recalled.lastTint == .medium && !recalled.modeIsLive)
        let reconnected = DeviceMemory(connection: "b", defaults: defaults).recalling(recalled)
        #expect(reconnected.mode == nil && reconnected.features[.frameButtons] == nil)
        #expect(reconnected.lastTint == .medium)
    }

    @Test func jsonOmitsGuessesAndPreservesTypes() throws {
        let state = GlassesState(name: "XREAL", firmware: "test", brightness: 4, mode: .anchor,
                                 inputMode: .real3D, distance: 17, features: [.wearDetection: false])
        let raw = try CLIOutput.device(state).render(json: true)
        let json = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        let values = try #require(json["device"] as? [String: Any])
        #expect(values["brightness"] as? Int == 4)
        #expect(values["distance"] as? Double == 1.7)
        #expect(values["modeSource"] as? String == "last-set")
        #expect(values["buttonsSource"] as? String == "unknown")
        #expect(values["depth"] is NSNull)
        #expect(values["depthSource"] as? String == "on-glasses")
        #expect(values["real3d"] as? Bool == true)
        #expect(values["sbs"] as? Bool == false)
        #expect(values["wear"] as? Bool == false)
        #expect(json["display"] is NSNull)
    }

    #if DEBUG
    @Test func terminalActionsRoundTripThroughSimulatedDevice() async throws {
        let client = PreviewGlasses()
        let display = PreviewDisplays()
        func run(_ args: String...) async throws -> CLIOutput {
            try await XrealCLI.execute(CLIArguments(args), client: client, displaySystem: display, notify: false)
        }
        #expect(try await run("brightness", "up").text == "7")
        #expect(try await run("tint", "cycle").text == "dark")
        #expect(try await run("real3d", "on").text == "on")
        #expect(try await run("sbs", "off").text == "off")
        #expect(try await run("input").text == "real3d")
        #expect(try await run("depth", "soft").text == "soft")
        #expect(try await run("depth").text == "soft")
        #expect(try await run("sbs", "toggle").text == "on")
        #expect(try await run("real3d").text == "off")
        #expect(try await run("sbs", "off").text == "off")
        #expect(try await run("input").text == "2d")
        #expect(try await run("distance", "3.4").text == "3.4 m")
        #expect(try await run("size", "100").text == "100%")
        #expect(try await run("wear", "off").text == "off")
        #expect(try await run("buttons", "on").text == "on (last set)")
        #expect(try await run("mode", "anchor").text == "anchor")
        #expect(try await run("toggle", "side-view").text == "side-view")
        #expect(try await run("toggle", "side-view").text == "follow")
        #expect(try await run("toggle", "ultrawide").text == "ultrawide")
        #expect(try await run("toggle", "ultrawide").text == "follow")
        #expect(try await run("firmware").text == "Preview")
        #expect(try await run("recenter").text == "Recentered")
        #expect(try await run("status").text.contains("Shared resolution"))
    }

    @Test func terminalDisplayChangesVerifyOrRevert() throws {
        let system = PreviewDisplays()
        let controller = DisplayController(system: system)
        let original = system.read()
        let smaller = DisplayRequest.resolution(width: 1440, height: 900, hiDPI: true)
        #expect(throws: CLIError.self) {
            try DisplayCommands.run(smaller, keep: false, controller: controller, interactive: false)
        }
        #expect(system.read() == original)
        #expect(throws: CLIError.reverted) {
            try DisplayCommands.run(smaller, keep: false, controller: controller, interactive: true) { _ in false }
        }
        #expect(system.read() == original)
        _ = try DisplayCommands.run(smaller, keep: true, controller: controller, interactive: false)
        #expect(system.read()?.desktop.current.resolution.width == 1440)
        _ = try DisplayCommands.run(.rate(milliHertz: 90_000), keep: true, controller: controller)
        #expect(system.read()?.glasses.current.milliHertz == 90_000)
        _ = try DisplayCommands.run(.mirror(false), keep: false, controller: controller)
        #expect(system.read()?.mirrored == false)
        #expect(throws: CLIError.self) {
            try DisplayCommands.run(.rate(milliHertz: 99_000), keep: true, controller: controller)
        }
    }
    #endif
}
