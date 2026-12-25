import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum BlurEngineError: Error {
    case unsupportedSize(width: Int, height: Int)
    case processorUnavailable
    case processingFailed(String)
}

/// Flow quality setting.
///
/// `.quality` is accepted so that callers (the motion blur processor, the settings and the CLI) can
/// expose it, but it currently runs the same `.normal` pipeline. Apple's `.quality` prioritisation
/// has a raw output unit that is not stable at 2560x1440: 5.33 full-resolution pixels per raw unit
/// on well-textured content, but silently the `.normal` value 8 on low-contrast content, with no way
/// to tell which one ran, so no single scale is correct. See docs/superpowers/notes/stage1-probe.md.
/// Supporting it for real needs a per-call unit (for example by comparing against `.normal`).
public enum FlowQuality {
    case normal
    case quality
}

/// Forward and backward optical flow between two frames `a` and `b`.
///
/// Convention (normalised from the processor's raw output by `FlowEstimator`):
/// after multiplying a stored flow vector by `scaleX` / `scaleY`, `forward` at pixel p is the
/// displacement, in FULL-RESOLUTION frame pixels (x right, y down), that takes the content at p
/// in frame `a` to its position in frame `b`. `backward` is the displacement that takes content
/// at p in frame `b` back to its position in frame `a`.
///
/// The flow buffers may be lower resolution than the frames, but they are unpadded: they cover the
/// whole frame and hold flow only, so consumers sample them with normalised coordinates
/// (u = x / frameWidth, v = y / frameHeight). Each pixel stores two Float16 values (x, y) in the
/// processor's raw units, which are flow-grid pixels; multiplying by `scaleX` / `scaleY` gives
/// full-resolution pixels. (The processor itself writes into a larger buffer with meaningless
/// padding; `FlowEstimator` copies the valid region out, see `FlowEstimator.crop`.)
public struct FlowPair {
    public let forward: CVPixelBuffer
    public let backward: CVPixelBuffer
    public let scaleX: Float
    public let scaleY: Float

    public init(forward: CVPixelBuffer, backward: CVPixelBuffer, scaleX: Float, scaleY: Float) {
        self.forward = forward
        self.backward = backward
        self.scaleX = scaleX
        self.scaleY = scaleY
    }

    /// The same flow seen from the other frame: forward and backward exchanged, same buffers and scales.
    public var swapped: FlowPair {
        FlowPair(forward: backward, backward: forward, scaleX: scaleX, scaleY: scaleY)
    }
}

/// Lets one VideoToolbox optical flow request run at a time in the whole process.
///
/// Flow sessions that run at the same moment sometimes hand one of them the previous result of that same
/// session: a wrong flow with no error (found in the bridge test: about 1 picture in 7000 with three sizes
/// at once, none in 51,200 calls with this gate). Requests of different sizes therefore queue here;
/// conversion and the GPU pass of other sizes still overlap with a request. Waits are limited, never forever.
/// A request that timed out keeps the gate while its late completion may still run, and a caller that
/// finds the gate in that state is turned away at once instead of waiting; if the late completion never
/// comes, the gate is let go after `hungQuarantine` seconds (overlap is then possible again).
final class FlowRunGate: @unchecked Sendable {
    static let shared = FlowRunGate()
    /// How long a timed-out request may keep the gate when its completion never fires.
    static let hungQuarantine: TimeInterval = 30

    private let condition = NSCondition()
    private var held = false
    private var hung = false
    private var generation: UInt64 = 0

    /// Takes the gate, waiting until `deadline` at most. nil: not obtained (busy, or held by a hung request).
    func acquire(before deadline: Date) -> UInt64? {
        condition.lock(); defer { condition.unlock() }
        while held {
            if hung { return nil }
            if !condition.wait(until: deadline) { return nil }
        }
        held = true
        generation &+= 1
        return generation
    }

