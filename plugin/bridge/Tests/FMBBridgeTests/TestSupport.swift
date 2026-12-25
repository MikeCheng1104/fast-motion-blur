import BlurEngine
import CFMB
import CoreVideo
import Foundation
import XCTest
@testable import FMBBridge

/// A host picture in memory the way the plugin sees it, with guard bytes before and after.
/// `rowBytes` may be padded or negative (row 0 then sits at the highest address).
final class HostBuf: @unchecked Sendable {
    static let guardBytes = 512
    let width: Int, height: Int, format: Int32, rowBytes: Int
    private let start: UnsafeMutableRawPointer
    private let total: Int
    let pitch: Int
    var bpp: Int { format == Int32(FMB_FORMAT_BGRA8.rawValue) ? 4 : 16 }
    var img: fmb_image
    /// Stable address of `img` for the C calls (a `&img` access would be an exclusive access, and several
    /// threads read the same picture).
    private let imgPtr = UnsafeMutablePointer<fmb_image>.allocate(capacity: 1)

    init(width: Int, height: Int, format: Int32, pad: Int = 0, negative: Bool = false) {
        self.width = width; self.height = height; self.format = format
        let b = format == Int32(FMB_FORMAT_BGRA8.rawValue) ? 4 : 16
        pitch = width * b + pad
        rowBytes = negative ? -pitch : pitch
        total = Self.guardBytes * 2 + pitch * height
        start = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 64)
        memset(start, 0xA5, Self.guardBytes)
        memset(start + Self.guardBytes, 0x5A, pitch * height)
        memset(start + Self.guardBytes + pitch * height, 0xA5, Self.guardBytes)
        let row0 = negative ? start + Self.guardBytes + (height - 1) * pitch : start + Self.guardBytes
        img = fmb_image(data: row0, width: Int32(width), height: Int32(height), rowBytes: Int32(rowBytes), format: format)
        imgPtr.initialize(to: img)
    }
    deinit { start.deallocate(); imgPtr.deallocate() }

    func rowPtr(_ y: Int) -> UnsafeMutableRawPointer { img.data! + y * rowBytes }

    /// Channels as (b, g, r, a) in 0...1.
    func get(_ x: Int, _ y: Int) -> [Double] {
        let p = rowPtr(y)
        if format == Int32(FMB_FORMAT_BGRA8.rawValue) {
            return (0..<4).map { Double(p.load(fromByteOffset: x * 4 + $0, as: UInt8.self)) / 255 }
        }
        return (0..<4).map { Double(p.loadUnaligned(fromByteOffset: x * 16 + $0 * 4, as: Float.self)) }
    }

    func set(_ x: Int, _ y: Int, _ v: [Double]) {
        let p = rowPtr(y)
        if format == Int32(FMB_FORMAT_BGRA8.rawValue) {
            for c in 0..<4 { p.storeBytes(of: UInt8(max(0, min(255, (v[c] * 255).rounded()))), toByteOffset: x * 4 + c, as: UInt8.self) }
        } else {
            for c in 0..<4 { p.storeBytes(of: Float(v[c]), toByteOffset: x * 16 + c * 4, as: Float.self) }
        }
    }

    /// Textured picture that moves with `frame`.
    func fillPan(frame: Int, dx: Int = 6, dy: Int = 2) {
        for y in 0..<height {
            for x in 0..<width {
                let cx = (x + frame * dx) / 8, cy = (y + frame * dy) / 8
                var h = UInt32(truncatingIfNeeded: cx &* 73856093 ^ cy &* 19349663)
                h = (h ^ (h >> 13)) &* 1274126177
                let r = Double(h & 255) / 255, g = Double((h >> 8) & 255) / 255, b = Double((h >> 16) & 255) / 255
                set(x, y, [b, g, r, 1])
            }
        }
    }

    /// The same picture as `fillPan` (8-bit only), written straight into the rows: fast enough for 2560x1440.
    func fillPanFast(frame: Int, dx: Int = 6, dy: Int = 2) {
        precondition(format == Int32(FMB_FORMAT_BGRA8.rawValue))
        for y in 0..<height {
            let p = rowPtr(y)
            for x in 0..<width {
                let cx = (x + frame * dx) / 8, cy = (y + frame * dy) / 8
                var h = UInt32(truncatingIfNeeded: cx &* 73856093 ^ cy &* 19349663)
                h = (h ^ (h >> 13)) &* 1274126177
                // The 8-bit values fillPan would store: round(255 * (n / 255)) = n.
                p.storeBytes(of: UInt8(truncatingIfNeeded: h >> 16), toByteOffset: x * 4, as: UInt8.self)
                p.storeBytes(of: UInt8(truncatingIfNeeded: h >> 8), toByteOffset: x * 4 + 1, as: UInt8.self)
                p.storeBytes(of: UInt8(truncatingIfNeeded: h), toByteOffset: x * 4 + 2, as: UInt8.self)
                p.storeBytes(of: 255, toByteOffset: x * 4 + 3, as: UInt8.self)
            }
        }
    }

    /// Fills with random 8-bit-exact values (and, for floats, values on the 8-bit grid plus overshoot).
    func fillRandom(seed: UInt64, floats: Bool = false) {
        var s = seed &* 6364136223846793005 &+ 1442695040888963407
        func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s >> 33 }
        for y in 0..<height {
            let p = rowPtr(y)
            if format == Int32(FMB_FORMAT_BGRA8.rawValue) {
                for i in 0..<(width * 4) { p.storeBytes(of: UInt8(truncatingIfNeeded: next()), toByteOffset: i, as: UInt8.self) }
            } else {
                for i in 0..<(width * 4) {
                    let f: Float = floats ? Float(Double(next() % 4001) / 1000.0) - 0.0 : Float(next() % 256) / 255
                    p.storeBytes(of: f, toByteOffset: i * 4, as: Float.self)
                }
            }
        }
    }

    func guardsIntact() -> Bool {
        for i in 0..<Self.guardBytes where start.load(fromByteOffset: i, as: UInt8.self) != 0xA5 { return false }
        let tail = start + Self.guardBytes + pitch * height
        for i in 0..<Self.guardBytes where tail.load(fromByteOffset: i, as: UInt8.self) != 0xA5 { return false }
        return true
    }

    /// All bytes of the allocation, to see that nothing changed.
    func bytes() -> [UInt8] { Array(UnsafeBufferPointer(start: start.assumingMemoryBound(to: UInt8.self), count: total)) }

    func withImage<T>(_ body: (UnsafePointer<fmb_image>) -> T) -> T { body(UnsafePointer(imgPtr)) }

    var host: HostImage { HostImage.make(UnsafePointer(imgPtr))! }
}

