import Foundation
import simd

/// Fuses the glasses' gyroscope and accelerometer into a head rotation.
///
/// Gravity only cancels tilt drift. The reported pose is relative to the last
/// recenter, so a reclined starting position still counts as "forward".
/// Output uses WebXR axes: x right, y up, z towards the wearer.
struct HeadTracker {
    private var orientation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var neutral = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var lastTime: UInt64?
    private var bias = SIMD3<Double>.zero
    private var window = StillnessWindow()
    private(set) var angularVelocity = SIMD3<Double>.zero

    private static let worldUp = SIMD3<Double>(0, 1, 0)
    /// Rate, per second, at which measured gravity pulls out tilt error.
    private static let tiltGain = 0.2

    var rotation: simd_quatd { (neutral.inverse * orientation).normalized }

    mutating func recenter() { neutral = orientation }

    /// The sensor's axes are x right, y down, z forward.
    mutating func update(timeNs: UInt64, gyro: SIMD3<Double>, acceleration: SIMD3<Double>) {
        let gyro = SIMD3(gyro.x, -gyro.y, -gyro.z)
        let acceleration = SIMD3(acceleration.x, -acceleration.y, -acceleration.z)
        let strength = simd_length(acceleration)
        let gravityIsReliable = (8.8...10.6).contains(strength)

        guard let previous = lastTime else {
            guard gravityIsReliable else { return }
            orientation = simd_quatd(from: acceleration / strength, to: Self.worldUp)
            neutral = orientation
            lastTime = timeNs
            return
        }
        guard timeNs > previous else {
            // The glasses restarted their clock.
            if previous - timeNs > 1_000_000_000 { lastTime = timeNs }
            return
        }
        lastTime = timeNs
        if let drift = window.add(gyro) { bias += (drift - bias) * 0.1 }
        angularVelocity = gyro - bias

        let elapsed = Double(timeNs - previous) / 1e9
        guard elapsed < 0.1 else { return }
        var rate = angularVelocity
        if gravityIsReliable {
            let expectedUp = orientation.inverse.act(Self.worldUp)
            rate += simd_cross(acceleration / strength, expectedUp) * Self.tiltGain
        }
        let speed = simd_length(rate)
        if speed > 1e-9 {
            orientation = (orientation * simd_quatd(angle: speed * elapsed, axis: rate / speed)).normalized
        }
    }
}

/// Finds seconds in which the head is steady enough to reveal gyro drift.
/// A slow deliberate turn has a larger mean than real drift and is ignored.
private struct StillnessWindow {
    private var count = 0.0
    private var sum = SIMD3<Double>.zero
    private var squares = SIMD3<Double>.zero

    mutating func add(_ gyro: SIMD3<Double>) -> SIMD3<Double>? {
        count += 1
        sum += gyro
        squares += gyro * gyro
        guard count == 1000 else { return nil }
        let mean = sum / count
        let variance = squares / count - mean * mean
        self = Self()
        return variance.max() < 0.015 * 0.015 && simd_length(mean) < 0.02 ? mean : nil
    }
}
