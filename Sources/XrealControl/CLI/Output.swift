import Foundation

/// Text is for an interactive terminal. JSON uses stable names and numbers,
/// with null for fields the connected firmware cannot report.
struct CLIOutput {
    let text: String
    let fields: [String: Any]

    init(_ text: String, _ fields: [String: Any] = [:]) {
        self.text = text
        self.fields = fields
    }

    func render(json: Bool, success: Bool = true) throws -> String {
        guard json else { return text }
        var object = fields
        object["ok"] = success
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func nullable(_ value: Any?) -> Any { value ?? NSNull() }

    static func device(_ state: GlassesState, field: DeviceField? = nil, display: MacDisplay? = nil,
                       action: Control? = nil) -> CLIOutput {
        let modeSource = state.mode == nil ? "unknown" : state.modeIsLive ? "live" : "last-set"
        let depthSource = state.inputMode == nil ? "unknown" : state.inputMode != .real3D ? "inactive"
            : state.depthEffect == nil ? "on-glasses" : "live"
        let values: [String: Any] = [
            "model": state.name, "firmware": state.firmware,
            "brightness": nullable(state.brightness), "tint": nullable(state.tint?.title.lowercased()),
            "mode": nullable(state.mode?.cliName), "modeSource": modeSource,
            "stabilizer": nullable(state.features[.stabilizer]),
            "input": nullable(state.inputMode?.cliName), "sbs": nullable(state.inputMode.map { $0 == .fullSBS }),
            "real3d": nullable(state.inputMode.map { $0 == .real3D }),
            "depth": nullable(state.depthEffect?.title.lowercased()), "depthSource": depthSource,
            "size": nullable(state.screenSize), "distance": nullable(state.distance.map { Double($0) / 10 }),
            "wear": nullable(state.features[.wearDetection]), "buttons": nullable(state.features[.frameButtons]),
            "buttonsSource": state.features[.frameButtons] == nil ? "unknown" : "last-set",
        ]
        func describe(_ field: DeviceField) -> String {
            if field == .depth, state.depthEffect == nil {
                if state.inputMode == nil { return "Unknown" }
                return state.inputMode == .real3D ? "Set on glasses · Spatial Screen → 3D Effect" : "Inactive · enable REAL 3D"
            }
            guard let value = values[field.rawValue], !(value is NSNull) else { return "Unknown" }
            switch field {
            case .distance: return "\(value) m"
            case .size: return "\(value)%"
            case .mode: return "\(value)" + (modeSource == "last-set" ? " (last set)" : "")
            case .buttons: return (state.features[.frameButtons] == true ? "on" : "off") + " (last set)"
            default:
                if let flag = value as? Bool { return flag ? "on" : "off" }
                return String(describing: value)
            }
        }
        if let field {
            var result = [field.rawValue: values[field.rawValue] ?? NSNull()]
            if field == .mode { result["modeSource"] = modeSource }
            if field == .depth { result["depthSource"] = depthSource }
            if field == .buttons { result["buttonsSource"] = values["buttonsSource"] }
            return CLIOutput(describe(field), result)
        }
        if let action { return CLIOutput(action.description, ["action": action.description]) }
        var lines = ["\(state.name)  ·  \(state.firmware)"]
        let labels: [(DeviceField, String)] = [(.brightness, "Brightness"), (.tint, "Lens tint"),
            (.mode, "Spatial mode"), (.stabilizer, "Stabilizer"), (.input, "Input"),
            (.depth, "3D depth"), (.size, "Screen size"), (.distance, "Distance"),
            (.wear, "Wear detection"), (.buttons, "Frame buttons")]
        lines += labels.map { row($0.1, describe($0.0)) }
        if let display { lines += ["", mac(display).text] }
        return CLIOutput(lines.joined(separator: "\n"),
                         ["device": values, "display": nullable(display.flatMap { mac($0).fields["display"] })])
    }

    static func row(_ title: String, _ value: String) -> String {
        "  " + title.padding(toLength: max(20, title.count + 2), withPad: " ", startingAt: 0) + value
    }

    static func size(_ resolution: Resolution) -> [String: Any] {
        ["width": resolution.width, "height": resolution.height, "hiDPI": resolution.hiDPI]
    }

    static func mac(_ display: MacDisplay) -> CLIOutput {
        let resolution = display.desktop.current.resolution
        let mode = display.glasses.current
        let heading = display.mirrored ? "Shared resolution" : "Resolution"
        let values: [String: Any] = ["name": display.name, "mirrored": display.mirrored,
                                      "resolution": size(resolution), "refreshHz": Double(mode.milliHertz) / 1000]
        let text = ["Mac display  ·  " + display.name,
                    row("Mirroring", display.mirrored ? "on" : "off"),
                    row(heading, resolution.label), row("Refresh rate", mode.frequency)]
        return CLIOutput(text.joined(separator: "\n"), ["display": values])
    }
}
