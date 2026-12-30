import Foundation

/// Only named getters are permitted. An empty read body sent to a setter
/// can actually change a setting on One-series firmware.
enum ReadCommand: UInt16, Sendable {
    case firmware = 0x271d, brightness = 0x271b, tint = 0x2726
    case spatialMode = 0x28b5, ultraWide = 0x2825, inputMode = 0x2821
    case stabilizer = 0x28a6, wearDetection = 0x2718
    case size = 0x289d, distance = 0x28a0
    case depthEffect = 0x28b2   // NRDpGetDepthShiftedMode
}

struct Request: Equatable {
    let command: UInt16
    let body: [UInt8]

    private init(_ command: UInt16, _ body: [UInt8]) {
        self.command = command
        self.body = body
    }

    static func read(_ key: ReadCommand) -> Self { Self(key.rawValue, [0x18, 0]) }

    // NRRgbCameraStart / NRRgbCameraStop. Video arrives on its own port.
    static let startEye = Self(0x2781, [0x1a, 0])
    static let stopEye = Self(0x2782, [0x1a, 0])

    static func writes(for change: Control, ultraWide: Bool?) throws -> [Self] {
        func number(_ id: UInt16, _ value: Int) -> Self {
            Self(id, [0x1a, 0x02, 0x08, UInt8(value)])
        }
        func float(_ id: UInt16, _ value: Float) -> Self {
            Self(id, [0x1a, 0x05, 0x0d] + withUnsafeBytes(of: value.bitPattern.littleEndian, Array.init))
        }

        switch change {
        case let .brightness(value):
            guard Control.brightnessRange.contains(value) else { throw DeviceError.invalidValue }
            return [number(0x271c, value)]
        case let .tint(value): return [number(0x2727, value.rawValue)]
        case .mode(.ultraWide): return ultraWide == true ? [] : [number(0x2826, 1)]
        case let .mode(value):
            var requests = ultraWide == true ? [number(0x2826, 0)] : []
            requests.append(number(0x282c, value.rawValue))
            return requests
        case .recenter: return [Self(0x2827, [0x1a, 0])]
        case let .size(value):
            guard Control.sizeRange.contains(value) else { throw DeviceError.invalidValue }
            return [float(0x289e, Float(value) / 100)]
        case let .distance(value):
            guard Control.distanceRange.contains(value) else { throw DeviceError.invalidValue }
            return [float(0x28a1, Float(value) / 10)]
        case let .inputMode(mode): return [number(0x2822, mode.rawValue)]
        case let .depthEffect(effect): return [number(0x28b1, effect.rawValue)] // NRDpSetDepthShiftedMode
        case let .feature(.stabilizer, enabled): return [number(0x28a7, enabled ? 1 : 0)]
        case let .feature(.wearDetection, enabled): return [number(0x2719, enabled ? 1 : 0)]
        case let .feature(.frameButtons, enabled): return [number(0x2829, enabled ? 0 : 1)]
        }
    }

    func packet(transaction: UInt32) -> [UInt8] {
        var packet = withUnsafeBytes(of: command.bigEndian, Array.init)
        packet += withUnsafeBytes(of: UInt32(body.count + 4).bigEndian, Array.init)
        packet += withUnsafeBytes(of: (transaction | 0x8000_0000).bigEndian, Array.init)
        return packet + body
    }
}

enum Property: Equatable {
    case empty, number(Int), float(Float), text(String)

    var integer: Int? {
        switch self {
        case .empty: 0 // Protobuf omits default-valued scalars.
        case let .number(n): n
        default: nil
        }
    }

    private struct Reader {
        var bytes: ArraySlice<UInt8>
        mutating func byte() throws -> UInt8 {
            guard let next = bytes.popFirst() else { throw DeviceError.invalidReply }
            return next
        }

        mutating func varint() throws -> Int {
            var value = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                let next = try byte()
                if shift == 28 && next > 15 { throw DeviceError.invalidReply }
                value |= Int(next & 0x7f) << shift
                if next & 0x80 == 0 { return value }
            }
            throw DeviceError.invalidReply
        }

        mutating func checkLength() throws {
            let length = try varint()
            guard length == bytes.count else { throw DeviceError.invalidReply }
        }
    }

    /// Nil denotes an unsolicited notification or a different transaction.
    static func decode(command: UInt16, payload: [UInt8], matching request: Request,
                       transaction: UInt32) throws -> Property? {
        // A 1S on 1.8 returns the original request inside 0xffde for
        // unsupported getters. It still answers the other commands normally.
        if command == 0xffde, payload == request.packet(transaction: transaction) {
            throw DeviceError.unsupported
        }
        guard command == request.command else { return nil }
        guard payload.count >= 4 else { throw DeviceError.invalidReply }
        guard payload.prefix(4).uint32BE == transaction else { return nil }

        var reader = Reader(bytes: payload.dropFirst(4))
        guard try reader.byte() == 0x22 else { throw DeviceError.invalidReply }
        try reader.checkLength()
        if reader.bytes.first == 0x08 {
            _ = try reader.byte()
            let status = try reader.varint()
            if status != 0 { throw DeviceError.rejected(status) }
        }
        if reader.bytes.isEmpty { return .empty }
        switch try reader.byte() {
        case 0x10:
            let value = try reader.varint()
            guard reader.bytes.isEmpty else { throw DeviceError.invalidReply }
            return .number(value)
        case 0x12:
            try reader.checkLength()
            guard let string = String(bytes: reader.bytes, encoding: .utf8) else { throw DeviceError.invalidReply }
            return .text(string)
        case 0x15:
            guard reader.bytes.count == 4 else { throw DeviceError.invalidReply }
            let value = Float(bitPattern: reader.bytes.uint32BE.byteSwapped)
            guard value.isFinite else { throw DeviceError.invalidReply }
            return .float(value)
        default: throw DeviceError.invalidReply
        }
    }
}

extension ArraySlice<UInt8> {
    var uint32BE: UInt32 { reduce(0) { ($0 << 8) | UInt32($1) } }
}
