import Foundation
import simd

/// Fuses the glasses' gyroscope and accelerometer into a head rotation and
/// estimates zero-lag body angular velocity and gated angular acceleration.
///
/// Gravity only cancels tilt drift. The reported pose is relative to the last
/// recenter, so a reclined starting position still counts as "forward".
/// Output uses WebXR axes: x right, y up, z towards the wearer.
struct HeadTracker: Sendable {
    private var orientation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var neutral = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var lastTime: UInt64?
    private var bias = SIMD3<Double>.zero
    private var stillnessUpdates = 0
    private var window = StillnessWindow()
    private var smoothedAcceleration: SIMD3<Double>?
    private var rateHistory = RateRingBuffer()
    private(set) var angularVelocity = SIMD3<Double>.zero
    private(set) var angularAcceleration = SIMD3<Double>.zero

    private static let worldUp = SIMD3<Double>(0, 1, 0)
    private static let standardGravity = 9.80665
    /// Base rate, per second, at which measured gravity pulls out tilt error.
    private static let tiltGain = 0.2
    /// Characteristic angular speed (rad/s) above which acceleration unlocks (~14 deg/s).
    private static let accelSpeedGate = 0.25
    /// Physical ceiling on estimated head angular acceleration (rad/s^2).
    private static let maxAngularAcceleration = 80.0

    var rotation: simd_quatd { (neutral.inverse * orientation).normalized }

    mutating func recenter() { neutral = orientation }

    /// The sensor's axes are x right, y down, z forward.
    /// Returns true if the sample advanced the tracker state.
    @discardableResult
    mutating func update(timeNs: UInt64, gyro: SIMD3<Double>, acceleration: SIMD3<Double>) -> Bool {
        let gyro = SIMD3(gyro.x, -gyro.y, -gyro.z)
        let acceleration = SIMD3(acceleration.x, -acceleration.y, -acceleration.z)
        let rawStrength = simd_length(acceleration)
        let gravityInWindow = (8.8...10.8).contains(rawStrength)

        guard let previous = lastTime else {
            guard gravityInWindow else { return false }
            orientation = simd_quatd(from: acceleration / rawStrength, to: Self.worldUp)
            neutral = orientation
            lastTime = timeNs
            smoothedAcceleration = acceleration
            rateHistory.clear()
            angularVelocity = .zero
            angularAcceleration = .zero
            return true
        }

        if timeNs <= previous {
            // Ignore duplicate or minor (< 5 ms) out-of-order packets.
            // If the glasses restarted their clock, re-anchor without snapping view.
            if previous - timeNs >= 5_000_000 {
                lastTime = timeNs
                window = StillnessWindow()
                rateHistory.clear()
                angularVelocity = .zero
                angularAcceleration = .zero
            }
            return false
        }

        let elapsed = Double(timeNs - previous) / 1e9
        lastTime = timeNs

        guard elapsed < 0.1 else {
            // After a stream drop, clear derivative memory so stale velocity is never extrapolated.
            window = StillnessWindow()
            rateHistory.clear()
            angularVelocity = .zero
            angularAcceleration = .zero
            smoothedAcceleration = acceleration
            if elapsed >= 0.25, gravityInWindow {
                let expectedUp = orientation.inverse.act(Self.worldUp)
                let correction = simd_cross(acceleration / rawStrength, expectedUp) * min(0.5, elapsed * 0.5)
                let corrSpeed = simd_length(correction)
                if corrSpeed > 1e-9 {
                    orientation = (orientation * simd_quatd(angle: corrSpeed, axis: correction / corrSpeed)).normalized
                }
            }
            return true
        }

        if let drift = window.add(gyro: gyro, acceleration: acceleration, dt: elapsed) {
            stillnessUpdates += 1
            let gain = max(0.15, 1.0 / Double(stillnessUpdates))
            bias += (drift - bias) * gain
        }

        let unbiasedGyro = gyro - bias
        rateHistory.append(timeNs: timeNs, omega: unbiasedGyro)
        (angularVelocity, angularAcceleration) = rateHistory.estimate(
            speedGate: Self.accelSpeedGate,
            maxAccel: Self.maxAngularAcceleration
        )

        // Low-pass accelerometer (~25 ms tau) and suppress centripetal false-tilt during fast turns.
        let accelAlpha = min(1.0, elapsed / (0.025 + elapsed))
        let filteredAccel = if let prevAccel = smoothedAcceleration {
            prevAccel + (acceleration - prevAccel) * accelAlpha
        } else {
            acceleration
        }
        smoothedAcceleration = filteredAccel

        var rate = unbiasedGyro
        let filteredStrength = simd_length(filteredAccel)
        if gravityInWindow, filteredStrength > 1e-3 {
            let gDeviation = (filteredStrength - Self.standardGravity) / 0.60
            let jerkRatio = (rawStrength - filteredStrength) / 0.45
            let turnRatio = simd_length(unbiasedGyro) / 0.6
            let confidence = exp(-0.5 * (gDeviation * gDeviation + jerkRatio * jerkRatio)) / (1.0 + turnRatio * turnRatio)
            if confidence > 1e-3 {
                let expectedUp = orientation.inverse.act(Self.worldUp)
                rate += simd_cross(filteredAccel / filteredStrength, expectedUp) * (Self.tiltGain * confidence)
            }
        }

        let speed = simd_length(rate)
        if speed > 1e-9 {
            orientation = (orientation * simd_quatd(angle: speed * elapsed, axis: rate / speed)).normalized
        }
        return true
    }
}

