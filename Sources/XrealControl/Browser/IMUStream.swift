import Darwin
import Foundation

struct IMUSample: Equatable, Sendable {
    var timeNs: UInt64
    var gyro: SIMD3<Double>
    var acceleration: SIMD3<Double>
}

/// Maps hardware IMU timestamps onto the host monotonic clock (`DispatchTime`)
/// using a sliding lower-envelope filter so USB/TCP burst delays do not shift
/// reported measurement times.
struct SensorClock: Sendable {
    private struct Bucket: Sendable {
        var deviceMs: Double
        var minOffsetMs: Double
    }

    private var anchorDeviceNs: UInt64?
    private var anchorHostNs: UInt64 = 0
    private var lastDeviceNs: UInt64 = 0
    private var lastDeviceMs: Double = 0
    private var lastHostMs: Double = 0
    private var offsetMs: Double = 0
    private var buckets: [Bucket] = []

    /// Drift allowance across the 5 s lower-envelope window (50 ppm = 0.05 ms/s).
    private static let maxDriftRate = 0.00005
    /// Maximum upward slew rate when queue minima rise (0.25 ms/s).
    private static let upwardSlewRate = 0.00025
    private static let bucketSpanMs = 250.0
    private static let windowSpanMs = 5_000.0

    mutating func reset() {
        anchorDeviceNs = nil
        buckets.removeAll(keepingCapacity: true)
    }

    /// Updates the lower-envelope clock model using the newest sample in a
    /// `recv()` batch paired with the immediate host `recv()` completion time.
    mutating func observeBatch(newestSampleNs: UInt64, receivedAtHostNs: UInt64) {
        guard let baseDevice = anchorDeviceNs else {
            startEpoch(deviceNs: newestSampleNs, hostNs: receivedAtHostNs)
            return
        }
        // Reset on backward hardware clock jump (>= 5 ms) or large host/device divergence.
        if newestSampleNs < lastDeviceNs {
            if lastDeviceNs - newestSampleNs >= 5_000_000 {
                startEpoch(deviceNs: newestSampleNs, hostNs: receivedAtHostNs)
            }
            return
        }
        let deviceMs = Double(newestSampleNs - baseDevice) / 1e6
        let hostMs = Double(receivedAtHostNs >= anchorHostNs ? receivedAtHostNs - anchorHostNs : 0) / 1e6
        let deltaDevice = deviceMs - lastDeviceMs
        let deltaHost = hostMs - lastHostMs
        if abs(deltaHost - deltaDevice) > 250.0 || deltaDevice < 0 {
            startEpoch(deviceNs: newestSampleNs, hostNs: receivedAtHostNs)
            return
        }

        let observedOffset = hostMs - deviceMs
        if let last = buckets.last, deviceMs - last.deviceMs < Self.bucketSpanMs {
            buckets[buckets.count - 1].minOffsetMs = min(last.minOffsetMs, observedOffset)
        } else {
            buckets.append(Bucket(deviceMs: deviceMs, minOffsetMs: observedOffset))
            while let first = buckets.first, deviceMs - first.deviceMs > Self.windowSpanMs, buckets.count > 1 {
                buckets.removeFirst()
            }
        }

        var target = observedOffset
        for bucket in buckets {
            let age = max(0, deviceMs - bucket.deviceMs)
            target = min(target, bucket.minOffsetMs + age * Self.maxDriftRate)
        }

        if target <= offsetMs || deviceMs < 500.0 {
            // A smaller offset means less queueing delay than previously seen.
            offsetMs = target
        } else {
            let maxStep = max(0, deltaDevice) * Self.upwardSlewRate
            offsetMs = min(target, offsetMs + maxStep)
        }

        lastDeviceNs = newestSampleNs
        lastDeviceMs = deviceMs
        lastHostMs = hostMs
    }

    /// Converts a hardware `sample.timeNs` into host `DispatchTime` milliseconds.
    func hostTimeMs(for sampleTimeNs: UInt64) -> Double {
        guard let baseDevice = anchorDeviceNs else { return 0 }
        let signedDeltaNs = Int64(bitPattern: sampleTimeNs &- baseDevice)
        let deviceMs = Double(signedDeltaNs) / 1e6
        return Double(anchorHostNs) / 1e6 + deviceMs + offsetMs
    }

    private mutating func startEpoch(deviceNs: UInt64, hostNs: UInt64) {
        anchorDeviceNs = deviceNs
        anchorHostNs = hostNs
        lastDeviceNs = deviceNs
        lastDeviceMs = 0
        lastHostMs = 0
        offsetMs = 0
        buckets.removeAll(keepingCapacity: true)
        buckets.append(Bucket(deviceMs: 0, minOffsetMs: 0))
    }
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
        if start > 0 { buffer.removeFirst(start) }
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
    static func read(_ receive: ([IMUSample], UInt64) -> Void) {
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
            let receivedAtNs = DispatchTime.now().uptimeNanoseconds
            let samples = parser.consume(bytes[..<count])
            if !samples.isEmpty { receive(samples, receivedAtNs) }
        }
    }
}
