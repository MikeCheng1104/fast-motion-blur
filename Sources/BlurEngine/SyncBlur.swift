import CoreVideo
import Foundation

// Synchronous, time-limited blur for hosts that render on their own threads (a plugin, not a pipeline).
// No Swift concurrency anywhere in this file: every wait is a semaphore with a limit.

/// A point in time that a wait must not pass. Non-finite or negative limits count as "now";
/// very large ones are capped so that the arithmetic cannot overflow.
struct Deadline {
    let dispatchTime: DispatchTime
    private let end: UInt64

    init(seconds: TimeInterval) {
        let s = seconds.isFinite ? min(max(seconds, 0), 1_000_000) : 0
        let nanos = UInt64(s * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        end = now &+ nanos
        dispatchTime = DispatchTime(uptimeNanoseconds: end)
    }

    /// Seconds left, never negative.
    var remaining: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= end ? 0 : Double(end - now) / 1_000_000_000
    }
}

/// A flag that a completion handler on another thread can clear.
final class InFlightState: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }
    func set(_ newValue: Bool) {
        lock.lock(); defer { lock.unlock() }
        flag = newValue
    }
}

/// What a completion handler leaves behind for the waiting thread.
final class SyncWait: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: Error?
    func finish(error: Error?) {
        lock.lock(); defer { lock.unlock() }
        stored = error
    }
    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

/// Holds objects alive for as long as a completion handler holds this.
final class Retained: @unchecked Sendable {
    let items: [Any]
    init(items: [Any]) { self.items = items }
}

/// How long the steps of one `blurSync` call took, in milliseconds. A step that did not run is 0.
public struct SyncStepTimes: Sendable, Equatable {
    public var flowPrevious: Double
    public var flowNext: Double
    public var smear: Double
    public init(flowPrevious: Double = 0, flowNext: Double = 0, smear: Double = 0) {
        self.flowPrevious = flowPrevious
        self.flowNext = flowNext
        self.smear = smear
    }
    public static let zero = SyncStepTimes()
}

/// Milliseconds since `start` (a `DispatchTime.now().uptimeNanoseconds` reading).
private func millisecondsSince(_ start: UInt64) -> Double {
    let now = DispatchTime.now().uptimeNanoseconds
    return now >= start ? Double(now - start) / 1_000_000 : 0
}

/// Blurs one frame from its own three pictures, synchronously and with time limits.
///
/// One engine per frame size. Not thread-safe: the caller holds a lock around every call. Keeps no
/// frames and no motion results between calls, so the order of calls does not matter.
///
/// After a call timed out, `inFlight` stays true until the late completion has fired; the caller must
/// then neither use the engine nor release it (see the plan's Global Constraints).
public final class SharedBlurEngine {
    public let width: Int
    public let height: Int
    private let flow: FlowEstimator
    private let smear: SmearRenderer

    public init(width: Int, height: Int, quality: FlowQuality = .normal) throws {
        self.width = width
        self.height = height
        flow = try FlowEstimator(width: width, height: height, quality: quality)
        smear = try SmearRenderer(width: width, height: height)
    }

    /// True while a timed-out call has not completed.
    public var inFlight: Bool { flow.inFlight || smear.inFlight }

    /// `previous` / `next` nil means absent. `amount` is clamped to 0...2 (NaN counts as 0).
    /// `timeout` is the total time this call may wait (flow estimates and the GPU pass together).
    /// Gives the same picture as `BlurEngine.process(sequential: false)` in smear mode.
    public func blurSync(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                         amount: Float, samples: Int = 16, timeout: TimeInterval = 10) throws -> CVPixelBuffer {
        var times = SyncStepTimes.zero
        return try blurSync(previous: previous, current: current, next: next, amount: amount,
                            samples: samples, timeout: timeout, times: &times)
    }

