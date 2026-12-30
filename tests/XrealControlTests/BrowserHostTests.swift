import Foundation
import simd
import Testing
@testable import XrealControl

@Suite struct BrowserHostTests {
    /// Generates sensor readings for a head turning at a constant rate, given
    /// in WebXR body axes, from a starting tilt.
    private func simulate(_ tracker: inout HeadTracker, start: simd_quatd, rate: SIMD3<Double>,
                          seconds: Double, from time: UInt64 = 0, drift: SIMD3<Double> = .zero) -> (simd_quatd, UInt64) {
        var truth = start
        var now = time
        for _ in 0..<Int(seconds * 1000) {
            now += 1_000_000
            let speed = simd_length(rate)
            if speed > 0 { truth = truth * simd_quatd(angle: speed / 1000, axis: rate / speed) }
            let up = truth.inverse.act([0, 9.8, 0]), gyro = rate + drift
            tracker.update(timeNs: now, gyro: [gyro.x, -gyro.y, -gyro.z], acceleration: [up.x, -up.y, -up.z])
        }
        return (truth, now)
    }

    private let level = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private func angle(_ a: simd_quatd, _ b: simd_quatd) -> Double {
        2 * acos(min(1, abs(simd_dot(a.vector, b.vector)))) * 180 / .pi
    }

    @Test func turningLeftAndLookingUpFollowWebXRSigns() {
        var tracker = HeadTracker()
        _ = simulate(&tracker, start: level, rate: [0, .pi / 2, 0], seconds: 0.5)
        #expect(angle(tracker.rotation, simd_quatd(angle: .pi / 4, axis: [0, 1, 0])) < 0.5)
        #expect(tracker.rotation.act([0, 0, -1]).x < -0.6)
        tracker = HeadTracker()
        _ = simulate(&tracker, start: level, rate: [.pi / 2, 0, 0], seconds: 0.5)
        #expect(tracker.rotation.act([0, 0, -1]).y > 0.6)
    }

    @Test func reclinedStartIsForward() {
        let reclined = simd_quatd(angle: .pi / 4, axis: [1, 0, 0])
        var tracker = HeadTracker()
        let (pose, time) = simulate(&tracker, start: reclined, rate: .zero, seconds: 2)
        #expect(angle(tracker.rotation, level) < 0.01)
        // A turn about the head's own axis is pure yaw, without any roll.
        _ = simulate(&tracker, start: pose, rate: [0, 0.5, 0], seconds: 1, from: time)
        #expect(angle(tracker.rotation, simd_quatd(angle: 0.5, axis: [0, 1, 0])) < 0.5)
    }

    @Test func gravityHoldsTiltAndStillnessRemovesDrift() {
        var tracker = HeadTracker()
        _ = simulate(&tracker, start: level, rate: .zero, seconds: 60, drift: [0.008, 0.008, 0])
        // Uncorrected this would be about 39 degrees.
        #expect(angle(tracker.rotation, level) < 8)
        #expect(abs(tracker.rotation.act([0, 0, -1]).y) < 0.01)
        tracker.recenter()
        #expect(angle(tracker.rotation, level) < 0.001)
    }

