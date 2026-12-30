import Darwin
import Foundation
import os
import simd

/// Chrome native messaging host for the WebXR extension. Chrome starts one
/// process per immersive session and passes the extension's origin.
package enum BrowserHost {
    package static func handles(_ arguments: [String]) -> Bool {
        arguments.first?.hasPrefix("chrome-extension://") == true
    }

    package static func run() async -> Int32 {
        // Chrome may close the pipe before the display has been restored.
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "XREAL WebXR head tracking"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let output = MessageWriter()
        let state = OSAllocatedUnfairLock(initialState: TrackingState())
        let reader = Thread { stream(state, to: output) }
        reader.qualityOfService = .userInteractive
        reader.start()

        // Read stdin on its own thread so recenter bypasses async display work
        // and blocking reads never tie up Swift's cooperative thread pool.
        let commands = AsyncStream<[String: Any]> { continuation in
            let input = Thread {
                while let message = NativeMessage.read(from: .standardInput) {
                    if message["type"] as? String == "recenter" {
                        let reqId = message["id"] as? Int
                        let epoch = state.withLock { $0.recenter() }
                        var reply: [String: Any] = ["type": "recentered", "e": epoch]
                        if let reqId { reply["id"] = reqId }
                        output.send(reply)
                        continue
                    }
                    continuation.yield(message)
                }
                continuation.finish()
            }
            input.qualityOfService = .userInteractive
            input.start()
        }

        var display = StereoDisplay(client: USBClient())
        for await message in commands {
            let reqId = message["id"] as? Int
            func reply(_ body: [String: Any]) {
                var packet = body
                if let reqId { packet["id"] = reqId }
                output.send(packet)
            }

            switch message["type"] as? String {
            case "hello", "enter":
                let entering = message["type"] as? String == "enter"
                do {
                    let name = try await entering ? display.enter() : display.name()
                    let epoch = state.withLock { $0.epoch }
                    reply(["type": entering ? "entered" : "hello", "ok": true, "name": name, "e": epoch])
                } catch {
                    reply(["type": entering ? "entered" : "hello", "ok": false,
                           "error": explain(error, usbConnected: TCPChannel.product().connection != nil)])
                }
                if !entering { await refreshPanel() }
            case "exit":
                await display.restore()
                reply(["type": "exited"])
                await refreshPanel()
            default: break
            }
        }
        await display.restore()
        await refreshPanel()
        return 0
    }

    /// This process has its own Local Network permission, separate from the
    /// browser's. macOS reports a blocked connection as an unreachable host.
    static func explain(_ error: any Error, usbConnected: Bool) -> String {
        switch error as? DeviceError {
        case .networkPermission,
             .offline where usbConnected:
            "The glasses are plugged in, but macOS is blocking the connection. Allow XREAL WebXR in System Settings › Privacy & Security › Local Network, then try again."
        default: error.localizedDescription
        }
    }

    @MainActor private static func refreshPanel() { DesktopBridge.post(.refresh) }

    /// Minimum hardware-clock interval between emitted poses (~250 Hz on a 1 kHz IMU).
    fileprivate static let minEmitIntervalNs: UInt64 = 3_800_000

    private static func stream(_ state: OSAllocatedUnfairLock<TrackingState>, to output: MessageWriter) {
        while true {
            state.withLock { $0.resetStream() }
            IMUStream.read { samples, receivedAtNs in
                let snapshot = state.withLock { $0.ingest(samples: samples, receivedAtNs: receivedAtNs) }
                if let snapshot { output.sendPose(snapshot) }
            }
            output.clearPendingPose()
            output.send(["type": "lost"])
            Thread.sleep(forTimeInterval: 1)
        }
    }
}

struct TrackingState: Sendable {
    var tracker = HeadTracker()
    var clock = SensorClock()
    var lastEmittedSampleNs: UInt64?
    var epoch: UInt64 = 1
    var sequence: UInt64 = 0

    mutating func resetStream() {
        clock.reset()
        lastEmittedSampleNs = nil
    }

    mutating func recenter() -> UInt64 {
        tracker.recenter()
        epoch &+= 1
        return epoch
    }

    mutating func ingest(samples: [IMUSample], receivedAtNs: UInt64) -> PoseSnapshot? {
        var newestAcceptedNs: UInt64?
        for sample in samples {
            if tracker.update(timeNs: sample.timeNs, gyro: sample.gyro, acceleration: sample.acceleration) {
                newestAcceptedNs = sample.timeNs
            }
        }
        guard let sampleNs = newestAcceptedNs else { return nil }
        clock.observeBatch(newestSampleNs: sampleNs, receivedAtHostNs: receivedAtNs)

        if let previousEmit = lastEmittedSampleNs {
            if sampleNs < previousEmit {
                lastEmittedSampleNs = nil
            } else if sampleNs - previousEmit < BrowserHost.minEmitIntervalNs {
                return nil
            }
        }
        lastEmittedSampleNs = sampleNs
        sequence &+= 1
        return PoseSnapshot(
            epoch: epoch,
            sequence: sequence,
            sampleTimeMs: clock.hostTimeMs(for: sampleNs),
            rotation: tracker.rotation.vector,
            angularVelocity: tracker.angularVelocity,
            angularAcceleration: tracker.angularAcceleration
        )
    }
}

struct PoseSnapshot: Sendable, Equatable {
    var epoch: UInt64
    var sequence: UInt64
    var sampleTimeMs: Double
    var rotation: SIMD4<Double>
    var angularVelocity: SIMD3<Double>
    var angularAcceleration: SIMD3<Double>

