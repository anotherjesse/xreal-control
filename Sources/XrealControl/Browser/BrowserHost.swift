import CoreGraphics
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

        var display = StereoDisplay(
            client: USBClient(),
            displaySystem: { QuartzDisplays(finish: { CGCompleteDisplayConfiguration($0, .forAppOnly) }) }
        )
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
                let stereo = (message["stereo"] as? Bool) ?? true
                do {
                    let info = try await entering ? display.enter(stereo: stereo) : display.info()
                    let epoch = state.withLock { $0.epoch }
                    var payload: [String: Any] = [
                        "type": entering ? "entered" : "hello",
                        "ok": true,
                        "name": info.name,
                        "e": epoch,
                    ]
                    if !info.firmware.isEmpty { payload["firmware"] = info.firmware }
                    if let screenSize = info.screenSize { payload["screenSize"] = screenSize }
                    if let distance = info.distance { payload["distance"] = distance }
                    if let hz = info.refreshHz { payload["hz"] = hz }
                    if let width = info.width, let height = info.height {
                        payload["displayWidth"] = width
                        payload["displayHeight"] = height
                    }
                    reply(payload)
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
        output.flush()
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
        // Pure Swift Double interpolation uses stdlib Ryu formatting (always ASCII '.',
        // locale-independent, and free of Objective-C String(format:) allocations).
        func r(_ v: Double, scale: Double) -> Double {
            guard v.isFinite, abs(v) >= 0.5 / scale else { return 0 }
            return (v * scale).rounded() / scale
        }
        var json = String()
        json.reserveCapacity(240)
        json.append("{\"type\":\"pose\",\"e\":\(epoch),\"seq\":\(sequence),\"t\":\(r(sampleTimeMs, scale: 1_000)),\"s\":\(r(sentTimeMs, scale: 1_000)),")
        json.append("\"q\":[\(r(rotation.x, scale: 10_000_000)),\(r(rotation.y, scale: 10_000_000)),\(r(rotation.z, scale: 10_000_000)),\(r(rotation.w, scale: 10_000_000))],")
        json.append("\"w\":[\(r(angularVelocity.x, scale: 100_000)),\(r(angularVelocity.y, scale: 100_000)),\(r(angularVelocity.z, scale: 100_000))],")
        json.append("\"a\":[\(r(angularAcceleration.x, scale: 10_000)),\(r(angularAcceleration.y, scale: 10_000)),\(r(angularAcceleration.z, scale: 10_000))]}")
        return NativeMessage.frame(Data(json.utf8))
    }
}

struct DisplayInfo: Sendable, Equatable {
    var name: String
    var firmware: String = ""
    var screenSize: Int?
    var distance: Int?
    var refreshHz: Double?
    var width: Int?
    var height: Int?
}

/// Puts the glasses into head-locked Follow mode (and Full SBS when stereo is
/// requested), un-mirrors and promotes the macOS display to its highest safe
/// refresh rate via `.forAppOnly` Quartz configuration, and later restores
/// only the settings it changed.
struct StereoDisplay {
    private enum SavedMirrorRole: Equatable {
        case glassesFollowed(source: CGDirectDisplayID)
        case otherFollowedGlasses(follower: CGDirectDisplayID)

        func matches(_ plan: MirrorChange, glassesID: CGDirectDisplayID) -> Bool {
            guard plan.enabling else { return false }
            return switch self {
            case let .glassesFollowed(source):
                plan.follower == glassesID && plan.source == source
            case let .otherFollowedGlasses(follower):
                plan.follower == follower && plan.source == glassesID
            }
        }
    }

    let client: any GlassesClient
    private let makeDisplaySystem: (@MainActor @Sendable () -> (any DisplaySystem)?)?
    private let pollIntervalNs: UInt64
    private var active = false
    private var undo: [Control] = []
    private var restoreMirror: SavedMirrorRole?
    private var restoreVideoMode: VideoMode?
    private var switchedToSBS = false

    init(client: any GlassesClient,
         displaySystem: (@MainActor @Sendable () -> (any DisplaySystem)?)? = nil,
         pollIntervalNs: UInt64 = 100_000_000) {
        self.client = client
        self.makeDisplaySystem = displaySystem
        self.pollIntervalNs = pollIntervalNs
    }

    func name() async throws -> String {
        try await info().name
    }