func psnr(_ a: HostBuf, _ b: HostBuf) -> Double {
    precondition(a.width == b.width && a.height == b.height)
    var sum = 0.0, n = 0.0
    for y in 0..<a.height {
        for x in 0..<a.width {
            let p = a.get(x, y), q = b.get(x, y)
            for c in 0..<3 { let d = p[c] - q[c]; sum += d * d; n += 1 }
        }
    }
    let mse = sum / n
    return mse == 0 ? 200 : 10 * log10(1 / mse)
}

func call(_ cur: HostBuf, prev: HostBuf?, next: HostBuf?, amount: Float = 1.5, out: HostBuf,
          main: Bool = false) -> Int32 {
    cur.withImage { c in
        out.withImage { o in
            func with<R>(_ b: HostBuf?, _ body: (UnsafePointer<fmb_image>?) -> R) -> R {
                guard let b else { return body(nil) }
                return b.withImage { body($0) }
            }
            return with(prev) { p in with(next) { n in fmbBlur(c, p, n, amount, o, main ? 1 : 0) } }
        }
    }
}

final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var threads: [Thread] = []
    func deinitFired() { lock.lock(); count += 1; threads.append(Thread.current); lock.unlock() }
    var deinits: Int { lock.lock(); defer { lock.unlock() }; return count }
    var deinitThreads: [Thread] { lock.lock(); defer { lock.unlock() }; return threads }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ x: Bool) { lock.lock(); v = x; lock.unlock() }
}

/// A tiny flow pair (2x2) for the fake engines: the bridge only passes it on.
func makeTinyFlowPair() throws -> FlowPair {
    func one() throws -> CVPixelBuffer {
        var b: CVPixelBuffer?
        let st = CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_TwoComponent16Half, nil, &b)
        guard st == kCVReturnSuccess, let b else { throw BlurEngineError.processingFailed("tiny flow buffer") }
        return b
    }
    return FlowPair(forward: try one(), backward: try one(), scaleX: 8, scaleY: 8)
}

