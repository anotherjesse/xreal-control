import Foundation

/// Share just the controls with no readback between the menu bar and CLI.
/// Firmware-reported values always win in GlassesSession.snapshot.
struct DeviceMemory {
    let connection: String?
    let defaults: UserDefaults

    init(connection: String?, defaults: UserDefaults = UserDefaults(suiteName: "local.xreal.control") ?? .standard) {
        self.connection = connection
        self.defaults = defaults
    }

    private struct Choices: Codable {
        var connection: String
        var firmware: String
        var mode: Int?
        var frameButtons: Bool?
    }

    private var saved: Choices? {
        guard let connection, let data = defaults.data(forKey: "usbChoices"),
              let choices = try? JSONDecoder().decode(Choices.self, from: data),
              choices.connection == connection else { return nil }
        return choices
    }

    func recalling(_ previous: GlassesState) -> GlassesState {
        var state = previous
        if let raw = defaults.object(forKey: "lastTint") as? Int,
           let tint = LensTint(rawValue: raw), tint != .clear { state.lastTint = tint }
        if let choices = saved {
            if state.firmware.isEmpty { state.firmware = choices.firmware }
            if !state.modeIsLive { state.mode = choices.mode.flatMap(SpatialMode.init(rawValue:)) }
            state.features[.frameButtons] = choices.frameButtons
        } else if connection != nil {
            if !state.modeIsLive { state.mode = nil }
            state.features[.frameButtons] = nil
        }
        return state
    }

    func remember(_ update: DeviceUpdate) {
        let state = update.state
        if update.action != nil && defaults.integer(forKey: "lastTint") != state.lastTint.rawValue {
            defaults.set(state.lastTint.rawValue, forKey: "lastTint")
        }
        guard let connection, let action = update.action else { return }
        switch action {
        case .mode, .feature(.frameButtons, _):
            let choices = Choices(connection: connection, firmware: state.firmware,
                                  mode: state.mode?.rawValue, frameButtons: state.features[.frameButtons])
            if let data = try? JSONEncoder().encode(choices) { defaults.set(data, forKey: "usbChoices") }
        default: break
        }
        defaults.synchronize()
    }
}
