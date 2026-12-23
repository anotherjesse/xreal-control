import AppKit
import Testing
@testable import XrealControl

@MainActor
private final class FakeDisplaySystem: DisplaySystem {
    let original = VideoMode(resolution: Resolution(width: 1920, height: 1200, hiDPI: false), milliHertz: 120_000)
    let alternate = VideoMode(resolution: Resolution(width: 1280, height: 800, hiDPI: true), milliHertz: 90_000)
    var log: [VideoMode] = []
    var attached = true
    var mirrored = true
    var fail = false
    var externalChange: VideoMode?
    func read() -> MacDisplay? {
        guard attached else { return nil }
        let current = externalChange ?? log.last ?? original
        let screen = ScreenModes(id: 3, current: current, modes: [original, alternate])
        return MacDisplay(name: "XREAL 1S", glasses: screen, desktop: screen,
                          desktopBounds: CGSize(width: current.resolution.width, height: current.resolution.height),
                          mirrored: mirrored,
                          mirrorChange: MirrorChange(follower: 1, source: mirrored ? 0 : 3))
    }
    func setMode(_ mode: VideoMode, for target: DisplayTarget, on display: MacDisplay) throws {
        if fail { throw DisplayFailure.configuration }
        log.append(mode)
    }
    func setMirroring(_ change: MirrorChange, on display: MacDisplay) {
        mirrored = change.enabling
    }
}

/// macOS draws the shared desktop on the built-in panel and independently
/// scales it to the XREAL. These two screens have no modes in common.
@MainActor
private final class MirroredDisplaySystem: DisplaySystem {
    let original = VideoMode(resolution: Resolution(width: 1728, height: 1117, hiDPI: true), milliHertz: 120_000)
    let alternate = VideoMode(resolution: Resolution(width: 1496, height: 967, hiDPI: true), milliHertz: 120_000)
    let output = VideoMode(resolution: Resolution(width: 1024, height: 640, hiDPI: true), milliHertz: 120_000)
    var slower: VideoMode { VideoMode(resolution: output.resolution, milliHertz: 90_000) }
    var updatedDesktop: VideoMode?
    var updatedOutput: VideoMode?
    var unchangedBounds = false
    var adjustBoth = false
    var writes: [CGDirectDisplayID] = []

    func read() -> MacDisplay? {
        let desktop = ScreenModes(id: 1, current: updatedDesktop ?? original, modes: [original, alternate])
        let glasses = ScreenModes(id: 3, current: updatedOutput ?? output, modes: [output, slower])
        let size = (unchangedBounds ? original : desktop.current).resolution
        return MacDisplay(name: "XREAL 1S", glasses: glasses, desktop: desktop,
                          desktopBounds: CGSize(width: size.width, height: size.height),
                          mirrored: true, mirrorChange: MirrorChange(follower: 3, source: 0))
    }

    func setMode(_ mode: VideoMode, for target: DisplayTarget, on display: MacDisplay) throws {
        writes.append(display[target].id)
        switch target {
        case .desktop:
            updatedDesktop = mode
            if adjustBoth { updatedOutput = slower }
        case .glasses:
            updatedOutput = mode
        }
    }

    func setMirroring(_ change: MirrorChange, on display: MacDisplay) throws {
        Issue.record("Setting a resolution should never change the mirror arrangement")
    }
}