    func encodedFrame(sentTimeMs: Double) -> Data {
        func f(_ v: Double, decimals: Int) -> String {
            v.isFinite ? String(format: "%.*f", decimals, v) : "0"
        }
        let json = """
        {"type":"pose","e":\(epoch),"seq":\(sequence),"t":\(f(sampleTimeMs, decimals: 3)),"s":\(f(sentTimeMs, decimals: 3)),"q":[\(f(rotation.x, decimals: 7)),\(f(rotation.y, decimals: 7)),\(f(rotation.z, decimals: 7)),\(f(rotation.w, decimals: 7))],"w":[\(f(angularVelocity.x, decimals: 5)),\(f(angularVelocity.y, decimals: 5)),\(f(angularVelocity.z, decimals: 5))],"a":[\(f(angularAcceleration.x, decimals: 4)),\(f(angularAcceleration.y, decimals: 4)),\(f(angularAcceleration.z, decimals: 4))]}
        """
        return NativeMessage.frame(Data(json.utf8))
    }
}

/// Puts the glasses into head-locked Full SBS and later undoes only the
/// settings it changed. The page does the head tracking, so Anchor and the
/// stabilizer would otherwise compensate for the same movement twice.
struct StereoDisplay {
    let client: any GlassesClient
    private var undo: [Control] = []

    init(client: any GlassesClient) { self.client = client }

    func name() async throws -> String {
        try await client.perform(.refresh, previous: GlassesState()).state.name
    }

    mutating func enter() async throws -> String {
        guard undo.isEmpty else { return try await name() }
        let before = try await client.perform(.refresh, previous: GlassesState()).state
        do {
            if let mode = before.mode, mode != .follow { try await change(.mode(.follow), undo: .mode(mode)) }
            if before.features[.stabilizer] == true {
                try await change(.feature(.stabilizer, false), undo: .feature(.stabilizer, true))
            }
            if before.inputMode != .fullSBS {
                try await change(.inputMode(.fullSBS), undo: .inputMode(before.inputMode ?? .normal))
            }
        } catch {
            await restore()
            throw error
        }
        return before.name
    }

    mutating func restore() async {
        while let control = undo.popLast() {
            _ = try? await client.perform(.set(control), previous: GlassesState())
        }
    }

    private mutating func change(_ control: Control, undo previous: Control) async throws {
        // Recorded first: a write that times out may still have taken effect.
        undo.append(previous)
        _ = try await client.perform(.set(control), previous: GlassesState())
    }
}

/// Native messaging framing: a 32-bit little-endian length, then JSON.
enum NativeMessage {
    static func frame(_ body: Data) -> Data {
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { Data($0) } + body
    }

    static func encode(_ message: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        return frame(body)
    }

    /// Returns nil once the browser closes the pipe.
    static func read(from file: FileHandle) -> [String: Any]? {
        while true {
            guard let header = exactly(4, from: file) else { return nil }
            let length = header.reversed().reduce(0) { $0 << 8 | Int($1) }
            guard length <= 1_048_576, let body = exactly(length, from: file) else { return nil }
            if let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] { return message }
        }
    }

    private static func exactly(_ count: Int, from file: FileHandle) -> Data? {
        var data = Data()
        while data.count < count {
            guard let more = try? file.read(upToCount: count - data.count), !more.isEmpty else { return nil }
            data.append(more)
        }
        return data
    }
}

/// Coalesces transient pose updates into a single latest-pose slot on a
/// dedicated writer queue so slow browser reads never stall the 1 kHz IMU loop,
/// while control replies are delivered reliably in order.
final class MessageWriter: Sendable {
    private struct BufferState {
        var controlQueue: [Data] = []
        var latestPose: PoseSnapshot?
        var draining = false
    }

    private let descriptor: Int32
    private let state = OSAllocatedUnfairLock(initialState: BufferState())
    private let queue = DispatchQueue(label: "XREAL.webxr.writer", qos: .userInteractive)

    init(descriptor: Int32 = STDOUT_FILENO) {
        self.descriptor = descriptor
    }

    func send(_ message: [String: Any]) {
        guard let data = NativeMessage.encode(message) else { return }
        let shouldSchedule = state.withLock { state in
            state.controlQueue.append(data)
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if shouldSchedule { queue.async { self.drain() } }
    }

    func sendPose(_ pose: PoseSnapshot) {
        let shouldSchedule = state.withLock { state in
            state.latestPose = pose
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if shouldSchedule { queue.async { self.drain() } }
    }

    func clearPendingPose() {
        state.withLock { $0.latestPose = nil }
    }

    /// Waits for currently queued writes to finish (for deterministic tests).
    func flushForTesting() {
        queue.sync {}
    }

    private func drain() {
        while true {
            let (controls, pose) = state.withLock { state -> ([Data], PoseSnapshot?) in
                if state.controlQueue.isEmpty && state.latestPose == nil {
                    state.draining = false
                    return ([], nil)
                }
                let controls = state.controlQueue
                state.controlQueue.removeAll(keepingCapacity: true)
                let pose = state.latestPose
                state.latestPose = nil
                return (controls, pose)
            }
            if controls.isEmpty && pose == nil { return }

            for packet in controls {
                writeReliably(packet)
            }
            if let pose {
                var pfd = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, 2) > 0, pfd.revents & Int16(POLLOUT) != 0 {
                    let sentMs = Double(DispatchTime.now().uptimeNanoseconds) / 1e6
                    let packet = pose.encodedFrame(sentTimeMs: sentMs)
                    writeReliably(packet)
                }
            }
        }
    }

    private func writeReliably(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else if written < 0 && errno == EAGAIN {
                    var pfd = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    guard poll(&pfd, 1, 50) > 0 else { return }
                } else {
                    return
                }
            }
        }
    }
}
