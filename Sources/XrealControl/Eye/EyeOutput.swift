import AVFoundation
import CoreImage
import VideoToolbox

/// Stores the camera's own HEVC in an MP4 without encoding it again.
final class EyeRecorder {
    private let writer: AVAssetWriter
    private var input: AVAssetWriterInput?
    private var end = CMTime.zero
    private(set) var frames = 0
    var seconds: Double { end.seconds }

    init(url: URL) throws { writer = try AVAssetWriter(outputURL: url, fileType: .mp4) }

    func append(_ sample: CMSampleBuffer) throws {
        if input == nil {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: sample.formatDescription)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            guard writer.startWriting() else { throw failure }
            writer.startSession(atSourceTime: .zero)
            self.input = input
        }
        guard let input else { return }
        var waits = 0
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing, waits < 1_000 else { throw failure }
            waits += 1
            usleep(2_000)
        }
        guard input.append(sample) else { throw failure }
        frames += 1
        end = sample.presentationTimeStamp + EyeSampler.frame
    }

    func finish() async throws {
        guard let input else { throw CLIError.operation("The Eye sent no video.") }
        input.markAsFinished()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw failure }
    }

    private var failure: Error { writer.error ?? CLIError.operation("Couldn’t save the video.") }
}

final class EyeDecoder {
    private var session: VTDecompressionSession?

    func decode(_ sample: CMSampleBuffer) throws -> CVImageBuffer? {
        if session == nil, let format = sample.formatDescription {
            try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session))
        }
        guard let session else { return nil }
        nonisolated(unsafe) var image: CVImageBuffer?
        // Without the asynchronous flag, the handler runs before this returns.
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            _, _, buffer, _, _ in image = buffer
        })
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return image
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    static func jpeg(_ image: CVImageBuffer) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = CIContext().jpegRepresentation(of: CIImage(cvImageBuffer: image), colorSpace: space,
                  options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
        else { throw CLIError.operation("Couldn’t encode the photo.") }
        return data
    }
}
