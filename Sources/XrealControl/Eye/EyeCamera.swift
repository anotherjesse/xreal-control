import Darwin
import Foundation

struct EyeCamera {
    var openVideo: () throws -> TCPChannel = { try .glasses(port: 52995, timeoutMS: 5_000) }
    var openControl: () throws -> TCPChannel = { try .glasses(timeoutMS: 10_000) }
    var lock = EyeLock()

    /// Deliver packets until the handler returns false. Every start is paired
    /// with a stop, including when receiving or saving the video fails.
    func capture(_ handler: (EyePacket) throws -> Bool) throws {
        try lock.hold(capture: true) { try run(handler) }
    }

    private func run(_ handler: (EyePacket) throws -> Bool) throws {
        let video = try openVideo()
        let control = try openControl()
        let received = Result {
            guard try control.exchange(.startEye) == .empty else { throw DeviceError.invalidReply }
            while true {
                let message = try video.nextMessage(limit: 8 << 20)
                guard try handler(EyePacket(command: message.command, payload: message.payload)) else { return }
            }
        }
        // A rejected start never ran. After a timeout it might have.
        if case .failure(DeviceError.rejected) = received { return try received.get() }
        if case .failure(DeviceError.unsupported) = received { return try received.get() }
        let stopped = Result { _ = try control.exchange(.stopEye) }
        try received.get()
        if case .failure = stopped {
            FileHandle.standardError.write(Data("xreal: The glasses didn’t confirm that the Eye camera stopped. If controls stop responding, reconnect the cable.\n".utf8))
        }
    }
}

/// Lets Control-C finish the file and stop the camera before exiting.
final class Interruption: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var sources: [DispatchSourceSignal] = []

    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }

    func watch() {
        signal(SIGPIPE, SIG_IGN)
        sources = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.set() }
            source.resume()
            return source
        }
    }
}
