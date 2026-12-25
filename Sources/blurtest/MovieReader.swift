import AVFoundation
import CoreVideo

enum MovieError: Error, CustomStringConvertible {
    case noVideoTrack(URL)
    case readerFailed(String)
    case writerFailed(String)
    case outputInFootage(URL)
    case outputExists(URL)
    case emptyClip

    var description: String {
        switch self {
        case .noVideoTrack(let url): return "no video track in \(url.path)"
        case .readerFailed(let why): return "could not read input: \(why)"
        case .writerFailed(let why): return "could not write output: \(why)"
        case .outputInFootage(let url): return "refusing to write into a footage folder: \(url.path)"
        case .outputExists(let url): return "output already exists: \(url.path)"
        case .emptyClip: return "input has no video frames"
        }
    }
}

/// The three colour tags of a video track, copied as-is from the input to the output.
struct ColourTags: Equatable {
    var primaries: String?
    var transfer: String?
    var matrix: String?
}

/// Decodes a video file's first video track straight to 64RGBAHalf, in presentation order.
final class MovieReader {
    let width: Int
    let height: Int
    let colourTags: ColourTags
    let timeScale: CMTimeScale
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput

    init(url: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw MovieError.noVideoTrack(url)
        }
        let size = try await track.load(.naturalSize)
        width = Int(size.width.rounded())
        height = Int(size.height.rounded())

        timeScale = try await track.load(.naturalTimeScale)

        let descriptions = try await track.load(.formatDescriptions)
        let ext = descriptions.first.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        colourTags = ColourTags(
            primaries: ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String,
            transfer: ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String,
            matrix: ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String)

        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MovieError.readerFailed("cannot decode to 64RGBAHalf") }
        reader.add(output)
        guard reader.startReading() else {
            throw MovieError.readerFailed(reader.error?.localizedDescription ?? "unknown error")
        }
    }

    /// The next frame in presentation order, or nil at the end of the clip.
    func next() throws -> (buffer: CVPixelBuffer, pts: CMTime)? {
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            return (buffer, CMSampleBufferGetPresentationTimeStamp(sample))
        }
        if reader.status == .failed {
            throw MovieError.readerFailed(reader.error?.localizedDescription ?? "unknown error")
        }
        return nil
    }
}
