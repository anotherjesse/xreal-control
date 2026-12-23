#if DEBUG
import Foundation

/// Interactive previews use isolated preferences, an in-memory device and
/// an in-memory display. They never open a TCP connection or change macOS.
actor PreviewGlasses: GlassesClient {
    private var strength = DepthEffect.natural
    private var state = GlassesState(name: "XREAL 1S", firmware: "Preview", brightness: 6, tint: .medium,
                                     lastTint: .medium, mode: .follow, modeIsLive: true, ultraWide: false,
                                     inputMode: .normal, screenSize: 95, distance: 40,
                                     features: [.stabilizer: true, .wearDetection: true])

    func perform(_ command: DeviceCommand, previous: GlassesState) async throws -> DeviceUpdate {
        let action = try command.resolve(in: state)
        if let action {
            if case let .depthEffect(effect) = action {
                guard state.inputMode == .real3D else { throw DeviceError.unsupported }
                strength = effect
            }
            state.record(action)
            if state.inputMode == .real3D { state.depthEffect = strength }
        }
        return DeviceUpdate(state: state, action: action)
    }
}

@MainActor
final class PreviewDisplays: DisplaySystem {
    private var mode = VideoMode(resolution: Resolution(width: 1920, height: 1200, hiDPI: false), milliHertz: 120_000)
    private var mirrored = true
    func read() -> MacDisplay? {
        let modes = [Resolution(width: 1920, height: 1200, hiDPI: false),
                     Resolution(width: 1440, height: 900, hiDPI: true)].flatMap { resolution in
            [60_000, 90_000, 120_000].map { VideoMode(resolution: resolution, milliHertz: $0) }
        }
        let screen = ScreenModes(id: 3, current: mode, modes: modes)
        return MacDisplay(name: "XREAL 1S", glasses: screen, desktop: screen,
                          desktopBounds: CGSize(width: mode.resolution.width, height: mode.resolution.height),
                          mirrored: mirrored, mirrorChange: MirrorChange(follower: 1, source: mirrored ? 0 : 3))
    }
    func setMode(_ mode: VideoMode, for target: DisplayTarget, on display: MacDisplay) throws { self.mode = mode }
    func setMirroring(_ change: MirrorChange, on display: MacDisplay) throws { mirrored = change.enabling }
}
#endif
