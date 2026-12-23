import Foundation
import Testing
@testable import XrealControl

private final class StubChannel: ControlChannel {
    var values: [ReadCommand: Property] = [
        .firmware: .text("1.8.0"), .brightness: .number(6), .tint: .number(1),
        .inputMode: .empty, .ultraWide: .empty, .stabilizer: .number(1), .wearDetection: .empty,
        .size: .float(1.3), .distance: .float(4),
    ]
    var rejected: [UInt16: [DeviceError]] = [:]
    var replies: [UInt16: Property] = [:]
    var writes: [Request] = []
    var reads: [ReadCommand] = []
    var acceptDepthChanges = true

    func exchange(_ request: Request) throws -> Property {
        if let read = ReadCommand(rawValue: request.command) {
            reads.append(read)
            guard let value = values[read] else { throw DeviceError.unsupported }
            return value
        }
        writes.append(request)
        if rejected[request.command]?.isEmpty == false { throw rejected[request.command]!.removeFirst() }
        let value = Property.number(Int(request.body.last!))
        switch request.command {
        case 0x2822: values[.inputMode] = value
        case 0x28b1: if acceptDepthChanges { values[.depthEffect] = value }
        case 0x2826: values[.ultraWide] = value
        case 0x282c: if values[.spatialMode] != nil { values[.spatialMode] = value }
        case 0x2727: values[.tint] = value
        case 0x271c: values[.brightness] = value
        case 0x28a7: values[.stabilizer] = value
        case 0x2719: values[.wearDetection] = value
        default: break
        }
        return replies[request.command] ?? .empty
    }
}

struct SessionTests {
    @Test func depthIsReadFromTheGlassesAndVerifiedAfterEveryChange() throws {
        let device = StubChannel()
        device.values[.depthEffect] = .number(1)
        let session = GlassesSession(channel: device)
        var state = try session.perform(.set(.inputMode(.real3D)), previous: GlassesState()).state
        #expect(state.depthEffect == .soft)
        for level in [DepthEffect.natural, .enhanced, .furious, .soft] {
            state = try session.perform(.set(.depthEffect(level)), previous: state).state
            #expect(state.depthEffect == level && state.inputMode == .real3D)
            #expect(state.distance == 40 && state.screenSize == 130)
            #expect(device.reads.last == .depthEffect)
        }
        #expect(device.writes.map(\.command) == [0x2822, 0x28b1, 0x28b1, 0x28b1, 0x28b1])
        device.values[.depthEffect] = .number(3)
        #expect(try session.snapshot(previous: state).depthEffect == .enhanced)
        #expect(try session.perform(.shortcut(.fullSBS), previous: state).state.depthEffect == nil)
    }

