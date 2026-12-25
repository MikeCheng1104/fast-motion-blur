import CoreVideo

public enum BlurMode: String {
    case apple, smear
}

public struct BlurSettings {
    public var mode: BlurMode = .smear
    public var blurAmount: Double = 1.5
    public var samples: Int = 16
    public var appleStrength: Int = 100
    public var quality: FlowQuality = .normal

    public init() {}
}

/// The one entry point a host calls: blurs a frame using its neighbours, in either mode.
///
/// Not thread-safe: use one engine from one task at a time.
public final class BlurEngine {
    private let width: Int
    private let height: Int
    private let settings: BlurSettings
    private let apple: AppleMotionBlur?
    private let flow: FlowEstimator?
    private let smear: SmearRenderer?
    // The last (source -> target) flow, kept (strongly, so pooled buffers cannot be recycled and
    // fake an identity match) to chain sequential calls and to supply the next frame's backward flow.
    private var lastPair: FlowPair?
    private var lastSource: CVPixelBuffer?
    private var lastTarget: CVPixelBuffer?

    public init(width: Int, height: Int, settings: BlurSettings) throws {
        self.width = width
        self.height = height
        self.settings = settings
        switch settings.mode {
        case .apple:
            apple = try AppleMotionBlur(width: width, height: height, quality: settings.quality)
            flow = nil
            smear = nil
        case .smear:
            apple = nil
            flow = try FlowEstimator(width: width, height: height, quality: settings.quality)
            smear = try SmearRenderer(width: width, height: height)
        }
    }

    public func process(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                        sequential: Bool) async throws -> CVPixelBuffer {
        for frame in [current, previous, next].compactMap({ $0 }) {
            guard CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height else {
                throw BlurEngineError.unsupportedSize(width: CVPixelBufferGetWidth(frame),
                                                      height: CVPixelBufferGetHeight(frame))
            }
        }
        if let apple {
            return try await apple.render(previous: previous, current: current, next: next,
                                          strength: settings.appleStrength, sequential: sequential)
        }
        guard let flow, let smear else { throw BlurEngineError.processorUnavailable }
        // One flow per consecutive pair. VTFrameProcessor's .sequential mode assumes that each call's
        // source frame is the previous call's next frame, so the calls must form a true chain:
        // (n -> n+1), then (n+1 -> n+2), and so on. The flow to the previous frame is the backward
        // field of the previous pair (previous -> current), reused instead of asking for it again.
        var toPrevious: FlowPair?
        var chained = sequential && lastTarget === current
        if let previous {
            if let last = lastPair, lastSource === previous, lastTarget === current {
                toPrevious = FlowPair(forward: last.backward, backward: last.forward,
                                      scaleX: last.scaleX, scaleY: last.scaleY)
            } else {
                // Not the successor of the last call (first frame, seek): compute it on its own,
                // which breaks any chain.
                toPrevious = try await flow.flow(from: current, to: previous, sequential: false)
                chained = false
            }
        }
        var toNext: FlowPair?
        if let next {
            let pair = try await flow.flow(from: current, to: next, sequential: chained)
            toNext = pair
            lastPair = pair
            lastSource = current
            lastTarget = next
        } else {
            lastPair = nil; lastSource = nil; lastTarget = nil
        }
        return try smear.render(previous: previous, current: current, next: next,
                                flowToPrevious: toPrevious, flowToNext: toNext,
                                blurAmount: settings.blurAmount, samples: settings.samples)
    }
}
