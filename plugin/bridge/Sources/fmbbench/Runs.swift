import CFMB
import CryptoKit
import FMBBridge
import Foundation

enum RunOrder { case inOrder, shuffled, shared(threads: Int) }
enum InputKind { case f32, u8, mixed }   // mixed: current and out 32f, prev and next 8-bit

struct RunSpec {
    let name: String
    let order: RunOrder
    let inputs: InputKind
    let onMainThread: Bool
    let distance: Int
    let nilEnds: Bool
}

let all32fNames = ["inorder", "shuffled", "threads32", "mainthread"]

let allRuns: [RunSpec] = [
    RunSpec(name: "inorder", order: .inOrder, inputs: .f32, onMainThread: false, distance: 1, nilEnds: false),
    RunSpec(name: "shuffled", order: .shuffled, inputs: .f32, onMainThread: false, distance: 1, nilEnds: false),
    RunSpec(name: "threads32", order: .shared(threads: 32), inputs: .f32, onMainThread: false, distance: 1, nilEnds: false),
    RunSpec(name: "mainthread", order: .inOrder, inputs: .f32, onMainThread: true, distance: 1, nilEnds: false),
    RunSpec(name: "inorder-8u", order: .inOrder, inputs: .u8, onMainThread: false, distance: 1, nilEnds: false),
    RunSpec(name: "ends-nil", order: .inOrder, inputs: .f32, onMainThread: false, distance: 1, nilEnds: true),
    RunSpec(name: "distance2", order: .inOrder, inputs: .f32, onMainThread: false, distance: 2, nilEnds: false),
    RunSpec(name: "mixed-8u", order: .inOrder, inputs: .mixed, onMainThread: false, distance: 1, nilEnds: false),
]

struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

let byteToFloat: [Float] = (0..<256).map { Float($0) / 255 }

/// One worker thread's four host buffers (prev, cur, next, out), allocated once per run.
final class WorkerBuffers: @unchecked Sendable {
    let frames: DecodedFrames
    let inputs: InputKind
    let w: Int, h: Int
    private var f32: [HostBuffer?] = [nil, nil, nil]      // prev, cur, next
    private var loaded: [Int] = [-1, -1, -1]
    let out: HostBuffer
    let outIs8: Bool

    init(frames: DecodedFrames, inputs: InputKind) {
        self.frames = frames
        self.inputs = inputs
        w = frames.width; h = frames.height
        let roles32: [Bool]
        switch inputs {
        case .f32: roles32 = [true, true, true]
        case .u8: roles32 = [false, false, false]
        case .mixed: roles32 = [false, true, false]
        }
        for r in 0..<3 where roles32[r] { f32[r] = HostBuffer(byteCount: w * h * 16) }
        outIs8 = inputs == .u8
        out = HostBuffer(byteCount: w * h * (outIs8 ? 4 : 16))
    }

    /// The image description of role r (0 prev, 1 cur, 2 next) holding frame `index`.
    func image(role r: Int, frame index: Int) -> fmb_image {
        let pitch = w * 4
        if let buf = f32[r] {
            if loaded[r] != index {
                let src = frames.storageBase(index).assumingMemoryBound(to: UInt8.self)
                let dst = buf.base.assumingMemoryBound(to: Float.self)
                let n = w * h * 4
                byteToFloat.withUnsafeBufferPointer { lut in
                    for k in 0..<n { dst[k] = lut[Int(src[k])] }
                }
                loaded[r] = index
            }
            return fmb_image(data: buf.base + (h - 1) * w * 16, width: Int32(w), height: Int32(h),
                             rowBytes: Int32(-(w * 16)), format: Int32(FMB_FORMAT_BGRA32F.rawValue))
        }
        return fmb_image(data: frames.row0(index), width: Int32(w), height: Int32(h),
                         rowBytes: Int32(-pitch), format: Int32(FMB_FORMAT_BGRA8.rawValue))
    }