    @Test func parserFindsReportsAcrossChunksAndNoise() {
        var report = [UInt8](repeating: 0, count: 128)
        func put(_ value: some FixedWidthInteger, _ offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { report.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        put(UInt64(42), 8); put(UInt32(0x0b), 0x18)
        for (i, value) in [Float(1), 2, 3, 4, 5, 6].enumerated() { put(value.bitPattern, 0x1c + i * 4) }
        let packet: [UInt8] = [0x28, 0x36, 0, 0, 0, 128] + report
        var parser = IMUParser()
        #expect(parser.consume([0xff, 0x00] + packet.prefix(50)).isEmpty)
        let samples = parser.consume(packet.dropFirst(50) + packet)
        #expect(samples == Array(repeating: IMUSample(timeNs: 42, gyro: [1, 2, 3], acceleration: [4, 5, 6]), count: 2))
    }

    @Test func messagesRoundTripAndEndOfFileStops() throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(try #require(NativeMessage.encode(["type": "enter"])))
        try pipe.fileHandleForWriting.close()
        #expect(NativeMessage.read(from: pipe.fileHandleForReading)?["type"] as? String == "enter")
        #expect(NativeMessage.read(from: pipe.fileHandleForReading) == nil)
        #expect(BrowserHost.handles(["chrome-extension://abc/"]) && !BrowserHost.handles(["status"]))
    }

    @Test func blockedBrowserIsNotReportedAsUnplugged() {
        #expect(BrowserHost.explain(DeviceError.offline, usbConnected: true).contains("Local Network"))
        #expect(BrowserHost.explain(DeviceError.offline, usbConnected: false).contains("USB-C"))
        #expect(BrowserHost.explain(DeviceError.timeout, usbConnected: true) == DeviceError.timeout.localizedDescription)
    }

    private actor Recorder: GlassesClient {
        var state: GlassesState
        var writes: [Control] = []
        let failure: Control?
        var enableStabilizerOnFollow = false
        var enableStabilizerOnSBS = false
        init(_ state: GlassesState, failure: Control? = nil,
             enableStabilizerOnFollow: Bool = false, enableStabilizerOnSBS: Bool = false) {
            self.state = state
            self.failure = failure
            self.enableStabilizerOnFollow = enableStabilizerOnFollow
            self.enableStabilizerOnSBS = enableStabilizerOnSBS
        }
        func perform(_ command: DeviceCommand, previous: GlassesState) async throws -> DeviceUpdate {
            guard case let .set(control) = command else { return DeviceUpdate(state: state) }
            writes.append(control)
            if control == failure { throw DeviceError.timeout }
            state.record(control)
            if control == .mode(.follow), enableStabilizerOnFollow { state.features[.stabilizer] = true }
            if control == .inputMode(.fullSBS), enableStabilizerOnSBS { state.features[.stabilizer] = true }
            return DeviceUpdate(state: state, action: control)
        }
    }

    @MainActor
    private final class SimulatedQuartzSystem: DisplaySystem {
        var phase = 0
        var mirrored = true
        let mode2D = VideoMode(resolution: Resolution(width: 1920, height: 1080, hiDPI: false), milliHertz: 60_000)
        let sbs60 = VideoMode(resolution: Resolution(width: 3840, height: 1080, hiDPI: false), milliHertz: 60_000)
        let sbs90 = VideoMode(resolution: Resolution(width: 3840, height: 1080, hiDPI: false), milliHertz: 90_000)
        var currentMode: VideoMode
        var modeChanges: [VideoMode] = []
        var mirrorChanges: [MirrorChange] = []

        init() { currentMode = mode2D }

        func read() -> MacDisplay? {
            phase += 1
            // Simulate HPD cycle: phase 1 (2D before switch), phase 2 (2D lingering),
            // phase 3 (HPD disconnect nil), phase 4+ (3840x1080 SBS enumerated at 60 Hz, 90 Hz available).
            if phase == 3 { return nil }
            let inSBS = phase >= 4 && phase < 100
            if phase == 4 && currentMode == mode2D { currentMode = sbs60 }
            let modes = inSBS ? [sbs60, sbs90] : [mode2D]
            let glasses = ScreenModes(id: inSBS ? 9 : 3, current: currentMode, modes: modes)
            let change = mirrored
                ? MirrorChange(follower: glasses.id, source: 0)
                : MirrorChange(follower: glasses.id, source: 1)
            return MacDisplay(
                name: "XREAL One",
                glasses: glasses,
                desktop: glasses,
                desktopBounds: CGSize(width: currentMode.resolution.width, height: currentMode.resolution.height),
                mirrored: mirrored,
                mirrorChange: change
            )
        }

        func setMode(_ mode: VideoMode, for target: DisplayTarget, on display: MacDisplay) throws {
            modeChanges.append(mode)
            currentMode = mode
        }

        func setMirroring(_ change: MirrorChange, on display: MacDisplay) throws {
            mirrorChanges.append(change)
            mirrored = change.enabling
        }
    }

    @Test func displayRestoresOnlyWhatItChanged() async throws {
        var state = GlassesState(mode: .anchor, modeIsLive: true, inputMode: .real3D)
        state.features[.stabilizer] = true
        let client = Recorder(state)
        var display = StereoDisplay(client: client)
        _ = try await display.enter()
        _ = try await display.enter()
        #expect(await client.writes == [.mode(.follow), .feature(.stabilizer, false), .inputMode(.fullSBS)])
        await display.restore()
        await display.restore()
        #expect(await client.writes.suffix(3) == [.inputMode(.real3D), .feature(.stabilizer, true), .mode(.anchor)])
        #expect(await client.writes.count == 6)

        let ready = Recorder(GlassesState(mode: .follow, modeIsLive: true, inputMode: .fullSBS,
                                          features: [.stabilizer: false]))
        display = StereoDisplay(client: ready)
        _ = try await display.enter()
        await display.restore()
        #expect(await ready.writes.isEmpty)
    }

    @Test func unverifiedModeAndSideEffectStabilizerAreForcedCleanly() async throws {
        // Stale remembered `.follow` (modeIsLive == false) and unknown stabilizer (nil) must still be forced,
        // without inventing bogus undo writes on exit.
        let stale = Recorder(GlassesState(mode: .follow, modeIsLive: false, inputMode: .fullSBS))
        var display = StereoDisplay(client: stale)
        _ = try await display.enter()
        #expect(await stale.writes == [.mode(.follow), .feature(.stabilizer, false)])
        await display.restore()
        #expect(await stale.writes.count == 2)

        // Switching to Follow or Full SBS that turns stabilizer back on is caught and disabled;
        // stereo: false enforces head-lock without Full SBS.
        let sideEffects = Recorder(
            GlassesState(mode: .anchor, modeIsLive: true, inputMode: .normal, features: [.stabilizer: false]),
            enableStabilizerOnFollow: true,
            enableStabilizerOnSBS: true
        )
        var sbsDisplay = StereoDisplay(client: sideEffects)
        _ = try await sbsDisplay.enter(stereo: true)
        #expect(await sideEffects.state.features[.stabilizer] == false)
        #expect(await sideEffects.writes == [
            .mode(.follow), .feature(.stabilizer, false), .inputMode(.fullSBS), .feature(.stabilizer, false)
        ])
        await sbsDisplay.restore()
        #expect(await sideEffects.writes.suffix(2) == [.inputMode(.normal), .mode(.anchor)])

        let mono = Recorder(GlassesState(mode: .anchor, modeIsLive: true, inputMode: .normal,
                                         features: [.stabilizer: true]))
        var monoDisplay = StereoDisplay(client: mono)
        _ = try await monoDisplay.enter(stereo: false)
        #expect(await mono.writes == [.mode(.follow), .feature(.stabilizer, false)])
        await monoDisplay.restore()
        #expect(await mono.writes.suffix(2) == [.feature(.stabilizer, true), .mode(.anchor)])
    }