/// Fixed-capacity 12-sample (~12 ms at 1 kHz) ring buffer computing a zero-lag
/// velocity estimate and speed-gated least-squares angular acceleration.
private struct RateRingBuffer: Sendable {
    private static let capacity = 12
    private static let shortCount = 4

    private var times = [UInt64](repeating: 0, count: capacity)
    private var rates = [SIMD3<Double>](repeating: .zero, count: capacity)
    private var head = 0
    private var count = 0

    mutating func clear() {
        head = 0
        count = 0
    }

    mutating func append(timeNs: UInt64, omega: SIMD3<Double>) {
        times[head] = timeNs
        rates[head] = omega
        head = (head + 1) % Self.capacity
        if count < Self.capacity { count += 1 }
    }

    func estimate(speedGate: Double, maxAccel: Double) -> (velocity: SIMD3<Double>, acceleration: SIMD3<Double>) {
        guard count > 0 else { return (.zero, .zero) }
        let newestIndex = (head + Self.capacity - 1) % Self.capacity
        let newestTime = times[newestIndex]

        // Short 4-sample boxcar average for low rest noise (~1.5 ms center age at 1 kHz).
        let nShort = min(count, Self.shortCount)
        var shortSum = SIMD3<Double>.zero
        var shortAgeSum = 0.0
        for offset in 0..<nShort {
            let idx = (newestIndex + Self.capacity - offset) % Self.capacity
            shortSum += rates[idx]
            shortAgeSum += Double(newestTime - times[idx]) / 1e9
        }
        let wShort = shortSum / Double(nShort)
        let shortDelay = shortAgeSum / Double(nShort)

        guard count >= 4 else { return (wShort, .zero) }
        let oldestIndex = (head + Self.capacity - count) % Self.capacity
        let span = Double(newestTime - times[oldestIndex]) / 1e9
        guard span >= 0.0025 && span <= 0.040 else { return (wShort, .zero) }

        // Ordinary least-squares slope over the ring buffer with x_i <= 0 anchored at newestTime.
        let invN = 1.0 / Double(count)
        var xMean = 0.0
        var wMean = SIMD3<Double>.zero
        for offset in 0..<count {
            let idx = (newestIndex + Self.capacity - offset) % Self.capacity
            let x = -Double(newestTime - times[idx]) / 1e9
            xMean += x
            wMean += rates[idx]
        }
        xMean *= invN
        wMean *= invN

        var denom = 0.0
        var numer = SIMD3<Double>.zero
        for offset in 0..<count {
            let idx = (newestIndex + Self.capacity - offset) % Self.capacity
            let dx = -Double(newestTime - times[idx]) / 1e9 - xMean
            denom += dx * dx
            numer += dx * (rates[idx] - wMean)
        }
        guard denom > 1e-12 else { return (wShort, .zero) }

        let rawAlpha = numer / denom
        let speedSq = simd_length_squared(wShort)
        let gate = speedSq / (speedSq + speedGate * speedGate)
        var alpha = rawAlpha * gate
        let alphaMag = simd_length(alpha)
        if alphaMag > maxAccel {
            alpha *= maxAccel / alphaMag
        }

        // Undo the short-window averaging lag during active motion so velocity has zero phase delay.
        let velocity = wShort + alpha * shortDelay
        return (velocity, alpha)
    }
}

/// Finds ~1-second intervals in which the head is steady enough to reveal gyro drift.
/// A slow deliberate turn has a larger mean than real drift and is ignored.
private struct StillnessWindow: Sendable {
    private var count = 0.0
    private var duration = 0.0
    private var gyroSum = SIMD3<Double>.zero
    private var gyroSquares = SIMD3<Double>.zero
    private var accelSum = SIMD3<Double>.zero
    private var accelSquares = SIMD3<Double>.zero

    mutating func add(gyro: SIMD3<Double>, acceleration: SIMD3<Double>, dt: Double) -> SIMD3<Double>? {
        count += 1
        duration += dt
        gyroSum += gyro
        gyroSquares += gyro * gyro
        accelSum += acceleration
        accelSquares += acceleration * acceleration
        guard duration >= 0.9995 && count >= 100 else { return nil }
        let gyroMean = gyroSum / count
        let gyroVariance = gyroSquares / count - gyroMean * gyroMean
        let accelMean = accelSum / count
        let accelVariance = accelSquares / count - accelMean * accelMean
        self = Self()
        let steadyGyro = gyroVariance.max() < 0.015 * 0.015 && simd_length(gyroMean) < 0.02
        let steadyAccel = accelVariance.max() < 0.20 * 0.20 && (8.8...10.8).contains(simd_length(accelMean))
        return steadyGyro && steadyAccel ? gyroMean : nil
    }
}
