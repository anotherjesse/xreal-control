import Darwin
import Foundation

enum EyeRequest: Equatable {
    case photo(String?), record(String?, seconds: Double?), stream

    init(_ arguments: [String]) throws {
        var rest = Array(arguments.dropFirst())
        let kind = arguments.first?.lowercased()
        var seconds: Double?
        if kind == "record", let index = rest.firstIndex(of: "--seconds") {
            guard index + 1 < rest.count, let value = Double(rest[index + 1]), value >= 1, value <= 86_400 else {
                throw CLIError.usage("Use --seconds with a number from 1 to 86400.")
            }
            seconds = value
            rest.removeSubrange(index...index + 1)
        }
        guard rest.count <= 1, rest.first?.hasPrefix("-") != true, rest.first?.isEmpty != true else {
            throw CLIError.usage("Use xreal eye photo [FILE.jpg], record [FILE.mp4] [--seconds N], or stream.")
        }
        func file(_ extensions: [String]) throws -> String? {
            guard let path = rest.first else { return nil }
            guard extensions.contains((path as NSString).pathExtension.lowercased()) else {
                throw CLIError.usage("The file name must end in .\(extensions[0]).")
            }
            return path
        }
        switch kind {
        case "photo": self = .photo(try file(["jpg", "jpeg"]))
        case "record": self = .record(try file(["mp4"]), seconds: seconds)
        case "stream" where rest.isEmpty: self = .stream
        default: throw CLIError.usage("Use xreal eye photo [FILE.jpg], record [FILE.mp4] [--seconds N], or stream.")
        }
    }
}

enum EyeCommands {
    /// Frames to skip while the exposure settles after the camera starts.
    static let settlingFrames = 30

    static func run(_ request: EyeRequest, camera: EyeCamera = EyeCamera(),
                    interruption: Interruption = Interruption()) async throws -> CLIOutput {
        var sampler = EyeSampler()
        switch request {
        case let .photo(path):
            let url = try destination(path, extension: "jpg")
            interruption.watch()
            let decoder = EyeDecoder()
            var frames = 0
            var photo: Data?
            try camera.capture { packet in
                if let sample = try sampler.sample(packet), let image = try decoder.decode(sample) {
                    frames += 1
                    if frames > settlingFrames { photo = try EyeDecoder.jpeg(image) }
                }
                return photo == nil && !interruption.isSet
            }
            guard let photo else { throw CLIError.operation("No photo was taken.") }
            try photo.write(to: url, options: .withoutOverwriting)
            return CLIOutput("Saved \(url.path)", ["file": url.path])

        case let .record(path, seconds):
            let url = try destination(path, extension: "mp4")
            interruption.watch()
            let recorder = try EyeRecorder(url: url)
            FileHandle.standardError.write(Data("Recording. Press Control-C to stop.\n".utf8))
            let captured = Result {
                try camera.capture { packet in
                    if let sample = try sampler.sample(packet) { try recorder.append(sample) }
                    return !interruption.isSet && recorder.seconds < seconds ?? .infinity
                }
            }
            // Keep what was recorded if the cable came out.
            if recorder.frames > 0 { try await recorder.finish() }
            do { try captured.get() } catch {
                guard recorder.frames > 0 else { throw error }
                throw CLIError.operation("Recording ended early: \(error.localizedDescription) Saved \(url.path)")
            }
            guard recorder.frames > 0 else { throw CLIError.operation("The Eye sent no video.") }
            let length = (recorder.seconds * 10).rounded() / 10
            return CLIOutput("Saved \(url.path) (\(length) s)",
                             ["file": url.path, "seconds": recorder.seconds, "frames": recorder.frames])

        case .stream:
            guard isatty(STDOUT_FILENO) == 0 else {
                throw CLIError.usage("Pipe the stream to a player, for example xreal eye stream | ffplay -f hevc -")
            }
            interruption.watch()
            try camera.capture { packet in
                // A closed player is a normal way to end the stream.
                do { try FileHandle.standardOutput.write(contentsOf: Data(packet.annexB)) } catch { return false }
                return !interruption.isSet
            }
            return CLIOutput("")
        }
    }

    static func destination(_ path: String?, extension type: String) throws -> URL {
        let url: URL
        if let path {
            url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            url = URL(fileURLWithPath: "xreal-eye-\(formatter.string(from: Date())).\(type)")
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError.operation("\(url.path) already exists.")
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &directory),
              directory.boolValue else {
            throw CLIError.operation("The folder for \(url.path) doesn’t exist.")
        }
        return url
    }
}