    @MainActor
    @Test func quartzWaitsForSbsHotplugUnmirrorsAndPromotesRefreshRate() async throws {
        let quartz = SimulatedQuartzSystem()
        let hwState = GlassesState(name: "XREAL One", firmware: "2.1.0", mode: .follow, modeIsLive: true,
                                   inputMode: .normal, screenSize: 95, distance: 40,
                                   features: [.stabilizer: false])
        let client = Recorder(hwState)
        var display = StereoDisplay(client: client, displaySystem: { quartz }, pollIntervalNs: 500_000)
        let info = try await display.enter(stereo: true)
        #expect(info.name == "XREAL One")
        #expect(info.screenSize == 95)
        #expect(info.distance == 40)
        #expect(info.width == 3840 && info.height == 1080)
        #expect(info.refreshHz == 90.0)
        #expect(!quartz.mirrored)
        #expect(quartz.modeChanges == [quartz.sbs90])

        // Simulate returning to 2D on hardware restore (with re-enumerated display ID 9 -> 3).
        quartz.phase = 100
        quartz.currentMode = quartz.mode2D
        await display.restore()
        #expect(quartz.mirrored)
    }

    @Test func failedSwitchRollsBack() async {
        let client = Recorder(GlassesState(mode: .anchor, inputMode: .normal), failure: .inputMode(.fullSBS))
        var display = StereoDisplay(client: client)
        await #expect(throws: DeviceError.timeout) { _ = try await display.enter() }
        #expect(await client.state.mode == .anchor)
        #expect(await client.writes.suffix(2) == [.inputMode(.normal), .mode(.anchor)])
    }

