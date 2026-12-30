import AVFoundation
import Darwin
import Testing
@testable import XrealControl

/// 45 red 128×72 frames, a key frame every 20, encoded with x265.
private let redHEVC = Data(base64Encoded: """
    AAAAAUABDAH//wFgAAADAJAAAAMAAAMAHpKAkAAAAAFCAQEBYAAAAwCQAAADAAADAB6gECBJZZKkkyvAWgIAAAMAAgAAAwA8EAAAAAFEAcFytC
    JAAAABKAGvCGD57sM//hpH+JlS6qi/n8rqVLAAIeADRgAAAAECAdAJfhDGEMD6gfuAAAAAAQIB0BH/1EMGEED6gfuAAAAAAQIB0Bif/cQwGEH6
    gfuAAAAAAQIB0CCf/cQwGEP6gfuAAAAAAQIB0Cif/cQwGEH6gfuAAAAAAQIB0DCf/cQwGEP6gfuAAAAAAQIB0Dif/cQwGEH6gfuAAAAAAQIB0E
    Cf/cQwGEH6gfuAAAAAAQIB0Eif/cQwGEP6gfuAAAAAAQIB0FCf/cQwGEH6gfuAAAAAAQIB0Fif/cQwGEP6gfuAAAAAAQIB0GCf/cQwGEH6gfuA
    AAAAAQIB0Gif/cQwGEH6gfuAAAAAAQIB0HCf/cQwGEP6gfuAAAAAAQIB0Hif/cQwGEH6gfuAAAAAAQIB0ICf/cQwGEH6gfuAAAAAAQIB0Iif/c
    QwGEP6gfuAAAAAAQIB0JCf/cQwGEP6gfuAAAAAAQIB0Jif/cQwGEP6gfuAAAAAAUABDAH//wFgAAADAJAAAAMAAAMAHpKAkAAAAAFCAQEBYAAA
    AwCQAAADAAADAB6gECBJZZKkkyvAWgIAAAMAAgAAAwA8EAAAAAFEAcFytCJAAAABKgGsUE1cUve1gz/+Sq3+gLS7rUrClaS7ekQADGAAkoAAAA
    ABAgHQqX4QxhBA+oH7gAAAAAECAdCx/9RDBhDA+oH7gAAAAAECAdC4n/3EMBhB+oH7gAAAAAECAdDAn/3EMBhD+oH7gAAAAAECAdDIn/3EMBhD
    +oH7gAAAAAECAdDQn/3EMBhD+oH7gAAAAAECAdDYn/3EMBhD+oH7gAAAAAECAdDgn/3EMBhD+oH7gAAAAAECAdDon/3EMBhB+oH7gAAAAAECAd
    Dwn/3EMBhD+oH7gAAAAAECAdD4n/3EMBhD+oH7gAAAAAECAdEAn/3EMBhD+oH7gAAAAAECAdEIn/3EMBhB+oH7gAAAAAECAdEQn/3EMBhB+oH7
    gAAAAAECAdEYn/3EMBhD+oH7gAAAAAECAdEgn/3EMBhB+oH7gAAAAAECAdEon/3EMBhD+oH7gAAAAAECAdEwn/3EMBhB+oH7gAAAAAECAdE4n/
    3EMBhB+oH7gAAAAAFAAQwB//8BYAAAAwCQAAADAAADAB6SgJAAAAABQgEBAWAAAAMAkAAAAwAAAwAeoBAgSWWSpJMrwFoCAAADAAIAAAMAPBAA
    AAABRAHBcrQiQAAAASoBrKBNXFb3tYM//kqt/oC0u61KwpWku3pEAAxgAJKAAAAAAQIB0Ul+EMYQQPqB+4AAAAABAgHRUf/UQwYQwPqB+4AAAA
    ABAgHRWJ/9xDAYQfqB+4AAAAABAgHRYJ/9xDAYQfqB+4A=
    """, options: .ignoreUnknownCharacters)!

private func bytes<T>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value, Array.init) }