    /// The same call, and it also hands back how long each step took. The times are local to this call
    /// (nothing is stored in the engine). `times` is reset to `.zero` at entry; the steps that ran before an
    /// error was thrown keep their times.
    public func blurSync(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                         amount: Float, samples: Int = 16, timeout: TimeInterval = 10,
                         times: inout SyncStepTimes) throws -> CVPixelBuffer {
        times = .zero
        for frame in [current, previous, next].compactMap({ $0 }) {
            guard CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height else {
                throw BlurEngineError.unsupportedSize(width: CVPixelBufferGetWidth(frame),
                                                      height: CVPixelBufferGetHeight(frame))
            }
            guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_64RGBAHalf else {
                throw BlurEngineError.processingFailed("frame is not 64RGBAHalf")
            }
        }
        guard !inFlight else {
            throw BlurEngineError.processingFailed("engine busy (timed-out call still running)")
        }
        let effective: Float = amount.isFinite ? min(max(amount, 0), 2) : 0
        if effective <= 0 || (previous == nil && next == nil) {
            return try Self.copy(current)
        }
        let deadline = Deadline(seconds: timeout)
        var toPrevious: FlowPair?
        var toNext: FlowPair?
        if let previous {
            let t0 = DispatchTime.now().uptimeNanoseconds
            defer { times.flowPrevious = millisecondsSince(t0) }
            toPrevious = try flow.flowSync(from: current, to: previous, timeout: deadline.remaining)
        }
        if let next {
            let t0 = DispatchTime.now().uptimeNanoseconds
            defer { times.flowNext = millisecondsSince(t0) }
            toNext = try flow.flowSync(from: current, to: next, timeout: deadline.remaining)
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { times.smear = millisecondsSince(t0) }
        return try smear.render(previous: previous, current: current, next: next,
                                flowToPrevious: toPrevious, flowToNext: toNext,
                                blurAmount: Double(effective), samples: min(max(samples, 1), 64),
                                timeout: deadline.remaining)
    }

    /// Motion analysis between two frames, `earlier` to `later` (forward: earlier to later, backward: later to
    /// earlier), with the same size/format checks and the same limit as `blurSync`. Same thread-safety rule:
    /// the caller holds a lock. On timeout it throws `processingFailed("timeout")` and `inFlight` stays true
    /// until the late completion has fired.
    public func flowSync(from earlier: CVPixelBuffer, to later: CVPixelBuffer, timeout: TimeInterval) throws -> FlowPair {
        try checkFrames([earlier, later])
        guard !inFlight else {
            throw BlurEngineError.processingFailed("engine busy (timed-out call still running)")
        }
        return try flow.flowSync(from: earlier, to: later, timeout: timeout)
    }

    /// Renders with `flowToPrevious = flowFromPrevious?.swapped` and `flowToNext` as given. Byte-equal to
    /// `blurSync` when `flowFromPrevious = flowSync(current -> previous).swapped` and
    /// `flowToNext = flowSync(current -> next)` (plumbing only: whether `flowSync(previous -> current)` may
    /// stand in for `flowSync(current -> previous).swapped` is a property of VideoToolbox, judged by
    /// `fmbbench swapcheck` on real frames). Same size/format/clamp/copy rules and timeout as `blurSync`.
    ///
    /// `output` nil: the picture goes into a new buffer. Otherwise it must be width x height 64RGBAHalf (else
    /// this throws before anything runs); the picture is written into it, also on the copy path, and that same
    /// object is returned. After a timeout the late GPU work may still write into it: the caller keeps it out
    /// of any pool until `inFlight` is false.
    public func renderSync(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                           flowFromPrevious: FlowPair?, flowToNext: FlowPair?,
                           amount: Float, samples: Int = 16, timeout: TimeInterval = 10,
                           output: CVPixelBuffer? = nil) throws -> CVPixelBuffer {
        try checkFrames([current, previous, next].compactMap { $0 })
        if let output { try checkFrames([output], what: "output") }
        guard !inFlight else {
            throw BlurEngineError.processingFailed("engine busy (timed-out call still running)")
        }
        let effective: Float = amount.isFinite ? min(max(amount, 0), 2) : 0
        if effective <= 0 || (previous == nil && next == nil) {
            if let output { return try Self.copy(current, into: output) }
            return try Self.copy(current)
        }
        return try smear.render(previous: previous, current: current, next: next,
                                flowToPrevious: flowFromPrevious?.swapped, flowToNext: flowToNext,
                                blurAmount: Double(effective), samples: min(max(samples, 1), 64),
                                deadline: Deadline(seconds: timeout), output: output)
    }

    private func checkFrames(_ frames: [CVPixelBuffer], what: String = "frame") throws {
        for frame in frames {
            guard CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height else {
                throw BlurEngineError.unsupportedSize(width: CVPixelBufferGetWidth(frame),
                                                      height: CVPixelBufferGetHeight(frame))
            }
            guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_64RGBAHalf else {
                throw BlurEngineError.processingFailed("\(what) is not 64RGBAHalf")
            }
        }
    }

    private static func copy(_ src: CVPixelBuffer) throws -> CVPixelBuffer {
        try copy(src, into: try PixelBuffers.make(width: CVPixelBufferGetWidth(src), height: CVPixelBufferGetHeight(src)))
    }

    /// Copies the picture of `src` into `dst` (same size) and returns `dst`.
    private static func copy(_ src: CVPixelBuffer, into dst: CVPixelBuffer) throws -> CVPixelBuffer {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else {
            throw BlurEngineError.processingFailed("pixel buffer is not mapped")
        }
        let sStride = CVPixelBufferGetBytesPerRow(src), dStride = CVPixelBufferGetBytesPerRow(dst)
        let rowBytes = CVPixelBufferGetWidth(src) * 8
        for y in 0..<CVPixelBufferGetHeight(src) {
            memcpy(d + y * dStride, s + y * sStride, min(rowBytes, sStride, dStride))
        }
        return dst
    }
}