struct DisplayTests {
    // Exercise the production Quartz call path on the attached display.
    // Always cancel each transaction before any change can take effect.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XREAL_LIVE"] == "1"))
    @MainActor func stageAndCancelDisplayChanges() throws {
        _ = NSApplication.shared
        var cancelled = 0
        let system = QuartzDisplays { config in
            cancelled += 1
            return CGCancelDisplayConfiguration(config)
        }
        let screen = try #require(system.read())
        if let mirror = screen.mirrorChange {
            try system.setMirroring(mirror, on: screen)
            #expect(cancelled == 1)
        }
        let source = CGDisplayMirrorsDisplay(screen.glasses.id)
        #expect(screen.desktop.id == (source == kCGNullDirectDisplay ? screen.glasses.id : source))
        #expect(CGDisplayIsActive(screen.desktop.id) != 0)
        #expect(screen.desktopBounds == CGDisplayBounds(screen.desktop.id).size)
        let active = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen.desktop.id
        }
        #expect(active?.frame.size == screen.desktopBounds)
        let alternate = try #require(screen.desktop.modes.first { $0.resolution != screen.desktop.current.resolution })
        try system.setMode(alternate, for: .desktop, on: screen)
        #expect(cancelled == (screen.mirrorChange == nil ? 1 : 2))
        if let rate = screen.glasses.rates.first(where: { $0 != screen.glasses.current }) {
            try system.setMode(rate, for: .glasses, on: screen)
            #expect(cancelled == (screen.mirrorChange == nil ? 2 : 3))
        }
        #expect(system.read()?.sameConfiguration(as: screen) == true)
    }

    @Test func bothMirroringDirections() {
        let mac = DisplayNode(id: 1, isMain: true, isBuiltIn: true)
        let target = DisplayNode(id: 3)
        #expect(MirrorChange.plan(for: target, among: [mac, target]) == MirrorChange(follower: 3, source: 1))
        let secondary = DisplayNode(id: 3, mirrors: 1)
        #expect(MirrorChange.plan(for: secondary, among: [mac, secondary]) == MirrorChange(follower: 3, source: 0))
        let primary = DisplayNode(id: 3, isMain: true)
        let builtIn = DisplayNode(id: 1, mirrors: 3, isBuiltIn: true)
        #expect(MirrorChange.plan(for: primary, among: [builtIn, primary]) == MirrorChange(follower: 1, source: 0))
        let extended = DisplayNode(id: 1, isBuiltIn: true)
        #expect(MirrorChange.plan(for: primary, among: [extended, primary]) == MirrorChange(follower: 1, source: 3))
    }

    @Test func noUnexpectedMirrorChanges() {
        let target = DisplayNode(id: 3, isMain: true)
        let follower = DisplayNode(id: 4, mirrors: 3)
        #expect(MirrorChange.plan(for: target, among: [target]) == nil)
        #expect(MirrorChange.plan(for: target, among: [target, follower, DisplayNode(id: 5, mirrors: 3)]) == nil)
        #expect(MirrorChange.plan(for: target, among: [target, DisplayNode(id: 1), DisplayNode(id: 2)]) == nil)
        #expect(MirrorChange.plan(for: target, among: [target, DisplayNode(id: 1, locked: true)]) == nil)
    }

    @Test func resolutionChoicesPreserveRateAndDPI() {
        let native = Resolution(width: 1920, height: 1200, hiDPI: false)
        let scaled = Resolution(width: 1440, height: 900, hiDPI: true)
        let lo = Resolution(width: 1440, height: 900, hiDPI: false)
        let current = VideoMode(resolution: native, milliHertz: 90_000)
        let list = [native, scaled].flatMap { size in
            [120_000, 90_000, 60_000].map { VideoMode(resolution: size, milliHertz: $0) }
        } + [VideoMode(resolution: lo, milliHertz: 60_000)]
        let display = ScreenModes(id: 3, current: current, modes: list)
        #expect(display.resolutions == [native, scaled, lo])
        #expect(display.rates.map(\.milliHertz) == [120_000, 90_000, 60_000])
        #expect(display.mode(at: scaled)?.milliHertz == 90_000)
        #expect(display.mode(at: lo)?.milliHertz == 60_000)
        #expect(display.mode(at: Resolution(width: 1, height: 1, hiDPI: false)) == nil)
        #expect(scaled.label == "1440 × 900 HiDPI")
        #expect(native.label == "1920 × 1200")
    }

    @MainActor @Test func confirmationKeepsOrRestoresExactPreviousMode() {
        for keep in [true, false] {
            let fake = FakeDisplaySystem()
            let controller = DisplayController(system: fake)
            controller.refresh()
            controller.confirm = { summary in
                #expect(summary.contains(fake.alternate.resolution.label))
                return keep
            }
            controller.choose(fake.alternate, for: .desktop)
            #expect(fake.log == (keep ? [fake.alternate] : [fake.alternate, fake.original]))
            #expect(controller.display?.desktop.current == (keep ? fake.alternate : fake.original))
            #expect(!controller.isConfirming)
        }
    }

    @MainActor @Test func resolutionsResizeTheSharedDesktopAndRatesTargetTheGlasses() {
        let system = MirroredDisplaySystem()
        let controller = DisplayController(system: system)
        controller.refresh()
        #expect(controller.display?.desktop.resolutions == [system.original.resolution, system.alternate.resolution])
        #expect(controller.display?.glasses.rates == [system.output, system.slower])
        var summaries: [String] = []
        controller.confirm = { summaries.append($0); return true }
        controller.choose(system.alternate, for: .desktop)
        #expect(system.writes == [1])
        #expect(controller.display?.desktopBounds == CGSize(width: 1496, height: 967))
        #expect(controller.display?.glasses.current == system.output)
        controller.choose(system.slower, for: .glasses)
        #expect(system.writes == [1, 3])
        #expect(controller.display?.desktop.current == system.alternate)
        #expect(controller.display?.glasses.current == system.slower)
        #expect(summaries == ["Shared desktop at 1496 × 967 HiDPI", "Glasses at 90 Hz"])
    }

    @MainActor @Test func revertsBothModesIfMacOSAlsoAdjustedTheFollower() {
        let system = MirroredDisplaySystem()
        system.adjustBoth = true
        let controller = DisplayController(system: system)
        controller.refresh()
        let previous = controller.display
        controller.confirm = { _ in false }
        controller.choose(system.alternate, for: .desktop)
        #expect(system.writes == [1, 1, 3])
        #expect(controller.display == previous)
    }

    @MainActor @Test func aReportedModeChangeWithoutAVisibleResizeIsRejected() {
        let system = MirroredDisplaySystem()
        system.unchangedBounds = true
        let controller = DisplayController(system: system)
        controller.refresh()
        var error = ""
        controller.feedback = { _, text in error = text }
        controller.confirm = { _ in Issue.record("Desktop size did not change"); return true }
        controller.choose(system.alternate, for: .desktop)
        #expect(system.writes == [1, 1])
        #expect(error == DisplayFailure.configuration.localizedDescription)
        #expect(controller.display?.desktop.current == system.original)
    }

    @MainActor @Test func externalChangeDuringCountdownIsPreserved() {
        let system = MirroredDisplaySystem()
        let controller = DisplayController(system: system)
        controller.refresh()
        controller.confirm = { _ in system.updatedOutput = system.slower; return false }
        controller.choose(system.alternate, for: .desktop)
        #expect(system.writes == [1])
        #expect(controller.display?.glasses.current == system.slower)
    }

    @MainActor @Test func disconnectDuringConfirmationDoesNotChangeAnotherScreen() {
        let fake = FakeDisplaySystem()
        let controller = DisplayController(system: fake)
        controller.refresh()
        controller.confirm = { _ in fake.attached = false; return false }
        controller.choose(fake.alternate, for: .desktop)
        #expect(fake.log == [fake.alternate])
        #expect(controller.display == nil)
    }

    @MainActor @Test func rejectsStaleAndUnavailableSettings() {
        let fake = FakeDisplaySystem()
        let controller = DisplayController(system: fake)
        controller.refresh()
        var error = ""
        controller.feedback = { _, text in error = text }
        controller.confirm = { _ in Issue.record("Unexpected confirmation"); return true }
        controller.choose(VideoMode(resolution: fake.alternate.resolution, milliHertz: 9999), for: .desktop)
        controller.choose(fake.original, for: .desktop)
        #expect(fake.log.isEmpty)
        fake.fail = true
        controller.choose(fake.alternate, for: .desktop)
        #expect(!error.isEmpty)
        #expect(controller.display?.desktop.current == fake.original)
        controller.toggleMirroring()
        #expect(controller.display?.mirrored == false)
        controller.toggleMirroring()
        #expect(controller.display?.mirrored == true)
    }
}