    func outImage() -> fmb_image {
        let bpp = outIs8 ? 4 : 16
        return fmb_image(data: out.base + (h - 1) * w * bpp, width: Int32(w), height: Int32(h),
                         rowBytes: Int32(-(w * bpp)), format: Int32(outIs8 ? FMB_FORMAT_BGRA8.rawValue : FMB_FORMAT_BGRA32F.rawValue))
    }

    /// SHA-256 over output rows y = 0...h-1 in the host's row order (data + y * rowBytes).
    func outputHash() -> String {
        let bpp = outIs8 ? 4 : 16
        let rowBytes = w * bpp
        var hasher = SHA256()
        let row0 = out.base + (h - 1) * rowBytes
        for y in 0..<h {
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: row0 - y * rowBytes, count: rowBytes))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Milliseconds the bench spent loading host buffers (8-bit to float) in its last `call`: bench work,
    /// not plugin work, but it sits inside the wall time of a run.
    private(set) var lastLoadMs = 0.0

    func call(spec: RunSpec, index i: Int, n: Int, amount: Float, onMainThread: Bool) -> Int32 {
        // Like the effect: a place in the queue before the neighbours are fetched, given back after the call.
        var ticket: UInt64 = 0
        let admitStatus = fmbAdmit(Int32(w), Int32(h), onMainThread ? 1 : 0, &ticket)
        guard admitStatus == FMB_OK.rawValue else { return admitStatus }
        if ticket != 0 { GateWatch.shared.entered() }
        defer {
            if ticket != 0 { GateWatch.shared.leaving() }
            fmbLeave(ticket)
        }
        let loadStart = DispatchTime.now().uptimeNanoseconds
        let hasPrev = !(spec.nilEnds && i == 0)
        let hasNext = !(spec.nilEnds && i == n - 1)
        var cur = image(role: 1, frame: i)
        var prev = hasPrev ? image(role: 0, frame: max(i - spec.distance, 0)) : fmb_image()
        var next = hasNext ? image(role: 2, frame: min(i + spec.distance, n - 1)) : fmb_image()
        var dst = outImage()
        lastLoadMs = Double(DispatchTime.now().uptimeNanoseconds &- loadStart) / 1e6
        return withUnsafePointer(to: &cur) { c in
            withUnsafePointer(to: &prev) { p in
                withUnsafePointer(to: &next) { nx in
                    withUnsafePointer(to: &dst) { o in
                        fmbBlur(c, hasPrev ? p : nil, hasNext ? nx : nil, amount, o, onMainThread ? 1 : 0)
                    }
                }
            }
        }
    }
}

/// How many calls are inside the admission gate at once (a slot held), and the largest number seen.
final class GateWatch: @unchecked Sendable {
    static let shared = GateWatch()
    private let lock = NSLock()
    private var inside = 0
    private var peak = 0
    func entered() { lock.lock(); inside += 1; peak = max(peak, inside); lock.unlock() }
    func leaving() { lock.lock(); inside -= 1; lock.unlock() }
    func reset() { lock.lock(); peak = inside; lock.unlock() }
    var largest: Int { lock.lock(); defer { lock.unlock() }; return peak }
}

struct RunResult {
    let hashes: [String]            // index order
    let seconds: Double
    let baselineMB: Double
    let bridgePeakMB: Double
}

/// A shared, lock-protected state of one run.
final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private(set) var hashes: [String]
    private(set) var failure: (status: Int32, frame: Int)?
    init(n: Int) { hashes = Array(repeating: "", count: n) }
    func take(_ n: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if failure != nil || nextIndex >= n { return nil }
        nextIndex += 1
        return nextIndex - 1
    }
    func store(_ i: Int, _ hash: String) { lock.lock(); hashes[i] = hash; lock.unlock() }
    func fail(_ status: Int32, _ frame: Int) { lock.lock(); if failure == nil { failure = (status, frame) }; lock.unlock() }
    var failed: Bool { lock.lock(); defer { lock.unlock() }; return failure != nil }
}

