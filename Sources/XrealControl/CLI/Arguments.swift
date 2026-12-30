import Foundation

enum CLIError: LocalizedError, Equatable {
    case usage(String)
    case operation(String)
    case reverted

    var errorDescription: String? {
        switch self {
        case let .usage(text), let .operation(text): text
        case .reverted: "Display change was not kept."
        }
    }

    var exitCode: Int32 {
        switch self {
        case .usage: 2
        case .operation: 1
        case .reverted: 3
        }
    }
}

enum DeviceField: String, CaseIterable {
    case firmware, brightness, tint, mode, stabilizer, input, sbs, real3d, depth, size, distance, wear, buttons
}

enum DisplayRequest: Equatable {
    case status, mirror(Bool?), resolutions, rates
    case resolution(width: Int, height: Int, hiDPI: Bool?)
    case rate(milliHertz: Int)
}

enum DesktopRequest: Equatable {
    case panel, shortcutEditor, quit, displaySettings, firmwareUpdates, login(Bool?)
}

enum CLICommand: Equatable {
    case help, version, status
    case device(DeviceField?, DeviceCommand)
    case display(DisplayRequest)
    case shortcuts([String])
    case desktop(DesktopRequest)
    case eye(EyeRequest)
}

struct CLIArguments: Equatable {
    let command: CLICommand
    let json: Bool
    let keep: Bool

    init(_ arguments: [String]) throws {
        json = arguments.contains("--json")
        keep = arguments.contains("--keep")
        let words = arguments.filter { $0 != "--json" && $0 != "--keep" }.map { $0.lowercased() }
        if words.contains("--help") || words.contains("-h") {
            command = .help
            return
        }
        if words.first == "eye" {
            // File names keep their case.
            let original = arguments.filter { $0 != "--json" }
            command = .eye(try EyeRequest(Array(original.dropFirst())))
            if json, command == .eye(.stream) { throw CLIError.usage("--json can’t be combined with a video stream.") }
            return
        }
        command = try Self.parse(words)
        if keep {
            switch command {
            case .display(.resolution), .display(.rate): break
            default: throw CLIError.usage("--keep is only for a resolution or refresh rate change.")
            }
        }
    }