    func info() async throws -> DisplayInfo {
        let state = try await client.perform(.refresh, previous: GlassesState()).state
        let mac = await readQuartzSnapshot()
        return Self.makeInfo(state: state, mac: mac)
    }

    @discardableResult
    mutating func enter(stereo: Bool = true) async throws -> DisplayInfo {
        guard !active else { return try await info() }
        let hadQuartzDisplay = await readQuartzSnapshot() != nil
        let before = try await client.perform(.refresh, previous: GlassesState()).state
        var current = before
        active = true
        switchedToSBS = false
        do {
            // Force Follow whenever mode isn't live-confirmed as Follow (e.g. older firmware
            // without spatialMode readback, or stale DeviceMemory after a frame-button press).
            if current.mode != .follow || !current.modeIsLive {
                let undoMode: Control? = if let mode = before.mode, mode != .follow { .mode(mode) } else { nil }
                do {
                    current = try await change(.mode(.follow), previous: current, undo: undoMode)
                } catch DeviceError.unsupported where before.mode == nil {
                    // Firmware without spatial mode commands is already head-locked.
                }
            }

            // Disable Smooth Follow / stabilizer if enabled or unreadable, checking the
            // state returned *after* switching to Follow because mode changes can alter it.
            if current.features[.stabilizer] != false {
                let undoStabilizer: Control? = before.features[.stabilizer] == true ? .feature(.stabilizer, true) : nil
                do {
                    current = try await change(.feature(.stabilizer, false), previous: current, undo: undoStabilizer)
                } catch DeviceError.unsupported where before.features[.stabilizer] == nil {
                    // Older firmware without stabilizer support.
                }
            }

            if stereo, current.inputMode != .fullSBS {
                current = try await change(.inputMode(.fullSBS), previous: current,
                                           undo: .inputMode(before.inputMode ?? .normal))
                switchedToSBS = true
                // Re-verify stabilizer in case entering Full SBS re-enabled it on firmware.
                if current.features[.stabilizer] == true {
                    current = (try? await client.perform(.set(.feature(.stabilizer, false)), previous: current).state) ?? current
                }
            }
        } catch {
            await restore()
            throw error
        }

        let mac = await configureQuartzForSession(stereo: stereo, waitForDisplay: hadQuartzDisplay || switchedToSBS)
        return Self.makeInfo(state: current, mac: mac)
    }

    mutating func restore() async {
        let neededNormalReload = switchedToSBS && (restoreMirror != nil || restoreVideoMode != nil)
        while let control = undo.popLast() {
            _ = try? await client.perform(.set(control), previous: GlassesState())
        }
        await restoreQuartzAfterSession(waitForReconnect: neededNormalReload)
        restoreMirror = nil
        restoreVideoMode = nil
        switchedToSBS = false
        active = false
    }

    private mutating func change(_ control: Control, previous: GlassesState, undo previousControl: Control?) async throws -> GlassesState {
        // Recorded first: a write that times out may still have taken effect.
        if let previousControl { undo.append(previousControl) }
        return try await client.perform(.set(control), previous: previous).state
    }

    private static func makeInfo(state: GlassesState, mac: MacDisplay?) -> DisplayInfo {
        let hz = mac.flatMap { $0.glasses.current.milliHertz > 0 ? Double($0.glasses.current.milliHertz) / 1000.0 : nil }
        return DisplayInfo(
            name: state.name,
            firmware: state.firmware,
            screenSize: state.screenSize,
            distance: state.distance,
            refreshHz: hz,
            width: mac?.glasses.current.resolution.width,
            height: mac?.glasses.current.resolution.height
        )
    }

    private static func isWide(_ resolution: Resolution) -> Bool {
        Double(resolution.width) / Double(max(1, resolution.height)) > 2.5
    }

    private static func hasWideMode(_ display: MacDisplay) -> Bool {
        isWide(display.glasses.current.resolution) || display.glasses.modes.contains { isWide($0.resolution) }
    }

    private func readQuartzSnapshot() async -> MacDisplay? {
        guard let makeDisplaySystem else { return nil }
        return await MainActor.run { makeDisplaySystem()?.read() }
    }