private func payload(_ units: [ArraySlice<UInt8>], time: UInt64) -> [UInt8] {
    var header = [UInt8](repeating: 0, count: EyePacket.headerSize)
    header.replaceSubrange(12..<16, with: bytes(UInt32(1280).littleEndian))
    header.replaceSubrange(16..<20, with: bytes(UInt32(720).littleEndian))
    header.replaceSubrange(24..<32, with: bytes(time.littleEndian))
    return header + units.flatMap { [0, 0, 0, 1] + $0 }
}

/// Parameter sets and pictures arrive as separate messages, as on the 1S.
private func eyeMessages() throws -> [[UInt8]] {
    let whole = try EyePacket(command: EyePacket.command,
                              payload: [UInt8](repeating: 0, count: EyePacket.headerSize) + redHEVC)
    var result: [[UInt8]] = []
    var sets: [ArraySlice<UInt8>] = []
    var time: UInt64 = 5_000_000_000
    for unit in whole.units {
        if EyePacket.type(unit) >= 32 { sets.append(unit); continue }
        if !sets.isEmpty { result.append(payload(sets, time: time)); sets = [] }
        result.append(payload([unit], time: time))
        time += 33_500_000
    }
    return result
}

private func message(_ command: UInt16, _ body: [UInt8]) -> [UInt8] {
    bytes(command.bigEndian) + bytes(UInt32(body.count).bigEndian) + body
}

/// Glasses with separate control and video ports on the loopback interface.
private final class FakeEye: @unchecked Sendable {
    private let control: Int32, video: Int32
    private let lock = NSLock()
    private var log: [UInt16] = []
    private let done = DispatchGroup()
    var commands: [UInt16] { done.wait(); return lock.withLock { log } }

    init(_ messages: [[UInt8]], startStatus: [UInt8] = [], hangUp: Bool = false) {
        control = Self.listen(); video = Self.listen()
        let start = DispatchSemaphore(value: 0), stop = DispatchSemaphore(value: 0)
        done.enter()
        DispatchQueue.global().async { [self] in
            defer { start.signal(); stop.signal(); done.leave() }
            let peer = accept(control, nil, nil)
            defer { close(peer); close(control) }
            while true {
                var request = [UInt8](repeating: 0, count: 12)
                guard recv(peer, &request, 12, MSG_WAITALL) == 12 else { return }
                let command = UInt16(request[0]) << 8 | UInt16(request[1])
                lock.withLock { log.append(command) }
                #expect(Array(request[10...]) == [0x1a, 0])
                // Status events pile up while nobody reads the control port.
                for _ in 0..<200 { Self.send(peer, message(10045, [0x18, 1])) }
                Self.send(peer, message(command, [0, 0] + request[8..<10] + [0x22, UInt8(startStatus.count)] + startStatus))
                (command == 0x2781 ? start : stop).signal()
            }
        }
        DispatchQueue.global().async { [self] in
            let peer = accept(video, nil, nil)
            defer { close(peer); close(video) }
            start.wait()
            guard startStatus.isEmpty else { return }
            for body in messages { Self.send(peer, message(EyePacket.command, body)) }
            if !hangUp { stop.wait() }
        }
    }

    var camera: EyeCamera {
        let ports = (Self.port(video), Self.port(control))
        return EyeCamera(openVideo: { try TCPChannel(address: "127.0.0.1", port: ports.0, timeoutMS: 2_000) },
                         openControl: { try TCPChannel(address: "127.0.0.1", port: ports.1, timeoutMS: 2_000) },
                         lock: EyeLock(path: NSTemporaryDirectory() + UUID().uuidString))
    }

    private static func send(_ peer: Int32, _ data: [UInt8]) {
        var on: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { Darwin.send(peer, $0.baseAddress! + offset, data.count - offset, 0) }
            guard count > 0 else { return }
            offset += count
        }
    }

    private static func listen() -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            #expect(Darwin.bind(descriptor, $0, 16) == 0 && Darwin.listen(descriptor, 1) == 0)
        } }
        return descriptor
    }

    private static func port(_ descriptor: Int32) -> UInt16 {
        var local = sockaddr_in()
        var length: socklen_t = 16
        withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = getsockname(descriptor, $0, &length)
        } }
        return UInt16(bigEndian: local.sin_port)
    }
}