    private static func parse(_ args: [String]) throws -> CLICommand {
        guard let name = args.first else { return .status }
        let rest = Array(args.dropFirst())
        let value = rest.first
        func single(_ result: CLICommand) throws -> CLICommand {
            guard rest.isEmpty else { throw CLIError.usage("Usage: xreal \(name)") }
            return result
        }
        func onOff(_ value: String, allowToggle: Bool = false) throws -> Bool? {
            switch value {
            case "on": return true
            case "off": return false
            case "toggle" where allowToggle: return nil
            default: throw CLIError.usage("Use on or off" + (allowToggle ? ", or toggle." : "."))
            }
        }

        switch name {
        case "help": return .help
        case "--version", "version", "-v": return try single(.version)
        case "status": return try single(.status)
        case "recenter": return try single(.device(nil, .set(.recenter)))
        case "display": return try single(.display(.status))
        case "resolutions": return try single(.display(.resolutions))
        case "rates": return try single(.display(.rates))
        case "panel", "open": return try single(.desktop(.panel))
        case "quit": return try single(.desktop(.quit))
        case "display-settings": return try single(.desktop(.displaySettings))
        case "firmware-updates": return try single(.desktop(.firmwareUpdates))
        case "shortcuts", "shortcut":
            return rest == ["edit"] ? .desktop(.shortcutEditor) : .shortcuts(rest)
        case "resolution":
            if rest == ["list"] { return .display(.resolutions) }
            guard let value else { return .display(.status) }
            let dimensions = value.replacingOccurrences(of: "×", with: "x")
                .split(separator: "x", omittingEmptySubsequences: false)
            guard rest.count <= 2, dimensions.count == 2,
                  let width = Int(dimensions[0]), let height = Int(dimensions[1]), width > 0, height > 0,
                  rest.count == 1 || ["hidpi", "standard"].contains(rest[1]) else {
                throw CLIError.usage("Use xreal resolution WIDTHxHEIGHT [hidpi|standard] or xreal resolutions.")
            }
            return .display(.resolution(width: width, height: height, hiDPI: rest.count == 2 ? rest[1] == "hidpi" : nil))
        default: break
        }

        guard rest.count <= 1 else { throw CLIError.usage("Too many arguments for \(name).") }
        switch name {
        case "toggle":
            guard let value else { throw CLIError.usage("Use xreal toggle ACTION, for example xreal toggle sbs.") }
            switch value {
            case "follow": return .device(.mode, .shortcut(.follow))
            case "side-view": return .device(.mode, .shortcut(.sideView))
            case "ultrawide": return .device(.mode, .shortcut(.ultraWide))
            case "tint", "sbs", "real3d", "stabilizer", "wear", "mirror":
                return try parse([value, "toggle"])
            default: throw CLIError.usage("Choose tint, follow, side-view, ultrawide, sbs, real3d, stabilizer, wear, or mirror.")
            }
        case "login": return .desktop(.login(try value.flatMap { try onOff($0) }))
        case "mirror", "mirroring":
            guard let value else { return .display(.status) }
            return .display(.mirror(try onOff(value, allowToggle: true)))
        case "rate", "refresh-rate":
            guard let value else { return .display(.status) }
            if value == "list" { return .display(.rates) }
            if value == "auto" { return .display(.rate(milliHertz: 0)) }
            let number = value.hasSuffix("hz") ? String(value.dropLast(2)) : value
            guard let rate = Double(number), rate >= 0.001, rate < 10_000 else {
                throw CLIError.usage("Use a refresh rate in Hz or xreal rates.")
            }
            return .display(.rate(milliHertz: Int((rate * 1000).rounded())))
        default: break
        }

        let aliases: [String: DeviceField] = ["full-sbs": .sbs, "real-3d": .real3d, "wear-detection": .wear,
                                               "frame-buttons": .buttons, "screen-size": .size, "screen-distance": .distance]
        guard let field = aliases[name] ?? DeviceField(rawValue: name) else {
            throw CLIError.usage("Unknown command “\(name)”. Run xreal --help.")
        }
        guard let value else { return .device(field, .refresh) }
        func set(_ control: Control) -> CLICommand { .device(field, .set(control)) }
        func use(_ shortcut: ShortcutAction) -> CLICommand { .device(field, .shortcut(shortcut)) }
        switch field {
        case .firmware: throw CLIError.usage("Use xreal firmware to read the version or xreal firmware-updates to open XREAL’s update page.")
        case .brightness:
            if value == "up" { return use(.brighter) }
            if value == "down" { return use(.dimmer) }
            guard value.allSatisfy(\.isNumber), let level = Int(value), Control.brightnessRange.contains(level) else {
                throw CLIError.usage("Brightness must be 0–9, up, or down.")
            }
            return set(.brightness(level))
        case .tint:
            if value == "toggle" { return use(.toggleTint) }
            if value == "cycle" { return use(.cycleTint) }
            guard let tint = LensTint.allCases.first(where: { $0.title.lowercased() == value }) else {
                throw CLIError.usage("Choose clear, medium, dark, toggle, or cycle.")
            }
            return set(.tint(tint))
        case .mode:
            if value == "toggle" { return use(.follow) }
            let key = value == "sideview" ? "side-view" : value
            guard let mode = SpatialMode.allCases.first(where: { $0.cliName == key }) else {
                throw CLIError.usage("Choose follow, anchor, side-view, ultrawide, or toggle.")
            }
            return set(.mode(mode))
        case .input:
            guard let mode = InputMode.allCases.first(where: { $0.cliName == value }) else {
                throw CLIError.usage("Choose 2d, sbs, or real3d.")
            }
            return set(.inputMode(mode))
        case .sbs, .real3d:
            let mode: InputMode = field == .sbs ? .fullSBS : .real3D
            guard let enabled = try onOff(value, allowToggle: true) else {
                return use(field == .sbs ? .fullSBS : .real3D)
            }
            return enabled ? set(.inputMode(mode)) : .device(field, .disableInput(mode))
        case .depth:
            guard let effect = DepthEffect.allCases.first(where: { $0.title.lowercased() == value }) else {
                throw CLIError.usage("Choose soft, natural, enhanced, or furious.")
            }
            return set(.depthEffect(effect))
        case .size:
            let number = value.hasSuffix("%") ? String(value.dropLast()) : value
            guard let size = Int(number), Control.sizeRange.contains(size) else {
                throw CLIError.usage("Screen size must be 35–130 percent.")
            }
            return set(.size(size))
        case .distance:
            let number = value.hasSuffix("m") ? String(value.dropLast()) : value
            guard let meters = Double(number), let tenths = Int(exactly: meters * 10),
                  Control.distanceRange.contains(tenths) else {
                throw CLIError.usage("Screen distance must be 1–10 metres, in tenths of a metre.")
            }
            return set(.distance(tenths))
        case .stabilizer, .wear, .buttons:
            guard let enabled = try onOff(value, allowToggle: field != .buttons) else {
                return use(field == .wear ? .wearDetection : .stabilizer)
            }
            return set(.feature(field == .buttons ? .frameButtons : field == .wear ? .wearDetection : .stabilizer, enabled))
        }
    }
}

extension SpatialMode {
    var cliName: String { title.lowercased().replacingOccurrences(of: " ", with: "-") }
}

extension InputMode {
    var cliName: String {
        switch self {
        case .normal: "2d"
        case .fullSBS: "sbs"
        case .real3D: "real3d"
        }
    }
}
