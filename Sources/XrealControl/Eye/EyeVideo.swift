import CoreMedia
import Foundation

/// One message from the Eye's video port: a 97-byte header, then Annex B HEVC.
/// Parameter sets arrive in a message of their own before each key frame.
struct EyePacket {
    static let command: UInt16 = 0x2785
    static let headerSize = 97

    let width: Int
    let height: Int
    let nanoseconds: UInt64
    let annexB: ArraySlice<UInt8>
    let units: [ArraySlice<UInt8>]

    init(command: UInt16, payload: [UInt8]) throws {
        guard command == Self.command, payload.count > Self.headerSize else { throw DeviceError.invalidReply }
        func little(_ offset: Int, _ count: Int) -> UInt64 {
            payload[offset..<offset + count].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        width = Int(little(12, 4))
        height = Int(little(16, 4))
        nanoseconds = little(24, 8)
        annexB = payload[Self.headerSize...]
        units = Self.split(annexB)
        guard annexB.starts(with: [0, 0, 0, 1]), !units.isEmpty else { throw DeviceError.invalidReply }
    }

    static func type(_ unit: ArraySlice<UInt8>) -> UInt8 { (unit[unit.startIndex] >> 1) & 0x3f }

    var pictures: [ArraySlice<UInt8>] { units.filter { Self.type($0) < 32 } }
    var isKeyFrame: Bool { pictures.contains { (16...21).contains(Self.type($0)) } }

    /// VPS, SPS and PPS, when this message carries all three.
    var parameterSets: [[UInt8]]? {
        let sets = [32, 33, 34].compactMap { type in units.first { Self.type($0) == type }.map(Array.init) }
        return sets.count == 3 ? sets : nil
    }

    private static func split(_ data: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
        data.withUnsafeBufferPointer { bytes in
            var result: [ArraySlice<UInt8>] = []
            var start: Int?
            func close(at end: Int) {
                guard let start else { return }
                var end = end
                while end > start, bytes[end - 1] == 0 { end -= 1 } // Trailing zeros belong to the next start code.
                if end > start { result.append(data[data.startIndex + start..<data.startIndex + end]) }
            }
            var index = 0
            while index + 2 < bytes.count {
                if bytes[index + 2] > 1 { index += 3 }
                else if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                    close(at: index)
                    index += 3
                    start = index
                } else { index += 1 }
            }
            close(at: bytes.count)
            return result
        }
    }
}

/// Turns packets into sample buffers, starting at the first key frame.
struct EyeSampler {
    private(set) var format: CMFormatDescription?
    private var parameters: [[UInt8]] = []
    private var started = false
    private var first: UInt64 = 0
    private var last = CMTime.invalid
    static let frame = CMTime(value: 33_333_333, timescale: 1_000_000_000)

    mutating func sample(_ packet: EyePacket) throws -> CMSampleBuffer? {
        if let sets = packet.parameterSets, sets != parameters {
            // An MP4 track can't change shape halfway through.
            guard !started else { throw CLIError.operation("The Eye changed its video format while recording.") }
            parameters = sets
            format = try Self.makeFormat(sets)
        }
        guard let format, !packet.pictures.isEmpty, started || packet.isKeyFrame else { return nil }
        if !started {
            started = true
            first = packet.nanoseconds
        }
        var time = packet.nanoseconds >= first
            ? CMTime(value: Int64(clamping: packet.nanoseconds - first), timescale: 1_000_000_000) : .zero
        // Keep frames in order even if the glasses repeat a timestamp.
        if last.isValid, time <= last { time = last + Self.frame }
        last = time

        var data = Data()
        for unit in packet.pictures {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: unit)
        }
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block))
        guard let block else { throw DeviceError.invalidReply }
        try check(data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: data.count)
        })
        var timing = CMSampleTimingInfo(duration: Self.frame, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample))
        if !packet.isKeyFrame, let sample,
           let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            list.first?[kCMSampleAttachmentKey_NotSync] = true
        }
        return sample
    }

    private static func makeFormat(_ sets: [[UInt8]]) throws -> CMFormatDescription? {
        var format: CMFormatDescription?
        try sets[0].withUnsafeBufferPointer { vps in
            try sets[1].withUnsafeBufferPointer { sps in
                try sets[2].withUnsafeBufferPointer { pps in
                    try check(CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3,
                        parameterSetPointers: [vps.baseAddress!, sps.baseAddress!, pps.baseAddress!],
                        parameterSetSizes: [vps.count, sps.count, pps.count], nalUnitHeaderLength: 4,
                        extensions: nil, formatDescriptionOut: &format))
                }
            }
        }
        return format
    }
}

func check(_ status: OSStatus) throws {
    guard status == noErr else { throw CLIError.operation("Couldn’t process the Eye’s video (\(status)).") }
}
