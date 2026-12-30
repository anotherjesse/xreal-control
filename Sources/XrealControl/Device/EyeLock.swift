import Darwin
import Foundation

/// Keeps setting changes and Eye captures apart, across the app and the CLI.
/// The glasses stopped answering for a while when the two overlapped on 2.1.0.
/// macOS releases the lock if a process exits without cleaning up.
struct EyeLock {
    var path = FileManager.default.temporaryDirectory.appendingPathComponent("local.xreal.control.eye.lock").path

    /// Captures are exclusive. Any number of setting changes may share.
    func hold<T>(capture: Bool, _ body: () throws -> T) throws -> T {
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        // A missing temporary folder shouldn't disable the controls.
        guard descriptor >= 0 else { return try body() }
        defer { close(descriptor) }
        var attempts = 0
        while flock(descriptor, (capture ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            // Let a change in progress finish. Don't wait out a recording.
            guard capture, attempts < 20 else { throw DeviceError.eyeBusy }
            attempts += 1
            usleep(100_000)
        }
        return try body()
    }
}
