import Foundation
import os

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
        let output = MessageWriter()
        let tracker = OSAllocatedUnfairLock(initialState: HeadTracker())
        let reader = Thread { stream(tracker, to: output) }
        reader.qualityOfService = .userInteractive
        reader.start()

        var display = StereoDisplay(client: USBClient())
        while let message = NativeMessage.read(from: .standardInput) {
            switch message["type"] as? String {
            case "hello", "enter":
                let entering = message["type"] as? String == "enter"
                do {
                    let name = try await entering ? display.enter() : display.name()
                    output.send(["type": entering ? "entered" : "hello", "ok": true, "name": name])
                } catch {
                    output.send(["type": entering ? "entered" : "hello", "ok": false,
                                 "error": explain(error, usbConnected: TCPChannel.product().connection != nil)])
                }
                await refreshPanel()
            case "exit":
                await display.restore()
                output.send(["type": "exited"])
                await refreshPanel()
            case "recenter":
                tracker.withLock { $0.recenter() }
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
        case .networkPermission, .offline where usbConnected:
            "The glasses are plugged in, but macOS is blocking the connection. Allow XREAL WebXR in System Settings › Privacy & Security › Local Network, then try again."
        default: error.localizedDescription
        }
    }

    @MainActor private static func refreshPanel() { DesktopBridge.post(.refresh) }

    private static func stream(_ tracker: OSAllocatedUnfairLock<HeadTracker>, to output: MessageWriter) {
        while true {
            var pending = 0
            IMUStream.read { samples in
                pending += samples.count
                let (rotation, velocity) = tracker.withLock { tracker in
                    for sample in samples {
                        tracker.update(timeNs: sample.timeNs, gyro: sample.gyro, acceleration: sample.acceleration)
                    }
                    return (tracker.rotation.vector, tracker.angularVelocity)
                }
                // 1000 Hz in, about 125 Hz out. The page predicts in between.
                guard pending >= 8 else { return }
                pending = 0
                output.send(["type": "pose", "t": Double(DispatchTime.now().uptimeNanoseconds) / 1e6,
                             "q": [rotation.x, rotation.y, rotation.z, rotation.w],
                             "w": [velocity.x, velocity.y, velocity.z]])
            }
            output.send(["type": "lost"])
            Thread.sleep(forTimeInterval: 1)
        }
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
    static func encode(_ message: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        return withUnsafeBytes(of: UInt32(body.count).littleEndian) { Data($0) } + body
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

private final class MessageWriter: Sendable {
    private let lock = OSAllocatedUnfairLock()

    func send(_ message: [String: Any]) {
        guard let data = NativeMessage.encode(message) else { return }
        lock.withLock { try? FileHandle.standardOutput.write(contentsOf: data) }
    }
}