/// Hangs the way a stuck VideoToolbox / GPU call does: the in-flight flag is set until `release` is signalled
/// (the late completion does not hold the engine, like the real one), and the caller gives up after `timeout`.
private func hangLikeTheRealEngine(flag: Flag, release: DispatchSemaphore, timeout: TimeInterval) throws {
    flag.set(true)
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { release.wait(); flag.set(false); finished.signal() }
    if finished.wait(timeout: .now() + timeout) == .success { return }
    throw BlurEngineError.processingFailed("timeout")
}

/// Copies the picture of one 64RGBAHalf buffer into another of the same size (what the real engine does on
/// its copy path, and what `.instant` does into a given output buffer).
func copyHalfPicture(from src: CVPixelBuffer, to dst: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(src, .readOnly)
    CVPixelBufferLockBaseAddress(dst, [])
    defer { CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(src, .readOnly) }
    guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else { return }
    let ss = CVPixelBufferGetBytesPerRow(src), ds = CVPixelBufferGetBytesPerRow(dst)
    for y in 0..<min(CVPixelBufferGetHeight(src), CVPixelBufferGetHeight(dst)) {
        memcpy(d + y * ds, s + y * ss, min(CVPixelBufferGetWidth(src), CVPixelBufferGetWidth(dst)) * 8)
    }
}

/// An engine that can be told to take its time or to hang, for the safety tests. Every bridge call that reaches
/// the engine calls `renderSync` once (also on the copy path), so `.sleep`, `.hang` and `.failWhen` act there,
/// once per bridge call. `flowSync` returns a tiny pair at once, except in `.flowHang`, which hangs there instead.
final class FakeEngine: BlurringEngine, @unchecked Sendable {
    enum Mode {
        case instant, sleep(TimeInterval), hang(release: DispatchSemaphore), failWhen(Flag, String)
        case flowHang(release: DispatchSemaphore)
        /// The first `renderSync` waits (at most 5 s) for the semaphore; later ones return at once.
        case waitFirst(DispatchSemaphore)
    }
    let width: Int, height: Int
    let mode: Mode
    let probe: Probe
    private let flag = Flag()
    var inFlight: Bool { flag.value }
    let entered = DispatchSemaphore(value: 0)
    private let seenLock = NSLock()
    private var seen: [ObjectIdentifier] = []
    private var renders = 0
    /// Every buffer `renderSync` was handed (current, previous, next, output), in order.
    var seenBuffers: [ObjectIdentifier] { seenLock.lock(); defer { seenLock.unlock() }; return seen }

    init(width: Int, height: Int, mode: Mode, probe: Probe) {
        self.width = width; self.height = height; self.mode = mode; self.probe = probe
    }
    deinit { probe.deinitFired() }

    func flowSync(from earlier: CVPixelBuffer, to later: CVPixelBuffer, timeout: TimeInterval) throws -> FlowPair {
        if case .flowHang(let release) = mode {
            entered.signal()
            try hangLikeTheRealEngine(flag: flag, release: release, timeout: timeout)
        }
        return try makeTinyFlowPair()
    }

    func renderSync(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                    flowFromPrevious: FlowPair?, flowToNext: FlowPair?,
                    amount: Float, samples: Int, timeout: TimeInterval, output: CVPixelBuffer?) throws -> CVPixelBuffer {
        seenLock.lock()
        for b in [current, previous, next, output].compactMap({ $0 }) { seen.append(ObjectIdentifier(b)) }
        renders += 1
        let first = renders == 1
        seenLock.unlock()
        switch mode {
        case .instant, .flowHang:
            if case .instant = mode { entered.signal() }
            if case .instant = mode, let output { copyHalfPicture(from: current, to: output); return output }
            return current
        case .waitFirst(let gate):
            entered.signal()
            if first { _ = gate.wait(timeout: .now() + 5) }
            if let output { copyHalfPicture(from: current, to: output); return output }
            return current
        case .failWhen(let flag, let message):
            entered.signal()
            // An ordinary engine error (not a timeout) while the flag is set, like the flow gate's "flow request busy".
            if flag.value { throw BlurEngineError.processingFailed(message) }
            return current
        case .sleep(let t):
            entered.signal()
            Thread.sleep(forTimeInterval: t)
            return current
        case .hang(let release):
            entered.signal()
            try hangLikeTheRealEngine(flag: flag, release: release, timeout: timeout)
            return current
        }
    }
}

