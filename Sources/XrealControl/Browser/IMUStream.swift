import Darwin
import Foundation

struct IMUSample: Equatable {
    var timeNs: UInt64
    var gyro: SIMD3<Double>
    var acceleration: SIMD3<Double>
}

/// Splits the byte stream on TCP port 52998 into inertial reports.
struct IMUParser {
    private var buffer: [UInt8] = []

    mutating func consume(_ bytes: some Sequence<UInt8>) -> [IMUSample] {
        buffer.append(contentsOf: bytes)
        var samples: [IMUSample] = []
        var start = 0
        while buffer.count - start >= 6 {
            let magic = UInt16(buffer[start]) << 8 | UInt16(buffer[start + 1])
            let length = Int(buffer[(start + 2)..<(start + 6)].uint32BE)
            guard magic == 0x2836, length <= 4096 else { start += 1; continue }
            guard buffer.count - start >= 6 + length else { break }
            if let sample = Self.sample(buffer[(start + 6)..<(start + 6 + length)]) { samples.append(sample) }
            start += 6 + length
        }
        buffer.removeFirst(start)
        return samples
    }

    private static func sample(_ report: ArraySlice<UInt8>) -> IMUSample? {
        guard report.count == 128 else { return nil }
        return report.withUnsafeBytes { bytes in
            guard UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x18, as: UInt32.self)) == 0x0b else { return nil }
            func value(_ offset: Int) -> Double {
                Double(Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))))
            }
            let gyro = SIMD3(value(0x1c), value(0x20), value(0x24))
            let acceleration = SIMD3(value(0x28), value(0x2c), value(0x30))
            guard (gyro + acceleration).sum().isFinite else { return nil }
            return IMUSample(timeNs: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
                             gyro: gyro, acceleration: acceleration)
        }
    }
}

enum IMUStream {
    /// Reads until the connection fails or goes quiet. Blocks its thread.
    static func read(_ receive: ([IMUSample]) -> Void) {
        guard TCPChannel.hasGlassesInterface() else { return }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var seconds = Int32(3)
        var quiet = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(descriptor, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &quiet, socklen_t(MemoryLayout<timeval>.size))

        var endpoint = sockaddr_in()
        endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        endpoint.sin_family = sa_family_t(AF_INET)
        endpoint.sin_port = UInt16(52998).bigEndian
        endpoint.sin_addr.s_addr = inet_addr("169.254.2.1")
        let connected = withUnsafePointer(to: &endpoint) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return }

        var parser = IMUParser()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = recv(descriptor, &bytes, bytes.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            receive(parser.consume(bytes[..<count]))
        }
    }
}
