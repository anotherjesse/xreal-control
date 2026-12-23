import Foundation
import Testing
@testable import XrealControl

struct ProtocolTests {
    private func write(_ change: Control, wide: Bool? = false) throws -> [Request] {
        try Request.writes(for: change, ultraWide: wide)
    }

    @Test func nativeFrames() throws {
        #expect(Request.read(.brightness).packet(transaction: 1) ==
                [0x27, 0x1b, 0, 0, 0, 6, 0x80, 0, 0, 1, 0x18, 0])
        #expect(try write(.recenter)[0].packet(transaction: 8) ==
                [0x28, 0x27, 0, 0, 0, 6, 0x80, 0, 0, 8, 0x1a, 0])
        #expect(try write(.inputMode(.fullSBS))[0].packet(transaction: 7) ==
                [0x28, 0x22, 0, 0, 0, 8, 0x80, 0, 0, 7, 0x1a, 2, 8, 1])
        #expect(try write(.inputMode(.real3D))[0].packet(transaction: 7) ==
                [0x28, 0x22, 0, 0, 0, 8, 0x80, 0, 0, 7, 0x1a, 2, 8, 2])
        #expect(try write(.inputMode(.normal))[0].body == [0x1a, 2, 8, 0])
        #expect(try write(.distance(40))[0].body == [0x1a, 5, 0x0d, 0, 0, 0x80, 0x40])
        #expect(try write(.size(95))[0].body == [0x1a, 5, 0x0d, 0x33, 0x33, 0x73, 0x3f])
    }

    @Test func writesStayWithinLimits() throws {
        for control in [Control.brightness(-1), .brightness(10), .size(34), .size(131), .distance(9), .distance(101)] {
            #expect(throws: DeviceError.invalidValue) { try write(control) }
        }
        for control in [Control.brightness(0), .brightness(9), .size(35), .size(130), .distance(10), .distance(100)] {
            #expect(try write(control).count == 1)
        }
        for (control, id, value) in [(Control.brightness(9), 0x271c, 9), (.tint(.medium), 0x2727, 1),
                                     (.tint(.dark), 0x2727, 2), (.tint(.clear), 0x2727, 0),
                                     (.mode(.follow), 0x282c, 1), (.mode(.anchor), 0x282c, 0),
                                     (.mode(.sideView), 0x282c, 2), (.mode(.ultraWide), 0x2826, 1),
                                     (.feature(.frameButtons, true), 0x2829, 0), (.feature(.frameButtons, false), 0x2829, 1),
                                     (.feature(.wearDetection, false), 0x2719, 0), (.feature(.stabilizer, true), 0x28a7, 1)] {
            let request = try write(control)[0]
            #expect(request.command == UInt16(id))
            #expect(request.body == [0x1a, 2, 8, UInt8(value)])
        }
        let sequence = try write(.mode(.follow), wide: true)
        #expect(sequence.map(\.command) == [0x2826, 0x282c])
        #expect(sequence.map(\.body) == [[0x1a, 2, 8, 0], [0x1a, 2, 8, 1]])
        #expect(try write(.mode(.ultraWide), wide: true).isEmpty)
    }

    private func reply(_ bytes: [UInt8]) throws -> Property? {
        try Property.decode(command: 0x271b, payload: [0, 0, 0, 1] + bytes, matching: .read(.brightness), transaction: 1)
    }

    @Test func parsesPropertiesAndStatus() throws {
        #expect(try reply([0x22, 2, 0x10, 9]) == .number(9))
        #expect(try reply([0x22, 0])?.integer == 0)
        #expect(try reply([0x22, 2, 8, 0]) == .empty)
        #expect(try reply([0x22, 4, 8, 0, 0x10, 2]) == .number(2))
        #expect(try reply([0x22, 5, 0x12, 3, 49, 46, 56]) == .text("1.8"))
        #expect(try reply([0x22, 5, 0x15, 0x66, 0x66, 0xa6, 0x3f]) == .float(1.3))
        #expect(throws: DeviceError.rejected(5001)) { try reply([0x22, 3, 8, 0x89, 0x27]) }
    }

    @Test func dropsNotificationsAndHandlesOlderFirmware() throws {
        let request = Request.read(.spatialMode)
        #expect(try Property.decode(command: 0x272e, payload: [1], matching: request, transaction: 3) == nil)
        #expect(try Property.decode(command: 0x28b5, payload: [0, 0, 0, 2, 0x22, 0],
                                    matching: request, transaction: 3) == nil)
        let echo: [UInt8] = [0x28, 0xb5, 0, 0, 0, 6, 0x80, 0, 0, 3, 0x18, 0]
        #expect(throws: DeviceError.unsupported) {
            try Property.decode(command: 0xffde, payload: echo, matching: request, transaction: 3)
        }
        #expect(try Property.decode(command: 0xffde, payload: echo, matching: request, transaction: 4) == nil)
    }

    @Test func rejectsTruncatedOrInvalidData() {
        let invalid: [[UInt8]] = [[], [0x20], [0x22], [0x22, 0x80], [0x22, 2, 0x10], [0x22, 1, 0x10],
                                  [0x22, 2, 0x10, 0x80], [0x22, 6, 0x10, 255, 255, 255, 255, 127],
                                  [0x22, 1, 0x99], [0x22, 2, 0x12, 0x3f], [0x22, 3, 0x12, 1, 255],
                                  [0x22, 5, 0x15, 0, 0, 0x80, 0x7f], [0x22, 0, 0x10, 1]]
        for bytes in invalid {
            #expect(throws: DeviceError.invalidReply) { try reply(bytes) }
        }
    }

    @Test func depthUsesTheDedicatedEffectSelector() throws {
        #expect(Request.read(.depthEffect).packet(transaction: 4) ==
                [0x28, 0xb2, 0, 0, 0, 6, 0x80, 0, 0, 4, 0x18, 0])
        for effect in DepthEffect.allCases {
            #expect(try write(.depthEffect(effect))[0].packet(transaction: 5) ==
                    [0x28, 0xb1, 0, 0, 0, 8, 0x80, 0, 0, 5, 0x1a, 2, 8, UInt8(effect.rawValue)])
        }
        #expect(DepthEffect.allCases.map(\.title) == ["Soft", "Natural", "Enhanced", "Furious"])
    }
}
