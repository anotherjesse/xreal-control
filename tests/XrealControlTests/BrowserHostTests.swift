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
        init(_ state: GlassesState, failure: Control? = nil) { self.state = state; self.failure = failure }
        func perform(_ command: DeviceCommand, previous: GlassesState) async throws -> DeviceUpdate {
            guard case let .set(control) = command else { return DeviceUpdate(state: state) }
            writes.append(control)
            if control == failure { throw DeviceError.timeout }
            state.record(control)
            return DeviceUpdate(state: state, action: control)
        }
    }

    @Test func displayRestoresOnlyWhatItChanged() async throws {
        var state = GlassesState(mode: .anchor, inputMode: .real3D)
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

        let ready = Recorder(GlassesState(mode: .follow, inputMode: .fullSBS))
        display = StereoDisplay(client: ready)
        _ = try await display.enter()
        await display.restore()
        #expect(await ready.writes.isEmpty)
    }

    @Test func failedSwitchRollsBack() async {
        let client = Recorder(GlassesState(mode: .anchor, inputMode: .normal), failure: .inputMode(.fullSBS))
        var display = StereoDisplay(client: client)
        await #expect(throws: DeviceError.timeout) { _ = try await display.enter() }
        #expect(await client.state.mode == .anchor)
        #expect(await client.writes.suffix(2) == [.inputMode(.normal), .mode(.anchor)])
    }
}