    @Test func unsupportedOrStaleDepthNeverSendsAWrite() throws {
        for (input, depth) in [(0, 2), (1, 2), (2, -1), (2, 0), (2, 5)] {
            let device = StubChannel()
            device.values[.inputMode] = .number(input)
            device.values[.depthEffect] = depth < 0 ? nil : .number(depth)
            let session = GlassesSession(channel: device)
            let stale = GlassesState(firmware: "1.8.0", inputMode: .real3D, depthEffect: .soft)
            let state = try session.snapshot(previous: stale)
            #expect(state.depthEffect == nil)
            #expect(state.brightness == 6 && state.inputMode?.rawValue == input)
            #expect(throws: DeviceError.unsupported) {
                try session.perform(.set(.depthEffect(.natural)), previous: stale)
            }
            #expect(device.writes.isEmpty)
            #expect(device.reads.contains(.depthEffect) == (input == 2))
        }
    }

    @Test func depthRequiresAReadbackAndNeverRepeatsAnUnconfirmedWrite() throws {
        let device = StubChannel()
        device.values[.inputMode] = .number(2)
        device.values[.depthEffect] = .number(1)
        device.acceptDepthChanges = false
        let session = GlassesSession(channel: device, pause: { _ in })
        #expect(throws: DeviceError.depthNotConfirmed) {
            try session.perform(.set(.depthEffect(.natural)), previous: GlassesState())
        }
        #expect(device.writes.map(\.command) == [0x28b1])
        #expect(device.reads.filter { $0 == .depthEffect }.count == 3)
    }

    @Test func partialSupportAndFallbackMode() throws {
        let device = StubChannel()
        let session = GlassesSession(channel: device)
        let initial = try session.perform(.refresh, previous: GlassesState()).state
        #expect(device.writes.isEmpty)
        #expect(initial.mode == nil && !initial.modeIsLive)
        #expect(initial.brightness == 6 && initial.tint == .medium)
        #expect(initial.screenSize == 130 && initial.distance == 40)
        #expect(initial.features[.stabilizer] == true)
        #expect(initial.features[.wearDetection] == false)
        #expect(initial.features[.frameButtons] == nil)

        let follow = try session.perform(.shortcut(.follow), previous: initial).state
        #expect(follow.mode == .follow && !follow.modeIsLive)
        let refreshed = try session.perform(.refresh, previous: follow).state
        #expect(refreshed.mode == .follow)
        let anchor = try session.perform(.shortcut(.follow), previous: refreshed).state
        #expect(anchor.mode == .anchor)
        #expect(device.writes.map(\.command) == [0x282c, 0x282c])
        #expect(device.writes.map { $0.body.last } == [1, 0])
        device.values[.spatialMode] = .number(2)
        let live = try session.perform(.refresh, previous: anchor).state
        #expect(live.mode == .sideView && live.modeIsLive)
    }

    @Test func fullSBSIsIndependentFromUltraWideAndMirroring() throws {
        let device = StubChannel()
        let session = GlassesSession(channel: device)
        let on = try session.perform(.shortcut(.fullSBS), previous: GlassesState()).state
        #expect(on.inputMode == .fullSBS)
        let off = try session.perform(.shortcut(.fullSBS), previous: on).state
        #expect(off.inputMode == .normal)
        device.values[.inputMode] = .number(1)
        let afterPhysicalSwitch = try session.perform(.shortcut(.fullSBS), previous: off).state
        #expect(afterPhysicalSwitch.inputMode == .normal)
        #expect(device.writes.map(\.command) == [0x2822, 0x2822, 0x2822])
        #expect(device.writes.map { $0.body.last } == [1, 0, 0])
    }

    @Test func real3DAndFullSBSShareOneInputSelector() throws {
        let device = StubChannel()
        let session = GlassesSession(channel: device)
        var state = GlassesState()
        for (key, expected) in [(ShortcutAction.real3D, InputMode.real3D), (.real3D, .normal),
                                (.fullSBS, .fullSBS), (.real3D, .real3D), (.fullSBS, .fullSBS)] {
            state = try session.perform(.shortcut(key), previous: state).state
            #expect(state.inputMode == expected)
            #expect(try session.snapshot(previous: GlassesState()).inputMode == expected)
            #expect(state.features[.stabilizer] == true)
        }
        // The wearer selected REAL 3D with the frame controls while our panel was closed.
        device.values[.inputMode] = .number(2)
        state = try session.perform(.shortcut(.real3D), previous: state).state
        #expect(state.inputMode == .normal)
        #expect(device.writes.allSatisfy { $0.command == 0x2822 })
        #expect(device.writes.map { $0.body.last } == [2, 0, 1, 2, 1, 0])
    }

    @Test func unrecognizedInputDoesNotAppearAsNormal2D() throws {
        let device = StubChannel()
        device.values[.inputMode] = .number(77)
        let previous = GlassesState(firmware: "1.8.0", inputMode: .real3D)
        let state = try GlassesSession(channel: device).snapshot(previous: previous)
        #expect(state.inputMode == nil && state.brightness == 6)
        #expect(device.writes.isEmpty)
    }

    @Test func missingInputNeverTogglesBasedOnAStaleValue() throws {
        let device = StubChannel()
        device.values[.inputMode] = nil
        let previous = GlassesState(firmware: "1.8.0", inputMode: .real3D, depthEffect: .soft)
        let session = GlassesSession(channel: device)
        let state = try session.snapshot(previous: previous)
        #expect(state.inputMode == nil && state.depthEffect == nil)
        for action in [ShortcutAction.real3D, .fullSBS] {
            #expect(throws: DeviceError.unknownState) { try session.perform(.shortcut(action), previous: previous) }
        }
        #expect(device.writes.isEmpty)
    }

    @Test func unexpectedModeDoesNotBlockOtherControls() throws {
        let device = StubChannel()
        device.values[.spatialMode] = .number(17)
        device.values[.brightness] = .number(9)
        let session = GlassesSession(channel: device)
        let result = try session.perform(.shortcut(.brighter), previous: GlassesState())
        #expect(result.state.mode == nil)
        #expect(result.state.brightness == 9 && result.state.tint == .medium)
        #expect(device.writes.isEmpty)
        let next = try session.perform(.shortcut(.dimmer), previous: result.state)
        #expect(next.state.brightness == 8)
        #expect(device.writes.map(\.command) == [0x271c])
    }

    @Test func restoresTheLastNonclearTintAndReadsPhysicalChanges() throws {
        let device = StubChannel()
        let session = GlassesSession(channel: device)
        let clear = try session.perform(.shortcut(.toggleTint), previous: GlassesState()).state
        #expect(clear.tint == .clear && clear.lastTint == .medium)
        let medium = try session.perform(.shortcut(.toggleTint), previous: clear).state
        #expect(medium.tint == .medium)
        device.values[.tint] = .number(2)
        let dark = try session.perform(.shortcut(.cycleTint), previous: medium).state
        #expect(dark.tint == .clear && dark.lastTint == .dark)
        device.values[.brightness] = .number(8)
        let brighter = try session.perform(.shortcut(.brighter), previous: dark).state
        #expect(brighter.brightness == 9)
        #expect(try ShortcutAction.brighter.control(in: brighter) == .brightness(9))
        #expect(try ShortcutAction.dimmer.control(in: GlassesState(brightness: 0)) == .brightness(0))
    }

    @Test func featureTogglesAreIndependent() throws {
        let device = StubChannel()
        let session = GlassesSession(channel: device)
        let off = try session.perform(.shortcut(.stabilizer), previous: GlassesState()).state
        #expect(off.features[.stabilizer] == false)
        let on = try session.perform(.shortcut(.wearDetection), previous: off).state
        #expect(on.features[.wearDetection] == true)
        #expect(on.features[.stabilizer] == false)
        #expect(device.writes.map(\.command) == [0x28a7, 0x2719])
        #expect(throws: DeviceError.unknownState) { try ShortcutAction.stabilizer.control(in: GlassesState()) }
    }

    @Test func ultraWideTakesPrecedenceAndBusyModeIsRetried() throws {
        let device = StubChannel()
        device.values[.spatialMode] = .empty
        device.values[.ultraWide] = .number(1)
        device.rejected[0x282c] = [.rejected(5001), .rejected(5001)]
        var pauses: [TimeInterval] = []
        let session = GlassesSession(channel: device, pause: { pauses.append($0) })
        let wide = try session.snapshot(previous: GlassesState())
        #expect(wide.mode == .ultraWide)
        let result = try session.perform(.set(.mode(.follow)), previous: wide).state
        #expect(result.mode == .follow && result.ultraWide == false)
        #expect(device.writes.map(\.command) == [0x2826, 0x282c, 0x282c, 0x282c])
        #expect(pauses.count == 2)
    }

    @Test func noRetryOnAmbiguousOrRejectedWrite() {
        for error in [DeviceError.timeout, .rejected(10001), .unsupported] {
            let device = StubChannel()
            device.rejected[0x2822] = [error]
            let session = GlassesSession(channel: device)
            #expect(throws: error) { try session.perform(.shortcut(.fullSBS), previous: GlassesState()) }
            #expect(device.writes.count == 1)
        }
        let device = StubChannel()
        device.replies[0x271c] = .number(1)
        #expect(throws: DeviceError.invalidReply) {
            try GlassesSession(channel: device).perform(.set(.brightness(2)), previous: GlassesState())
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["XREAL_LIVE"] == "1"))
    func readConnectedGlasses() async throws {
        let result = try await USBClient().perform(.refresh, previous: GlassesState())
        let state = result.state
        #expect(!state.firmware.isEmpty)
        #expect(result.action == nil)
        #expect(state.brightness != nil)
        #expect(state.tint != nil)
        #expect(state.inputMode != nil)
        #expect(state.ultraWide != nil)
        #expect(state.features[.stabilizer] != nil)
    }
}