/// Runs a closure on a new Thread and waits for it (the process main thread never renders).
func onSpawnedThread(_ body: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    let t = Thread { body(); done.signal() }
    t.stackSize = 8 << 20
    t.start()
    done.wait()
}

func shuffledOrder(_ n: Int) -> [Int] {
    var order = Array(0..<n)
    var rng = SplitMix64(state: 42)
    var i = n - 1
    while i > 0 {
        let j = Int(rng.next() % UInt64(i + 1))
        order.swapAt(i, j)
        i -= 1
    }
    return order
}

/// The per-call `fmb_last_timing` records (and the bench's own load time) of a timing run.
final class TimingCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var records: [fmb_timing] = []
    private(set) var loadMs: [Double] = []
    func add(_ t: fmb_timing, loadMs l: Double) { lock.lock(); records.append(t); loadMs.append(l); lock.unlock() }
}

/// With `hash` false the output is not hashed (a timing run measures the plugin, not SHA-256).
func performRun(_ spec: RunSpec, frames: DecodedFrames, amount: Float, hash: Bool = true,
                timings: TimingCollector? = nil) -> Result<RunResult, BenchError> {
    let n = frames.count
    let threadCount: Int
    switch spec.order {
    case .inOrder, .shuffled: threadCount = 1
    case .shared(let t): threadCount = t
    }
    let workers = (0..<threadCount).map { _ in WorkerBuffers(frames: frames, inputs: spec.inputs) }

    // Fresh engine: shut down, wait, warm up with frame 0 until it answers FMB_OK (not timed, discarded).
    fmbShutdown()
    usleep(1_100_000)
    let warm = workers[0]
    let warmStatus = Atomic32()
    onSpawnedThread {
        var status: Int32 = -99
        for _ in 0..<30 {
            status = warm.call(spec: spec, index: 0, n: n, amount: amount, onMainThread: false)
            if status == 0 { break }
            usleep(100_000)
        }
        warmStatus.set(status)
    }
    guard warmStatus.value == 0 else { return .failure(.msg("warm-up did not reach FMB_OK (last status \(warmStatus.value))")) }

    let order: [Int]
    switch spec.order {
    case .shuffled: order = shuffledOrder(n)
    default: order = Array(0..<n)
    }
    let state = RunState(n: n)
    let counter = Counter()
    let group = DispatchGroup()
    let sampler = FootprintSampler()
    sampler.start()
    let t0 = DispatchTime.now()
    for t in 0..<threadCount {
        group.enter()
        let worker = workers[t]
        let thread = Thread {
            defer { group.leave() }
            while !state.failed {
                let slot: Int
                if case .shared = spec.order {
                    guard let s = state.take(n) else { break }
                    slot = s
                } else {
                    slot = counter.next()
                    if slot >= n { break }
                }
                let i = order[slot]
                let status = worker.call(spec: spec, index: i, n: n, amount: amount, onMainThread: spec.onMainThread)
                if status != 0 { state.fail(status, i); break }
                if let timings {
                    var t = fmb_timing()
                    fmbLastTiming(&t)
                    timings.add(t, loadMs: worker.lastLoadMs)
                }
                if hash { state.store(i, worker.outputHash()) }
            }
        }
        thread.stackSize = 8 << 20
        thread.start()
    }
    group.wait()
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
    let mem = sampler.stop()
    if let f = state.failure { return .failure(.msg("status \(f.status) at frame \(f.frame)")) }
    return .success(RunResult(hashes: state.hashes, seconds: seconds, baselineMB: mem.baselineMB, bridgePeakMB: mem.bridgePeakMB))
}

final class Atomic32: @unchecked Sendable {
    private let lock = NSLock()
    private var v: Int32 = 0
    func set(_ x: Int32) { lock.lock(); v = x; lock.unlock() }
    var value: Int32 { lock.lock(); defer { lock.unlock() }; return v }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var v = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; v += 1; return v - 1 }
}
