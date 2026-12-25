import AVFoundation
import CoreVideo

/// Writes 64RGBAHalf frames to a ProRes 422 HQ .mov, each at its given presentation time.
final class MovieWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var started = false

    /// `timeScale` is the media time scale of the track; it must divide every timestamp exactly or
    /// AVFoundation rounds them to its default (600).
    init(url: URL, width: Int, height: Int, timeScale: CMTimeScale, colourTags: ColourTags?) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.proRes422HQ,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        if let tags = colourTags, let p = tags.primaries, let t = tags.transfer, let m = tags.matrix {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: p,
                AVVideoTransferFunctionKey: t,
                AVVideoYCbCrMatrixKey: m,
            ]
        }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.mediaTimeScale = timeScale
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw MovieError.writerFailed("cannot add ProRes video input") }
        writer.add(input)
        guard writer.startWriting() else {
            throw MovieError.writerFailed(writer.error?.localizedDescription ?? "unknown error")
        }
    }

    func append(_ buffer: CVPixelBuffer, pts: CMTime) async throws {
        if !started {
            writer.startSession(atSourceTime: pts)
            started = true
        }
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        guard adaptor.append(buffer, withPresentationTime: pts) else {
            throw MovieError.writerFailed(writer.error?.localizedDescription ?? "append failed")
        }
    }

    func finish() async throws {
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw MovieError.writerFailed(writer.error?.localizedDescription ?? "unknown error")
        }
    }
}