struct EyeTests {
    private func file(_ type: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("xreal-\(UUID().uuidString).\(type)")
    }

    @Test func argumentsKeepFileNamesAndRejectMistakes() throws {
        func parse(_ words: String...) throws -> CLICommand { try CLIArguments(["eye"] + words).command }
        #expect(try parse("photo") == .eye(.photo(nil)))
        #expect(try parse("photo", "My Photo.JPG") == .eye(.photo("My Photo.JPG")))
        #expect(try parse("record", "Clip.mp4", "--seconds", "5") == .eye(.record("Clip.mp4", seconds: 5)))
        #expect(try parse("record", "--json") == .eye(.record(nil, seconds: nil)))
        #expect(try parse("stream") == .eye(.stream))
        for words in [[], ["zoom"], ["photo", "a.png"], ["record", "a.mov"], ["record", "--seconds"], ["record", "--seconds", "0"],
                      ["record", "--seconds", "nan"], ["photo", "--seconds", "5"], ["photo", "a.jpg", "b.jpg"],
                      ["stream", "x"], ["stream", "--json"]] {
            #expect(throws: CLIError.self, "\(words)") { try CLIArguments(["eye"] + words) }
        }
    }

    @Test func recordsAPlayableVideoAndStopsTheCamera() async throws {
        let eye = FakeEye(try eyeMessages()), url = file("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await EyeCommands.run(.record(url.path, seconds: 1), camera: eye.camera)
        #expect(eye.commands == [0x2781, 0x2782])
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.naturalSize) == CGSize(width: 128, height: 72))
        #expect(abs(try await asset.load(.duration).seconds - 1) < 0.05)
        // Decoding every frame proves the parameter sets and lengths are right.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        #expect(reader.startReading())
        var frames = 0
        while let sample = output.copyNextSampleBuffer() { if sample.imageBuffer != nil { frames += 1 } }
        #expect(frames == 30)
        #expect(reader.status == .completed)
    }

    @Test func savesARedPhoto() async throws {
        let eye = FakeEye(try eyeMessages()), url = file("jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await EyeCommands.run(.photo(url.path), camera: eye.camera)
        #expect(eye.commands == [0x2781, 0x2782])
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 128 && image.height == 72)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[0] > 200 && pixel[1] < 60 && pixel[2] < 60)
    }

    @Test func keepsTheVideoWhenTheCableComesOut() async throws {
        let eye = FakeEye(try eyeMessages(), hangUp: true), url = file("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: CLIError.self) { try await EyeCommands.run(.record(url.path, seconds: nil), camera: eye.camera) }
        #expect(eye.commands == [0x2781, 0x2782])
        #expect(try await AVURLAsset(url: url).load(.duration).seconds > 1.4)
    }

    @Test func aRefusedStartLeavesNoFileAndSendsNoStop() async throws {
        let eye = FakeEye([], startStatus: [0x08, 1]), url = file("mp4")
        await #expect(throws: DeviceError.rejected(1)) { try await EyeCommands.run(.record(url.path, seconds: 1), camera: eye.camera) }
        #expect(eye.commands == [0x2781])
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func capturesAndSettingChangesNeverOverlap() throws {
        let lock = EyeLock(path: NSTemporaryDirectory() + UUID().uuidString)
        defer { unlink(lock.path) }
        try lock.hold(capture: true) {
            #expect(throws: DeviceError.eyeBusy) { try lock.hold(capture: false) {} }
        }
        try lock.hold(capture: false) {
            try lock.hold(capture: false) {}
            #expect(throws: DeviceError.eyeBusy) { try lock.hold(capture: true) {} }
        }
        // Released again, including after an error.
        #expect(throws: DeviceError.offline) { try lock.hold(capture: true) { throw DeviceError.offline } as Void }
        try lock.hold(capture: true) {}
    }

    @Test func existingFilesAreNeverReplaced() async throws {
        let url = file("jpg")
        try Data("keep".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: CLIError.self) {
            try await EyeCommands.run(.photo(url.path), camera: EyeCamera(openVideo: { throw DeviceError.offline }))
        }
        #expect(try Data(contentsOf: url) == Data("keep".utf8))
    }
}
