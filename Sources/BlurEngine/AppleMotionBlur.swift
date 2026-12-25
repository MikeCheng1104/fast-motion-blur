import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Route 1: Apple's own motion blur (`VTMotionBlurConfiguration`), with the flow computed by the
/// processor itself (`usePrecomputedFlow: false`).
///
/// Not thread-safe: use one instance from one task at a time (it owns a processor session and a
/// frame counter).
public final class AppleMotionBlur {
    private let processor = VTFrameProcessor()
    private let pool: CVPixelBufferPool
    private var frameIndex: Int64 = 0

    public init(width: Int, height: Int, quality: FlowQuality) throws {
        guard VTMotionBlurConfiguration.isSupported else { throw BlurEngineError.processorUnavailable }
        let prioritization: VTMotionBlurConfiguration.QualityPrioritization = quality == .quality ? .quality : .normal
        guard let config = VTMotionBlurConfiguration(
            frameWidth: width, frameHeight: height,
            usePrecomputedFlow: false,
            qualityPrioritization: prioritization,
            revision: VTMotionBlurConfiguration.defaultRevision)
        else { throw BlurEngineError.unsupportedSize(width: width, height: height) }

        var attrs: [String: Any] = config.destinationPixelBufferAttributes
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_64RGBAHalf
        var newPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool) == kCVReturnSuccess,
              let newPool
        else { throw BlurEngineError.processingFailed("output buffer pool creation failed") }
        pool = newPool

        do {
            try processor.startSession(configuration: config)
        } catch {
            throw BlurEngineError.processingFailed("startSession: \(error)")
        }
    }

    deinit { processor.endSession() }

    /// Blurs `current` using its neighbours. `strength` is clamped to 1...100.
    public func render(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                       strength: Int, sequential: Bool) async throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
        guard st == kCVReturnSuccess, let dst = out else {
            throw BlurEngineError.processingFailed("output buffer creation failed (\(st))")
        }
        // The processor rejects a call without any neighbour, and there is no motion to blur then.
        if previous == nil, next == nil { try Self.copy(current, to: dst); return dst }
        // Presentation times only have to increase with the frame order; the processor does not
        // look at their values.
        let t = frameIndex
        frameIndex += 3
        func frame(_ buffer: CVPixelBuffer?, _ offset: Int64) -> VTFrameProcessorFrame? {
            buffer.flatMap { VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: CMTime(value: t + offset, timescale: 1000)) }
        }
        guard let source = frame(current, 1),
              let destination = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: CMTime(value: t + 1, timescale: 1000)),
              let params = VTMotionBlurParameters(
                sourceFrame: source,
                nextFrame: frame(next, 2),
                previousFrame: frame(previous, 0),
                nextOpticalFlow: nil,
                previousOpticalFlow: nil,
                motionBlurStrength: min(max(strength, 1), 100),
                submissionMode: sequential ? .sequential : .random,
                destinationFrame: destination)
        else { throw BlurEngineError.processingFailed("could not build motion blur parameters") }
        do {
            try await processor.process(parameters: params)
        } catch {
            throw BlurEngineError.processingFailed("process: \(error)")
        }
        return dst
    }

    private static func copy(_ src: CVPixelBuffer, to dst: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst),
              CVPixelBufferGetWidth(src) == CVPixelBufferGetWidth(dst),
              CVPixelBufferGetHeight(src) == CVPixelBufferGetHeight(dst)
        else { throw BlurEngineError.processingFailed("frame is not mapped or has an unexpected size") }
        let rowBytes = CVPixelBufferGetWidth(src) * 4 * MemoryLayout<Float16>.size
        for y in 0..<CVPixelBufferGetHeight(src) {
            memcpy(d + y * CVPixelBufferGetBytesPerRow(dst), s + y * CVPixelBufferGetBytesPerRow(src), rowBytes)
        }
    }
}