    @Test func sensorClockStripsUsbBurstDelaysAndResetsOnBackwardJumps() {
        var clock = SensorClock()
        let baseDevice: UInt64 = 10_000_000_000
        let baseHost: UInt64 = 50_000_000_000

        // Establish baseline with ~1 ms minimum transport delay.
        clock.observeBatch(newestSampleNs: baseDevice, receivedAtHostNs: baseHost + 1_000_000)
        clock.observeBatch(newestSampleNs: baseDevice + 4_000_000, receivedAtHostNs: baseHost + 5_000_000)

        // Next 8 samples sit in USB-NCM / TCP for an extra 7 ms burst delay.
        let delayedSample = baseDevice + 12_000_000
        clock.observeBatch(newestSampleNs: delayedSample, receivedAtHostNs: baseHost + 20_000_000)
        let mappedMs = clock.hostTimeMs(for: delayedSample)
        let expectedMs = Double(baseHost + 13_000_000) / 1e6
        #expect(abs(mappedMs - expectedMs) < 0.05)

        // Sub-second backward clock restart (e.g. 200 ms back) re-anchors immediately.
        let restartedDevice = delayedSample - 200_000_000
        let restartedHost = baseHost + 25_000_000
        clock.observeBatch(newestSampleNs: restartedDevice, receivedAtHostNs: restartedHost)
        #expect(abs(clock.hostTimeMs(for: restartedDevice) - Double(restartedHost) / 1e6) < 0.05)

        // +1% (+10,000 ppm) MEMS oscillator rate tolerance over 8 seconds + 400 ms transient TCP stall:
        // affine clock filter must track true host time within < 1 ms instead of drifting 80 ms.
        var driftedClock = SensorClock()
        let dStart: UInt64 = 1_000_000_000
        let hStart: UInt64 = 20_000_000_000
        for step in 0...2_000 {
            let dElapsedNs = UInt64(step) * 4_000_000 // 4 ms device ticks
            let trueHostNs = hStart + UInt64((Double(dElapsedNs) * 1.01).rounded())
            let stallNs: UInt64 = (step == 1_500) ? 400_000_000 : ((step % 5 == 0) ? 500_000 : 3_000_000)
            driftedClock.observeBatch(newestSampleNs: dStart + dElapsedNs, receivedAtHostNs: trueHostNs + stallNs)
        }
        let finalDevice = dStart + 8_000_000_000
        let finalTrueHostMs = Double(hStart) / 1e6 + 8_080.0 + 0.5
        #expect(abs(driftedClock.hostTimeMs(for: finalDevice) - finalTrueHostMs) < 1.2)
    }

