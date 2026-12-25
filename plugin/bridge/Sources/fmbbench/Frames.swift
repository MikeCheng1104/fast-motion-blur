import AVFoundation
import CoreVideo
import Foundation

/// A block of host memory that is zeroed (so it is really paged in) and freed with the object.
final class HostBuffer: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    let byteCount: Int
    init(byteCount: Int) {
        self.byteCount = byteCount
        base = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        memset(base, 0, byteCount)
    }
    deinit { base.deallocate() }
}

/// All decoded frames of the clip as 8-bit BGRA, kept in memory. Each frame is stored with its rows in
/// reverse order, so that "row 0 at the highest address, rowBytes negative" (the layout Premiere hands us)
/// is a plain view onto the storage.
final class DecodedFrames: @unchecked Sendable {
    let width: Int
    let height: Int
    let count: Int
    private let storage: [HostBuffer]
    var pitch: Int { width * 4 }
    var frameBytes: Int { pitch * height }

    init(width: Int, height: Int, storage: [HostBuffer]) {
        self.width = width
        self.height = height
        self.count = storage.count
        self.storage = storage
    }

    /// Address of row 0 of frame `i` (the highest address of its storage); use with rowBytes = -pitch.
    func row0(_ i: Int) -> UnsafeMutableRawPointer { storage[i].base + (height - 1) * pitch }
    /// Start of the storage of frame `i` (lowest address; the last picture row).
    func storageBase(_ i: Int) -> UnsafeMutableRawPointer { storage[i].base }

    static func decode(path: String, limit: Int) async throws -> DecodedFrames {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw BenchError.msg("no video track in \(path)") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw BenchError.msg("cannot read \(path)") }
        reader.add(output)
        guard reader.startReading() else { throw BenchError.msg("cannot start reading: \(String(describing: reader.error))") }
        var frames: [HostBuffer] = []
        var width = 0, height = 0
        while frames.count < limit, let sample = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            if frames.isEmpty { width = w; height = h }
            guard w == width, h == height else { throw BenchError.msg("frame size changes inside the clip") }
            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess,
                  let src = CVPixelBufferGetBaseAddress(pb) else { throw BenchError.msg("cannot lock a decoded frame") }
            let srcPitch = CVPixelBufferGetBytesPerRow(pb)
            let buf = HostBuffer(byteCount: w * 4 * h)
            for y in 0..<h {
                // picture row y goes to storage row (h-1-y): row 0 ends up at the highest address
                memcpy(buf.base + (h - 1 - y) * w * 4, src + y * srcPitch, w * 4)
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            frames.append(buf)
        }
        if reader.status == .failed { throw BenchError.msg("decode failed: \(String(describing: reader.error))") }
        guard frames.count == limit else { throw BenchError.msg("clip has only \(frames.count) frames, \(limit) wanted") }
        return DecodedFrames(width: width, height: height, storage: frames)
    }
}

enum BenchError: Error { case msg(String) }