/// What the counting engines of one test share: how many flows were asked for (per frame width), the contents
/// of the frames in the order the engine lock was held, and an optional hang switch for `flowSync`.
final class FlowCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var perWidth: [Int: Int] = [:]
    private var rendered: [FrameFingerprint] = []
    /// While true, the next `flowSync` hangs (until `release` is signalled).
    let hangFlows = Flag()
    let release = DispatchSemaphore(value: 0)
    var flowSleep: TimeInterval = 0

    func noteFlow(width: Int) { lock.lock(); perWidth[width, default: 0] += 1; lock.unlock() }
    func noteRender(_ f: FrameFingerprint) { lock.lock(); rendered.append(f); lock.unlock() }
    func flows(width: Int) -> Int { lock.lock(); defer { lock.unlock() }; return perWidth[width, default: 0] }
    var totalFlows: Int { lock.lock(); defer { lock.unlock() }; return perWidth.values.reduce(0, +) }
    var renderOrder: [FrameFingerprint] { lock.lock(); defer { lock.unlock() }; return rendered }
}

/// Counts `flowSync` calls, returns tiny pairs and renders by returning `current`.
final class CountingFlowEngine: BlurringEngine, @unchecked Sendable {
    let width: Int, height: Int
    let counter: FlowCounter
    private let flag = Flag()
    var inFlight: Bool { flag.value }

    init(width: Int, height: Int, counter: FlowCounter) { self.width = width; self.height = height; self.counter = counter }

    func flowSync(from earlier: CVPixelBuffer, to later: CVPixelBuffer, timeout: TimeInterval) throws -> FlowPair {
        counter.noteFlow(width: width)
        if counter.hangFlows.value { try hangLikeTheRealEngine(flag: flag, release: counter.release, timeout: timeout) }
        if counter.flowSleep > 0 { Thread.sleep(forTimeInterval: counter.flowSleep) }
        return try makeTinyFlowPair()
    }

    func renderSync(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                    flowFromPrevious: FlowPair?, flowToNext: FlowPair?,
                    amount: Float, samples: Int, timeout: TimeInterval, output: CVPixelBuffer?) throws -> CVPixelBuffer {
        if let f = try? FrameConvert.fingerprint(current) { counter.noteRender(f) }
        return current
    }
}

/// Where two pictures differ: rows (and 64-row chunks) with a large difference, for failure messages.
func diffMap(_ a: HostBuf, _ b: HostBuf) -> String {
    var rows: [Int] = []
    var cols: [Int: Int] = [:]
    for y in 0..<a.height {
        var worst = 0.0
        for x in 0..<a.width {
            let p = a.get(x, y), q = b.get(x, y)
            let d = (0..<3).map { abs(p[$0] - q[$0]) }.max()!
            worst = max(worst, d)
            if d > 0.15 { cols[x / 32, default: 0] += 1 }
        }
        if worst > 0.15 { rows.append(y) }
    }
    let chunks = Dictionary(grouping: rows, by: { $0 / 64 }).mapValues { $0.count }.sorted { $0.key < $1.key }
    return "rows with big diff: \(rows.count) of \(a.height), per 64-row chunk \(chunks), per 32-col band \(cols.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" })"
}

final class ThreadList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Thread] = []
    func addCurrent() { lock.lock(); items.append(Thread.current); lock.unlock() }
    func contains(_ t: Thread) -> Bool { lock.lock(); defer { lock.unlock() }; return items.contains { $0 === t } }
}

extension Registry.Config {
    /// The configuration of the tests written for 4 admitted threads and a pool of 20: since the slot count follows
    /// the Mac's memory, a test that relies on 4 must say so, whatever Mac it runs on.
    static func fourSlots() -> Registry.Config {
        var c = Registry.Config()
        c.admissionSlots = 4
        return c
    }
}