    /// Lets the gate go. A stale token (already released) does nothing.
    func release(_ token: UInt64) {
        condition.lock(); defer { condition.unlock() }
        guard held, generation == token else { return }
        held = false
        hung = false
        condition.broadcast()
    }

    /// The holder gave up waiting but its request may still run: keep the gate for that request, turn
    /// other callers away at once, and let it go after `quarantine` seconds if nothing released it by then.
    func markHung(_ token: UInt64, quarantine: TimeInterval = FlowRunGate.hungQuarantine) {
        condition.lock()
        guard held, generation == token else { condition.unlock(); return }
        hung = true
        condition.broadcast()
        condition.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + quarantine) { [self] in release(token) }
    }
}

/// Optical flow on Apple's `VTFrameProcessor`.
///
/// Not thread-safe: use one estimator from one task at a time (it owns a processor session and a
/// frame counter). The raw unit of the processor's output (and the spacing of its flow grid) is not
/// documented and depends on the frame size (4 full-resolution pixels at 1280 wide and below, 8 from
/// 1600 wide up), so it is measured once per estimator, on the first `flow()` call, with a synthetic
/// pan of known size, instead of being hard-coded.
public final class FlowEstimator {
    private let processor = VTFrameProcessor()
    private let width: Int
    private let height: Int
    private let pool: CVPixelBufferPool
    private let poolAttributes: [String: Any]
    private var croppedPool: CVPixelBufferPool?
    private var frameIndex: Int64 = 0
    private var unit: (x: Float, y: Float)?

    public init(width: Int, height: Int, quality: FlowQuality) throws {
        guard VTOpticalFlowConfiguration.isSupported else { throw BlurEngineError.processorUnavailable }
        guard let config = VTOpticalFlowConfiguration(
            frameWidth: width, frameHeight: height,
            qualityPrioritization: .normal,
            revision: VTOpticalFlowConfiguration.defaultRevision)
        else { throw BlurEngineError.unsupportedSize(width: width, height: height) }
        self.width = width
        self.height = height

        var attrs: [String: Any] = config.destinationPixelBufferAttributes
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        if attrs[kCVPixelBufferPixelFormatTypeKey as String] == nil {
            attrs[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_TwoComponent16Half
        }
        var newPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool) == kCVReturnSuccess,
              let newPool
        else { throw BlurEngineError.processingFailed("flow buffer pool creation failed") }
        self.pool = newPool
        self.poolAttributes = attrs

        do {
            try processor.startSession(configuration: config)
        } catch {
            throw BlurEngineError.processingFailed("startSession: \(error)")
        }
    }

    /// True while a call that timed out has not completed yet. The processor and the buffers of that
    /// call are then still in use, so the estimator must neither be used again nor released.
    var inFlight: Bool { inFlightState.value }
    private let inFlightState = InFlightState()

    deinit {
        // Ending a session under a running call is the one thing that must never happen. The owner
        // keeps a timed-out estimator alive; if it did not, leak the processor rather than end it.
        if inFlightState.value {
            _ = Unmanaged.passRetained(processor)
        } else {
            processor.endSession()
        }
    }

    /// Same result as `flow(from:to:sequential: false)`, without Swift concurrency: the processor's
    /// completion-handler call plus a semaphore, waiting at most `timeout` seconds in total (the one-time
    /// unit calibration included). On timeout it throws `processingFailed("timeout")`; the buffers of
    /// the call stay alive and `inFlight` stays true until the late completion has fired.
    func flowSync(from a: CVPixelBuffer, to b: CVPixelBuffer, timeout: TimeInterval) throws -> FlowPair {
        let deadline = Deadline(seconds: timeout)
        let unit = try rawUnitSync(deadline: deadline)
        let (rawForward, rawBackward) = try processSync(from: a, to: b, deadline: deadline)
        return FlowPair(forward: try crop(rawForward, unit: unit), backward: try crop(rawBackward, unit: unit),
                        scaleX: unit.x, scaleY: unit.y)
    }