    private mutating func configureQuartzForSession(stereo: Bool, waitForDisplay: Bool) async -> MacDisplay? {
        guard let makeDisplaySystem else { return nil }
        var current = await MainActor.run { makeDisplaySystem()?.read() }
        if current == nil && !waitForDisplay { return nil }

        // Wait for Full SBS EDID re-enumeration (~0.5–2 s HPD cycle on real hardware)
        // with two consecutive consistent wide snapshots before touching modes.
        if stereo {
            var steady = 0
            for _ in 0..<45 {
                if let snap = current, Self.hasWideMode(snap) {
                    steady += 1
                    if steady >= 2 { break }
                } else {
                    steady = 0
                }
                try? await Task.sleep(nanoseconds: pollIntervalNs)
                current = await MainActor.run { makeDisplaySystem()?.read() }
            }
        }

        guard current != nil else { return nil }

        // Un-mirror so Chrome places fullscreen directly onto the glasses at native timing.
        let unmirroredResult: (MacDisplay?, SavedMirrorRole?) = await MainActor.run {
            guard let system = makeDisplaySystem(), let latest = system.read() else { return (nil, nil) }
            guard latest.mirrored, let unmirror = latest.mirrorChange, !unmirror.enabling else {
                return (latest, nil)
            }
            guard (try? system.setMirroring(unmirror, on: latest)) != nil else { return (latest, nil) }
            let after = system.read()
            let role: SavedMirrorRole? = if let after, let inverse = after.mirrorChange, inverse.enabling {
                inverse.follower == after.glasses.id
                    ? .glassesFollowed(source: inverse.source)
                    : .otherFollowedGlasses(follower: inverse.follower)
            } else {
                nil
            }
            return (after, role)
        }
        if let undoMirror = unmirroredResult.1 {
            restoreMirror = undoMirror
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }

        // Select the native wide SBS mode (or current mono resolution) at its highest safe refresh rate.
        let modeResult: (MacDisplay?, VideoMode?) = await MainActor.run {
            guard let system = makeDisplaySystem(), let latest = system.read() else { return (nil, nil) }
            let modes = latest.glasses.modes
            let candidates: [VideoMode]
            if stereo {
                let wideNonHiDPI = modes.filter { Self.isWide($0.resolution) && !$0.resolution.hiDPI }
                let wideAll = wideNonHiDPI.isEmpty ? modes.filter { Self.isWide($0.resolution) } : wideNonHiDPI
                candidates = wideAll.sorted {
                    let areaA = $0.resolution.width * $0.resolution.height
                    let areaB = $1.resolution.width * $1.resolution.height
                    if areaA != areaB { return areaA > areaB }
                    return $0.milliHertz > $1.milliHertz
                }
            } else {
                let targetRes = latest.glasses.current.resolution
                candidates = modes.filter { $0.resolution == targetRes }.sorted { $0.milliHertz > $1.milliHertz }
            }
            guard let best = candidates.first, best != latest.glasses.current else {
                return (latest, nil)
            }
            let previous = latest.glasses.current
            guard (try? system.setMode(best, for: .glasses, on: latest)) != nil else {
                return (latest, nil)
            }
            return (system.read() ?? latest, previous)
        }
        if let previousMode = modeResult.1 {
            restoreVideoMode = previousMode
        }
        return modeResult.0
    }

    private func restoreQuartzAfterSession(waitForReconnect: Bool) async {
        guard let makeDisplaySystem, restoreMirror != nil || restoreVideoMode != nil else { return }
        if waitForReconnect {
            for _ in 0..<30 {
                let snap = await MainActor.run { makeDisplaySystem()?.read() }
                if let snap, !Self.isWide(snap.glasses.current.resolution) { break }
                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }
        }
        let savedMode = restoreVideoMode
        let savedMirror = restoreMirror
        await MainActor.run {
            guard let system = makeDisplaySystem() else { return }
            if let savedMode, let latest = system.read(),
               latest.glasses.modes.contains(savedMode), latest.glasses.current != savedMode {
                try? system.setMode(savedMode, for: .glasses, on: latest)
            }
            if let savedMirror, let latest = system.read(),
               !latest.mirrored, let plan = latest.mirrorChange,
               savedMirror.matches(plan, glassesID: latest.glasses.id) {
                try? system.setMirroring(plan, on: latest)
            }
        }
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

    /// Waits for currently queued writes to finish.
    func flush() {
        queue.sync {}
    }

    func flushForTesting() {
        flush()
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
