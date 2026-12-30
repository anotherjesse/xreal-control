import Foundation

enum DeviceCommand: Equatable, Sendable {
    case refresh, set(Control), shortcut(ShortcutAction), disableInput(InputMode)

    func resolve(in state: GlassesState) throws -> Control? {
        switch self {
        case .refresh: return nil
        case let .set(value): return value
        case let .shortcut(key): return try key.control(in: state)
        case let .disableInput(mode):
            // "sbs off" must leave active REAL 3D alone, and vice versa.
            guard let current = state.inputMode else { throw DeviceError.unknownState }
            return current == mode ? .inputMode(.normal) : nil
        }
    }
}

struct DeviceUpdate: Sendable {
    var state: GlassesState
    var action: Control?
}

struct GlassesSession {
    let channel: any ControlChannel
    var pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)

    private func read(_ key: ReadCommand) throws -> Property? {
        do { return try channel.exchange(.read(key)) }
        catch DeviceError.unsupported, DeviceError.rejected { return nil }
    }

    private func readInt(_ key: ReadCommand, range: ClosedRange<Int>) throws -> Int? {
        guard let property = try read(key) else { return nil }
        // A newer firmware may add values to an enum. An unfamiliar mode
        // shouldn't prevent use of brightness, tint or other controls.
        guard let value = property.integer, range.contains(value) else { return nil }
        return value
    }

    private func readBool(_ key: ReadCommand) throws -> Bool? {
        try readInt(key, range: 0...1).map { $0 == 1 }
    }

    private func readDepthEffect() throws -> DepthEffect? {
        try read(.depthEffect)?.integer.flatMap(DepthEffect.init(rawValue:))
    }

    private func readScale(_ key: ReadCommand, scale: Float, range: ClosedRange<Int>) throws -> Int? {
        guard case let .float(value) = try read(key),
              let scaled = Int(exactly: (value * scale).rounded()), range.contains(scaled) else { return nil }
        return scaled
    }

    func snapshot(previous: GlassesState) throws -> GlassesState {
        guard case let .text(version) = try read(.firmware), !version.isEmpty else {
            throw DeviceError.invalidReply
        }
        var state = previous.firmware == version ? previous : GlassesState(lastTint: previous.lastTint)
        state.firmware = version
        if let level = try readInt(.brightness, range: Control.brightnessRange) {
            state.brightness = level
        }
        if let raw = try readInt(.tint, range: 0...2), let tint = LensTint(rawValue: raw) {
            state.record(.tint(tint))
        }
        state.inputMode = try read(.inputMode)?.integer.flatMap(InputMode.init(rawValue:))
        // Only a fresh REAL 3D reading can authorize a strength write.
        // Older 1S models support conversion without exposing its strength.
        state.depthEffect = state.inputMode == .real3D ? try readDepthEffect() : nil
        state.ultraWide = try readBool(.ultraWide) ?? state.ultraWide
        let mode = try readInt(.spatialMode, range: 0...3).flatMap(SpatialMode.init)
        state.modeIsLive = mode != nil || state.ultraWide == true
        if state.ultraWide == true {
            state.mode = .ultraWide
        } else if let mode {
            state.mode = mode
        } else if state.mode == .ultraWide {
            state.mode = nil
        }
        state.features[.stabilizer] = try readBool(.stabilizer) ?? state.features[.stabilizer]
        state.features[.wearDetection] = try readBool(.wearDetection) ?? state.features[.wearDetection]
        state.screenSize = try readScale(.size, scale: 100, range: Control.sizeRange) ?? state.screenSize
        state.distance = try readScale(.distance, scale: 10, range: Control.distanceRange) ?? state.distance
        return state
    }

    func perform(_ command: DeviceCommand, previous: GlassesState) throws -> DeviceUpdate {
        // Read before relative actions so frame-button changes are respected,
        // even when the panel has been closed for a long time.
        var state = try snapshot(previous: previous)
        guard let action = try command.resolve(in: state) else { return DeviceUpdate(state: state) }
        if case let .inputMode(mode) = action, mode == state.inputMode {
            return DeviceUpdate(state: state, action: action)
        }
        if case let .brightness(level) = action, level == state.brightness {
            return DeviceUpdate(state: state, action: action)
        }
        if case let .depthEffect(requested) = action {
            guard state.inputMode == .real3D, let current = state.depthEffect else { throw DeviceError.unsupported }
            if current == requested { return DeviceUpdate(state: state, action: action) }
        }

        for request in try Request.writes(for: action, ultraWide: state.ultraWide) {
            var retries = 0
            while true {
                do {
                    guard try channel.exchange(request) == .empty else { throw DeviceError.invalidReply }
                    break
                } catch DeviceError.rejected(5001) {
                    // The display can report "busy" while leaving UltraWide.
                    // Retry only an explicitly rejected mode change, never a timeout.
                    switch action {
                    case .mode, .inputMode: break
                    default: throw DeviceError.rejected(5001)
                    }
                    guard retries < 12 else { throw DeviceError.rejected(5001) }
                    retries += 1
                    pause(0.4)
                }
            }
        }
        state.record(action)
        // Changing mode or stabilization can affect other display settings.
        switch action {
        case .mode, .feature(.stabilizer, _):
            state = try snapshot(previous: state)
        case .inputMode(.real3D):
            state.depthEffect = try readDepthEffect()
        case let .depthEffect(requested):
            // An acknowledgement alone doesn't prove the setting changed.
            // Give the glasses time to settle, retrying only the read.
            if try readDepthEffect() != requested {
                pause(0.2)
                guard try readDepthEffect() == requested else { throw DeviceError.depthNotConfirmed }
            }
        default: break
        }
        return DeviceUpdate(state: state, action: action)
    }
}

protocol GlassesClient: Sendable {
    func perform(_ command: DeviceCommand, previous: GlassesState) async throws -> DeviceUpdate
}

struct USBClient: GlassesClient {
    private let queue = DispatchQueue(label: "XREAL.glasses", qos: .userInitiated)

    func perform(_ command: DeviceCommand, previous: GlassesState) async throws -> DeviceUpdate {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let session = GlassesSession(channel: try TCPChannel.glasses())
                    let product = TCPChannel.product()
                    let memory = DeviceMemory(connection: product.connection)
                    let perform = { try session.perform(command, previous: memory.recalling(previous)) }
                    // Reading is fine during a capture.
                    var update = try command == .refresh ? perform() : EyeLock().hold(capture: false, perform)
                    update.state.name = product.name
                    memory.remember(update)
                    return update
                })
            }
        }
    }
}