    @Test func estimatorSuppressesRestNoiseTracksRampsAndResistsCentripetalTilt() {
        var tracker = HeadTracker()
        var now: UInt64 = 1_000_000

        // Stationary noisy samples: acceleration stays gated near zero and velocity noise is halved.
        for i in 0..<40 {
            now += 1_000_000
            let noise = (i.isMultiple(of: 2) ? 1.0 : -1.0) * 0.012
            tracker.update(timeNs: now, gyro: [0, -noise, 0], acceleration: [0, -9.80665, 0])
        }
        #expect(simd_length(tracker.angularVelocity) < 0.002)
        #expect(simd_length(tracker.angularAcceleration) < 0.005)

        // Constant angular acceleration ramp around +Y: 20 rad/s^2 for 40 ms (0 -> 0.8 rad/s).
        for step in 1...40 {
            now += 1_000_000
            let w = 20.0 * Double(step) * 0.001
            tracker.update(timeNs: now, gyro: [0, -w, 0], acceleration: [0, -9.80665, 0])
        }
        #expect(abs(tracker.angularVelocity.y - 0.8) < 0.04)
        #expect(abs(tracker.angularAcceleration.y - 20.0) < 2.5)

        // Fast 240 deg/s yaw turn for 0.35 s with 1.6 m/s^2 lateral centripetal acceleration:
        // horizon tilt must stay under 0.25 degrees.
        var turnTracker = HeadTracker()
        turnTracker.update(timeNs: 1_000_000, gyro: .zero, acceleration: [0, -9.80665, 0])
        let yawRate = 240.0 * .pi / 180.0
        var truth = level
        var t: UInt64 = 1_000_000
        for _ in 0..<350 {
            t += 1_000_000
            truth = truth * simd_quatd(angle: yawRate * 0.001, axis: [0, 1, 0])
            let up = truth.inverse.act([0, 9.80665, 0])
            let bodyAccel = SIMD3<Double>(up.x + 1.6, -up.y, -(up.z - 0.8))
            turnTracker.update(timeNs: t, gyro: [0, -yawRate, 0], acceleration: bodyAccel)
        }
        let forward = turnTracker.rotation.act([0, 0, -1])
        #expect(abs(forward.y) < 0.005)

        // Sub-second backward clock jump (300 ms) must not freeze subsequent updates.
        let beforeJump = turnTracker.rotation
        let rejectedJump = turnTracker.update(timeNs: t - 300_000_000, gyro: [0, -1.0, 0], acceleration: [0, -9.80665, 0])
        let acceptedNext = turnTracker.update(timeNs: t - 299_000_000, gyro: [0, -2.0, 0], acceleration: [0, -9.80665, 0])
        #expect(!rejectedJump && acceptedNext)
        #expect(angle(turnTracker.rotation, beforeJump) > 0.05)

        // TrackingState emits at ~250 Hz by hardware sample time without modulo remainder skips.
        var streamState = TrackingState()
        var emitted: [PoseSnapshot] = []
        // Simulate 6-sample TCP bursts (which used to emit every 12 samples instead of 4/8).
        for chunk in 0..<4 {
            let batch = (0..<6).map { i in
                IMUSample(timeNs: UInt64((chunk * 6 + i + 1) * 1_000_000), gyro: [0, -0.5, 0], acceleration: [0, -9.8, 0])
            }
            if let snap = streamState.ingest(samples: batch, receivedAtNs: UInt64((chunk + 1) * 6_000_000 + 500_000)) {
                emitted.append(snap)
            }
        }
        #expect(emitted.count == 4)
        #expect(emitted.allSatisfy { $0.epoch == 1 })
        let nextEpoch = streamState.recenter()
        #expect(nextEpoch == 2)
    }

    @Test func writerCoalescesPosesStaysUnderPipeBufAndNeverBlocksOnFullPipe() throws {
        let sample = PoseSnapshot(epoch: 2, sequence: 99, sampleTimeMs: 1234.567,
                                  rotation: [0, 0, 0, 1], angularVelocity: [0.1, -0.2, 0.3],
                                  angularAcceleration: [1.5, -2.5, 0.0])
        let encoded = sample.encodedFrame(sentTimeMs: 1235.0)
        #expect(encoded.count < Int(PIPE_BUF))
        let decodePipe = Pipe()
        decodePipe.fileHandleForWriting.write(encoded)
        try decodePipe.fileHandleForWriting.close()
        let decoded = try #require(NativeMessage.read(from: decodePipe.fileHandleForReading))
        #expect(decoded["type"] as? String == "pose")
        #expect(decoded["seq"] as? Int == 99)
        #expect((decoded["q"] as? [Double])?.count == 4)
        #expect((decoded["a"] as? [Double])?.count == 3)

        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFL, O_NONBLOCK)
        // Fill the OS pipe buffer completely so POLLOUT is false.
        let chunk = Data(repeating: 0x41, count: 4096)
        while Darwin.write(pipe.fileHandleForWriting.fileDescriptor, (chunk as NSData).bytes, chunk.count) > 0 {}

        let writer = MessageWriter(descriptor: pipe.fileHandleForWriting.fileDescriptor)
        let start = DispatchTime.now().uptimeNanoseconds
        for seq in 1...50 {
            var p = sample
            p.sequence = UInt64(seq)
            writer.sendPose(p)
        }
        writer.flushForTesting()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        #expect(elapsedMs < 150)
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
    }
}