    private func processSync(from a: CVPixelBuffer, to b: CVPixelBuffer, deadline: Deadline) throws
        -> (forward: CVPixelBuffer, backward: CVPixelBuffer) {
        guard !inFlightState.value else {
            throw BlurEngineError.processingFailed("flow estimator busy (timed-out call still running)")
        }
        let forward = try makeFlowBuffer()
        let backward = try makeFlowBuffer()
        guard let outFlow = VTFrameProcessorOpticalFlow(forwardFlow: forward, backwardFlow: backward),
              let source = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: frameIndex, timescale: 1000)),
              let next = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: frameIndex + 1, timescale: 1000)),
              let params = VTOpticalFlowParameters(
                sourceFrame: source, nextFrame: next,
                submissionMode: .random,
                destinationOpticalFlow: outFlow)
        else { throw BlurEngineError.processingFailed("could not build optical flow parameters") }
        frameIndex &+= 1
        // The completion handler only stores the result and signals. It also holds everything the
        // call uses, so a call that timed out cannot have its buffers freed under it.
        let keep = Retained(items: [forward, backward, a, b, outFlow, source, next, params])
        let wait = SyncWait()
        let state = inFlightState
        // One optical flow request at a time in the whole process (see `FlowRunGate`). The wait counts against
        // the caller's deadline. The gate is let go by the completion handler, so a request that timed out
        // keeps it until its late completion fires (or the gate's quarantine ends).
        // The main thread never waits for the gate (Premiere's UI thread must not stall behind other sizes'
        // requests): if somebody holds it, the frame passes through at once.
        let gateWait = Thread.isMainThread ? 0 : deadline.remaining
        guard let hold = FlowRunGate.shared.acquire(before: Date(timeIntervalSinceNow: gateWait)) else {
            throw BlurEngineError.processingFailed("flow request busy")
        }
        state.set(true)
        processor.process(parameters: params) { _, error in
            wait.finish(error: error)
            state.set(false)
            withExtendedLifetime(keep) {}
            FlowRunGate.shared.release(hold)
            wait.semaphore.signal()
        }
        guard wait.semaphore.wait(timeout: deadline.dispatchTime) == .success else {
            FlowRunGate.shared.markHung(hold)
            throw BlurEngineError.processingFailed("timeout")
        }
        if let error = wait.error { throw BlurEngineError.processingFailed("process: \(error)") }
        return (forward, backward)
    }

    private func rawUnitSync(deadline: Deadline) throws -> (x: Float, y: Float) {
        if let unit { return unit }
        let shiftX = 64, shiftY = 48
        let a = try Self.calibrationFrame(width: width, height: height, shiftX: 0, shiftY: 0)
        let b = try Self.calibrationFrame(width: width, height: height, shiftX: shiftX, shiftY: shiftY)
        let (forward, _) = try processSync(from: a, to: b, deadline: deadline)
        return try finishCalibration(forward, shiftX: shiftX, shiftY: shiftY)
    }

    public func flow(from a: CVPixelBuffer, to b: CVPixelBuffer, sequential: Bool) async throws -> FlowPair {
        let unit = try await rawUnit()
        let (rawForward, rawBackward) = try await process(from: a, to: b, sequential: sequential)
        return FlowPair(forward: try crop(rawForward, unit: unit), backward: try crop(rawBackward, unit: unit),
                        scaleX: unit.x, scaleY: unit.y)
    }

    /// Flow vector (full-resolution pixels, x right, y down) at a full-resolution pixel position.
    public static func readFlow(_ pair: FlowPair, forward: Bool, atFullResX x: Int, y: Int) -> SIMD2<Float> {
        let buf = forward ? pair.forward : pair.backward
        let fx = min(max(Int((Float(x) + 0.5) / pair.scaleX), 0), CVPixelBufferGetWidth(buf) - 1)
        let fy = min(max(Int((Float(y) + 0.5) / pair.scaleY), 0), CVPixelBufferGetHeight(buf) - 1)
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else {
            preconditionFailure("flow buffer is not mapped; it must be a CPU-readable IOSurface buffer")
        }
        let row = base.advanced(by: fy * CVPixelBufferGetBytesPerRow(buf)).assumingMemoryBound(to: Float16.self)
        return SIMD2(Float(row[fx * 2]) * pair.scaleX, Float(row[fx * 2 + 1]) * pair.scaleY)
    }

    // MARK: - Processor call

    private func process(from a: CVPixelBuffer, to b: CVPixelBuffer, sequential: Bool) async throws
        -> (forward: CVPixelBuffer, backward: CVPixelBuffer) {
        let forward = try makeFlowBuffer()
        let backward = try makeFlowBuffer()
        guard let outFlow = VTFrameProcessorOpticalFlow(forwardFlow: forward, backwardFlow: backward),
              let source = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: frameIndex, timescale: 1000)),
              let next = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: frameIndex + 1, timescale: 1000)),
              let params = VTOpticalFlowParameters(
                sourceFrame: source, nextFrame: next,
                submissionMode: sequential ? .sequential : .random,
                destinationOpticalFlow: outFlow)
        else { throw BlurEngineError.processingFailed("could not build optical flow parameters") }
        frameIndex += 1
        do {
            try await processor.process(parameters: params)
        } catch {
            throw BlurEngineError.processingFailed("process: \(error)")
        }
        return (forward, backward)
    }

    /// Copies the valid top-left region of a processor flow buffer (frame size / grid spacing) into
    /// an unpadded buffer, so that consumers can sample it with normalised coordinates.
    private func crop(_ raw: CVPixelBuffer, unit: (x: Float, y: Float)) throws -> CVPixelBuffer {
        let w = min(Int((Float(width) / unit.x).rounded()), CVPixelBufferGetWidth(raw))
        let h = min(Int((Float(height) / unit.y).rounded()), CVPixelBufferGetHeight(raw))
        if croppedPool == nil {
            var attrs = poolAttributes
            attrs[kCVPixelBufferWidthKey as String] = w
            attrs[kCVPixelBufferHeightKey as String] = h
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool) == kCVReturnSuccess,
                  let newPool
            else { throw BlurEngineError.processingFailed("cropped flow buffer pool creation failed") }
            croppedPool = newPool
        }
        var out: CVPixelBuffer?
        let st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, croppedPool!, &out)
        guard st == kCVReturnSuccess, let dst = out else {
            throw BlurEngineError.processingFailed("cropped flow buffer creation failed (\(st))")
        }
        CVPixelBufferLockBaseAddress(raw, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(raw, .readOnly)
        }
        guard let src = CVPixelBufferGetBaseAddress(raw), let dstBase = CVPixelBufferGetBaseAddress(dst),
              CVPixelBufferGetWidth(dst) == w, CVPixelBufferGetHeight(dst) == h
        else { throw BlurEngineError.processingFailed("flow buffer is not mapped or has an unexpected size") }
        let srcStride = CVPixelBufferGetBytesPerRow(raw), dstStride = CVPixelBufferGetBytesPerRow(dst)
        for y in 0..<h {
            memcpy(dstBase + y * dstStride, src + y * srcStride, w * 2 * MemoryLayout<Float16>.size)
        }
        return dst
    }

    private func makeFlowBuffer() throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
        guard st == kCVReturnSuccess, let buf = out else {
            throw BlurEngineError.processingFailed("flow buffer creation failed (\(st))")
        }
        return buf
    }

    // MARK: - Raw unit calibration

    /// Full-resolution pixels per raw flow unit, per axis. Measured once, on first use.
    private func rawUnit() async throws -> (x: Float, y: Float) {
        if let unit { return unit }
        let shiftX = 64, shiftY = 48
        let a = try Self.calibrationFrame(width: width, height: height, shiftX: 0, shiftY: 0)
        let b = try Self.calibrationFrame(width: width, height: height, shiftX: shiftX, shiftY: shiftY)
        let (forward, _) = try await process(from: a, to: b, sequential: false)
        return try finishCalibration(forward, shiftX: shiftX, shiftY: shiftY)
    }

    private func finishCalibration(_ forward: CVPixelBuffer, shiftX: Int, shiftY: Int) throws -> (x: Float, y: Float) {
        let raw = Self.calibrationMedian(forward, frameWidth: width, frameHeight: height)
        guard raw.x > 0.5, raw.y > 0.5 else {
            throw BlurEngineError.processingFailed("flow unit calibration failed (raw \(raw))")
        }
        guard let ux = Self.snapToPowerOfTwo(Float(shiftX) / raw.x),
              let uy = Self.snapToPowerOfTwo(Float(shiftY) / raw.y),
              (1...32).contains(ux), (1...32).contains(uy)
        else {
            throw BlurEngineError.processingFailed("flow unit calibration failed (raw \(raw))")
        }
        unit = (ux, uy)
        return (ux, uy)
    }

    /// The grid spacing is a power of two; the measurement is within about 1% of it. Snap so that
    /// addressing the flow grid is exact. Returns nil when the measurement is not near a power of two.
    private static func snapToPowerOfTwo(_ measured: Float) -> Float? {
        guard measured.isFinite, measured > 0 else { return nil }
        let snapped = Float(sign: .plus, exponent: Int(log2(measured).rounded()), significand: 1)
        return abs(measured / snapped - 1) < 0.08 ? snapped : nil
    }

    /// Seeded grey texture (8x8 cells, full contrast) translated by (shiftX, shiftY); used only for calibration.
    private static func calibrationFrame(width: Int, height: Int, shiftX: Int, shiftY: Int) throws -> CVPixelBuffer {
        let buffer = try PixelBuffers.make(width: width, height: height)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw BlurEngineError.processingFailed("calibration frame is not mapped")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let cell = 8
        func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }
        func cellValue(_ x: Int, _ y: Int) -> Float16 {
            var h = UInt32(truncatingIfNeeded: x) &* 374_761_393 &+ UInt32(truncatingIfNeeded: y) &* 668_265_263 &+ 2_463_534_242
            h = (h ^ (h >> 13)) &* 1_274_126_177
            h ^= h >> 16
            return Float16(Float(h % 1000) / 1000)
        }
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
            let cy = floorDiv(y - shiftY, cell)
            for x in 0..<width {
                let v = cellValue(floorDiv(x - shiftX, cell), cy)
                let p = row + x * 4
                p[0] = v; p[1] = v; p[2] = v; p[3] = 1
            }
        }
        return buffer
    }

    /// Median raw (x, y) over flow pixels [frame/64, frame/16) per axis. The processor's grid spacing
    /// is 8 full-resolution pixels or less, so the valid region is at least frame/8 flow pixels
    /// wide and high and this window lies inside it for every frame size, away from the edges and
    /// from the padding.
    private static func calibrationMedian(_ buf: CVPixelBuffer, frameWidth: Int, frameHeight: Int) -> (x: Float, y: Float) {
        let x0 = frameWidth / 64, x1 = min(frameWidth / 16, CVPixelBufferGetWidth(buf))
        let y0 = frameHeight / 64, y1 = min(frameHeight / 16, CVPixelBufferGetHeight(buf))
        guard x1 > x0, y1 > y0 else { return (0, 0) }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return (0, 0) }
        var xs: [Float] = [], ys: [Float] = []
        for y in y0..<y1 {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buf)).assumingMemoryBound(to: Float16.self)
            for x in x0..<x1 {
                xs.append(Float(row[x * 2])); ys.append(Float(row[x * 2 + 1]))
            }
        }
        xs.sort(); ys.sort()
        return (xs[xs.count / 2], ys[ys.count / 2])
    }
}
