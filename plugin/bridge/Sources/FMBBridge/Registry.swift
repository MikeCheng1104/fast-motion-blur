import BlurEngine
import CFMB
import CoreVideo
import Foundation

// Engines per frame size, the list of retired engines, the pass-through counter and the speed history.
//
// Lock order: the registry lock is held for lookups and bookkeeping only, never while waiting for anything;
// then an engine entry's lock. The registry lock is taken while holding an entry lock only in `retire`,
// `release` and `acquire`, which wait for nothing. The one time an entry lock is taken while the registry
// lock is held is for an entry nobody else knows yet (`acquire`).

/// What the registry needs from an engine. `SharedBlurEngine` is the real one; tests bring their own.
protocol BlurringEngine: AnyObject {
    var width: Int { get }
    var height: Int { get }
    var inFlight: Bool { get }
    /// The motion analysis from the earlier frame to the later one.
    func flowSync(from earlier: CVPixelBuffer, to later: CVPixelBuffer, timeout: TimeInterval) throws -> FlowPair
    /// Renders with ready flow pairs (`flowFromPrevious` is the pair previous -> current, `flowToNext` the
    /// pair current -> next). Called once per bridge call that reaches the engine, also on the copy path.
    /// `output`, when given, receives the picture and is the buffer returned.
    func renderSync(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                    flowFromPrevious: FlowPair?, flowToNext: FlowPair?,
                    amount: Float, samples: Int, timeout: TimeInterval, output: CVPixelBuffer?) throws -> CVPixelBuffer
}

extension SharedBlurEngine: BlurringEngine {}

struct SizeKey: Hashable, Sendable {
    let width: Int
    let height: Int
}

/// One engine with its lock, its pool of conversion buffers and its flow cache.
final class EngineEntry: @unchecked Sendable {
    let key: SizeKey
    /// Held while the engine runs (flows, smear), and for the whole of a call on the main thread. A render
    /// thread converts into and out of the pooled buffers outside it.
    let lock = FairLock()
    // Guarded by `lock`:
    var engine: BlurringEngine?
    var dead = false
    /// Motion analyses kept between calls (at most 64 pairs). Read and written only under `lock`.
    let flows: FlowCache
    // Guarded by `poolLock` (held only for the list operation, never while converting or calling the engine):
    private let poolLock = NSLock()
    private var pool: [CVPixelBuffer] = []
    private var allocated = 0
    /// Set when the entry is marked dead: nothing is pooled any more (see `closePool`).
    private var poolClosed = false
    // Guarded by the registry lock:
    var users = 0
    var lastUsed: UInt64 = 0
    var retired = false
    var timedOut = false
    /// When the sweep first saw the late completion done; the engine is let go a grace period later.
    var quietSince: UInt64?

    /// Buffers the pool keeps at most (a retention cap only; see `Registry.poolCap(forSlots:)`).
    let poolCap: Int

    init(key: SizeKey, flowCacheCapacity: Int = FlowCache.capacity, poolCap: Int = Registry.poolCap(forSlots: 4)) {
        self.key = key
        self.poolCap = poolCap
        flows = FlowCache(capacity: flowCacheCapacity)
    }

    /// A conversion buffer of the engine's size: one from the pool, else a new one.
    func takeBuffer() throws -> CVPixelBuffer {
        poolLock.lock()
        if let b = pool.popLast() { poolLock.unlock(); return b }
        allocated += 1
        poolLock.unlock()
        return try PixelBuffers.make(width: key.width, height: key.height)
    }

    /// Gives buffers back (at most `poolCap` are kept per size; the rest are dropped).
    func giveBack(_ buffers: [CVPixelBuffer]) {
        poolLock.lock(); defer { poolLock.unlock() }
        guard !poolClosed else { return }
        for b in buffers where pool.count < poolCap { pool.append(b) }
    }

    /// Empties the pool and keeps it empty: later `giveBack` calls drop their buffers. Used when the entry is
    /// marked dead, so the queued calls that find it dead do not refill a pool nobody will use again (the stuck
    /// call's own buffers were never pooled, so nothing dropped here can still be in use).
    func closePool() {
        poolLock.lock()
        poolClosed = true
        let dropped = pool
        pool = []
        poolLock.unlock()
        withExtendedLifetime(dropped) {}
    }

    /// Buffers made so far, pooled or not (tests).
    var allocations: Int { poolLock.lock(); defer { poolLock.unlock() }; return allocated }
    var pooledCount: Int { poolLock.lock(); defer { poolLock.unlock() }; return pool.count }
    var pooledIDs: Set<ObjectIdentifier> { poolLock.lock(); defer { poolLock.unlock() }; return Set(pool.map { ObjectIdentifier($0) }) }
}

final class Registry: @unchecked Sendable {
    struct Config {
        /// How long a render thread waits for an engine's lock. About 40 threads queue for one engine in an
        /// export and a 2560x1440 blur takes 45 to 65 ms, so 2 s left 12 to 44% of the frames unblurred; hence the
        /// longer wait. The wait stays bounded; the main thread never waits.
        var lockTimeout: TimeInterval = 10
        var engineTimeout: TimeInterval = 10
        var maxEngines = 3
        /// A new engine for a size is created at most this often.
        var createInterval: TimeInterval = 1
        /// After a late completion fired, a retired engine is let go this much later.
        var graceAfterCompletion: TimeInterval = 1
        /// Timeouts in one process after which every call passes through.
        var timeoutLimit = 2
        /// Render threads of one frame size that may be inside the effect's checkouts and the blur at once: 4, 8 or
        /// 16 by the Mac's memory (see `Registry.admissionSlots(forPhysicalMemoryBytes:)`).
        var admissionSlots = Registry.admissionSlots(forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
        /// How long a render thread waits for a slot (the main thread and nested renders never wait).
        var admissionTimeout: TimeInterval = 10
        /// Flow pairs kept per engine. Tests set 0 to make every call run its motion analysis.
        var flowCacheCapacity = FlowCache.capacity
    }

    /// Turns (admission slots) per frame size by physical memory: 4 below 24 GiB (a
    /// 16 GB Mac keeps the small memory use), 8 from 24 GiB up to but not including 40 GiB, 16 from 40 GiB. 0 or an
    /// absurd reading (above 16 TiB, far beyond any Mac) gets 4, the safe value.
    static func admissionSlots(forPhysicalMemoryBytes bytes: UInt64) -> Int {
        let gib: UInt64 = 1 << 30
        guard bytes > 0, bytes <= 16 * 1024 * gib else { return 4 }
        if bytes >= 40 * gib { return 16 }
        if bytes >= 24 * gib { return 8 }
        return 4
    }

    /// Buffers the pool of one size keeps at most: 4 (current, previous, next, output) for each admitted render
    /// thread plus 4 for the main thread, i.e. 20 / 36 / 68 for 4 / 8 / 16 slots. A buffer made in an IOSurface costs
    /// 2.38 ms against 0.21 ms from the pool. A retention cap only: it never blocks a call.
    static func poolCap(forSlots slots: Int) -> Int { 4 * (max(slots, 1) + 1) }
    var maxPoolBuffers: Int { Self.poolCap(forSlots: config.admissionSlots) }
    /// Admission gates kept at once (one per frame size in use; an idle one is dropped first).
    static let maxGates = 16
    /// Frames larger than this on a side are not blurred. Per engine at 8192x8192 the pool alone can hold
    /// 20 buffers of 537 MB (about 10.7 GB; 68 with 16 slots), and the flow cache 64 pairs of 8.4 MB (about 537 MB);
    /// at 2560x1440 they are 590 MB and 29.5 MB. The caps count buffers and pairs, not bytes.
    static let maxEngineSide = 8192

    let config: Config
    private let factory: @Sendable (Int, Int) throws -> BlurringEngine

    private let lock = NSLock()
    private var engines: [SizeKey: EngineEntry] = [:]
    private var retired: [EngineEntry] = []
    private var lastCreate: [SizeKey: UInt64] = [:]
    private var timeouts = 0
    /// Set at the first engine timeout of the process: from then on no flow pair is kept or reused.
    private let cachingOff = OneWaySwitch()
    private var passed: UInt64 = 0
    private var noSlot: UInt64 = 0
    // Frames whose neighbour had the same picture (same fingerprint) as the current frame; guarded by `lock`.
    // `samePrev` and `sameNext` include the frames where both were the same.
    private var samePrev: UInt64 = 0, sameNext: UInt64 = 0, sameBoth: UInt64 = 0
    private var clock: UInt64 = 0
    // Admission, all guarded by `lock`. `users` counts the threads that hold or wait for a slot of the
    // gate, or are about to: a gate with no user is idle and may be dropped.
    private struct GateSlot { let gate: FairGate; var users: Int }
    private struct Admitted { let key: SizeKey; let thread: UInt }
    private var gates: [SizeKey: GateSlot] = [:]
    private var tickets: [UInt64: Admitted] = [:]
    private var heldByThread: [UInt: Int] = [:]
    private var nextTicket: UInt64 = 1
    private let releaseQueue = DispatchQueue(label: "com.fastmotionblur.bridge.release")

    init(config: Config = Config(), factory: @escaping @Sendable (Int, Int) throws -> BlurringEngine) {
        self.config = config
        self.factory = factory
    }

    // MARK: - Statistics (also used by the tests)

    var passedThrough: UInt64 { lock.lock(); defer { lock.unlock() }; return passed }
    /// Calls that waited the whole admission limit and went on without a slot (always blur).
    var admittedWithoutSlot: UInt64 { lock.lock(); defer { lock.unlock() }; return noSlot }
    /// Frames with a previous (next) neighbour whose picture equals the current frame's, and frames where both do.
    /// Frames with an absent neighbour are not counted for that side. Counting only.
    var samePictureCounts: (prev: UInt64, next: UInt64, both: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (samePrev, sameNext, sameBoth)
    }
    var liveEngineCount: Int { lock.lock(); defer { lock.unlock() }; return engines.count }
    var retiredCount: Int { lock.lock(); defer { lock.unlock() }; return retired.count }
    var timeoutCount: Int { lock.lock(); defer { lock.unlock() }; return timeouts }

    /// Flow pairs kept for the live engine of a size (0 if there is none). Waits for the engine's lock, at most 5 s.
    func flowCacheCount(width: Int, height: Int) -> Int { flowCacheStats(width: width, height: height).pairs }

    func flowCacheStats(width: Int, height: Int) -> (pairs: Int, bytes: Int) {
        lock.lock()
        let entry = engines[SizeKey(width: width, height: height)]
        lock.unlock()
        guard let entry, entry.lock.lock(before: Date(timeIntervalSinceNow: 5)) else { return (0, 0) }
        defer { entry.lock.unlock() }
        return (entry.flows.count, entry.flows.bytes)
    }

    var gateCount: Int { lock.lock(); defer { lock.unlock() }; return gates.count }

    /// Threads inside and waiting at the gate of a frame size (nil if there is no gate for it).
    func gateState(width: Int, height: Int) -> (holders: Int, waiting: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let slot = gates[SizeKey(width: width, height: height)] else { return nil }
        return (slot.gate.holders, slot.gate.waiting)
    }

    /// Tests only: called after a call's pictures are converted (outside the engine lock on a render thread).
    var testHookAfterConvertIn: (@Sendable () -> Void)?

    /// Entries of a size, live or retired (tests: a timed-out call's buffers sit in a retired entry).
    private func entries(width: Int, height: Int) -> [EngineEntry] {
        lock.lock(); defer { lock.unlock() }
        let key = SizeKey(width: width, height: height)
        var list = retired.filter { $0.key == key }
        if let live = engines[key] { list.append(live) }
        return list
    }

    func pooledBufferCount(width: Int, height: Int) -> Int {
        entries(width: width, height: height).reduce(0) { $0 + $1.pooledCount }
    }

    /// Flow pairs still held by the retired entries of a size (tests: a timed-out entry's cache must be empty).
    /// Waits for each entry's lock, at most 5 s; an entry whose lock is not free is not counted.
    func retiredFlowCacheCount(width: Int, height: Int) -> Int {
        lock.lock()
        let key = SizeKey(width: width, height: height)
        let list = retired.filter { $0.key == key }
        lock.unlock()
        var n = 0
        for e in list where e.lock.lock(before: Date(timeIntervalSinceNow: 5)) {
            n += e.flows.count
            e.lock.unlock()
        }
        return n
    }

    func pooledBufferIDs(width: Int, height: Int) -> Set<ObjectIdentifier> {
        entries(width: width, height: height).reduce(into: Set<ObjectIdentifier>()) { $0.formUnion($1.pooledIDs) }
    }

    func allocationCount(width: Int, height: Int) -> Int {
        entries(width: width, height: height).reduce(0) { $0 + $1.allocations }
    }

    private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private func countPass() { lock.lock(); passed &+= 1; lock.unlock() }

    /// A call that was refused at the C boundary (bad arguments) also counts as not blurred.
    func noteArgsError() { countPass() }

    // MARK: - Admission

    private static func currentThreadID() -> UInt { UInt(bitPattern: pthread_self()) }

    /// Called by the effect before its neighbour checkouts. `FMB_OK` with a ticket: go on, and give the ticket to
    /// `leave` after the last check-in. `FMB_OK` with ticket 0: go on without a slot (the main thread, or a thread
    /// that already holds a slot of any size: a nested render waiting for its own outer render would deadlock).
    /// A wait that runs out the admission limit is also `FMB_OK` with ticket 0 ("Always
    /// blur": an unblurred frame is the worse failure; the memory limit is not applied to that frame); it is counted
    /// in `admittedWithoutSlot`, not in `passedThrough`.
    /// `FMB_PASS_THROUGH` (ticket 0): do not blur and do not check out anything; only for the immediate refusals
    /// (pass-through after 2 timeouts, a side above the limit, no gate available). Always notes the wait for the
    /// timing record (0 when no slot was taken).
    func admit(width: Int, height: Int, onMainThread: Bool) -> (status: Int32, ticket: UInt64) {
        let started = now()
        func done(_ status: Int32, _ ticket: UInt64 = 0, waited: Bool = false) -> (status: Int32, ticket: UInt64) {
            StepTiming.noteAdmitWait(waited ? elapsedMs(from: started) : 0)
            return (status, ticket)
        }
        if onMainThread { return done(FMB_OK.rawValue) }
        guard width > 0, height > 0, width <= Self.maxEngineSide, height <= Self.maxEngineSide else {
            countPass()
            return done(FMB_PASS_THROUGH.rawValue)
        }
        let key = SizeKey(width: width, height: height)
        let me = Self.currentThreadID()

        lock.lock()
        if timeouts >= config.timeoutLimit { passed &+= 1; lock.unlock(); return done(FMB_PASS_THROUGH.rawValue) }
        if (heldByThread[me] ?? 0) > 0 { lock.unlock(); return done(FMB_OK.rawValue) }
        if gates[key] == nil {
            if gates.count >= Self.maxGates { gates = gates.filter { $0.value.users > 0 } }
            // Sixteen sizes all busy at once cannot happen in practice (3 engines); if it did, the 17th passes through.
            if gates.count >= Self.maxGates { passed &+= 1; lock.unlock(); return done(FMB_PASS_THROUGH.rawValue) }
            gates[key] = GateSlot(gate: FairGate(slots: config.admissionSlots), users: 0)
        }
        guard var slot = gates[key] else { lock.unlock(); return done(FMB_PASS_THROUGH.rawValue) }
        slot.users += 1
        gates[key] = slot
        let gate = slot.gate
        lock.unlock()

        let entered = gate.enter(before: Date(timeIntervalSinceNow: config.admissionTimeout))

        lock.lock()
        guard entered else {
            if var s = gates[key], s.gate === gate { s.users -= 1; gates[key] = s }
            noSlot &+= 1
            lock.unlock()
            return done(FMB_OK.rawValue, waited: true)
        }
        let id = nextTicket
        nextTicket = nextTicket == UInt64.max ? 1 : nextTicket + 1
        tickets[id] = Admitted(key: key, thread: me)
        heldByThread[me, default: 0] += 1
        lock.unlock()
        return done(FMB_OK.rawValue, id, waited: true)
    }

    /// Gives a slot back. A ticket of 0, an unknown one and one that was already given back do nothing.
    func leave(ticket: UInt64) {
        guard ticket != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard let t = tickets.removeValue(forKey: ticket) else { return }
        if let n = heldByThread[t.thread] { if n <= 1 { heldByThread[t.thread] = nil } else { heldByThread[t.thread] = n - 1 } }
        if var s = gates[t.key] {
            s.gate.leave()
            s.users -= 1
            gates[t.key] = s
        }
    }

    // MARK: - The blur call

    func blur(current: HostImage, prev: HostImage?, next: HostImage?, amount: Float,
              out: HostImage, onMainThread: Bool) -> Int32 {
        let status = blurInner(current: current, prev: prev, next: next, amount: amount,
                               out: out, onMainThread: onMainThread)
        if status != FMB_OK.rawValue { countPass() }
        return status
    }

    private func blurInner(current: HostImage, prev: HostImage?, next: HostImage?, amount: Float,
                           out: HostImage, onMainThread: Bool) -> Int32 {
        guard current.sameShape(as: out) else { return FMB_ERR_ARGS.rawValue }
        guard amount.isFinite, amount >= 0 else { return FMB_ERR_ARGS.rawValue }
        let key = SizeKey(width: current.width, height: current.height)
        guard key.width <= Self.maxEngineSide, key.height <= Self.maxEngineSide else { return FMB_PASS_THROUGH.rawValue }

        // The registry keeps the strong reference to the entry for as long as this call is counted as a
        // user (it lets an entry go only at users == 0). The render thread holds an unretained reference and
        // no strong one when it is done, so the last reference to an engine is never dropped on a render
        // thread: it goes to the private release queue (see `sweepLocked`).
        guard let (ref, creator) = acquire(key, onMainThread: onMainThread) else { return FMB_PASS_THROUGH.rawValue }
        let status = perform(ref, creator: creator, current: current, prev: prev, next: next, amount: amount,
                             out: out, onMainThread: onMainThread)
        release(ref)
        return status
    }

    /// The pictures of one call, converted into pooled buffers (plus the output buffer the engine writes into).
    private struct Converted {
        var taken: [CVPixelBuffer]
        let cur: CVPixelBuffer
        let prev: CVPixelBuffer?
        let next: CVPixelBuffer?
        let output: CVPixelBuffer
        var fpCur: FrameFingerprint?, fpPrev: FrameFingerprint?, fpNext: FrameFingerprint?
    }

    /// Counts the frame in the same-picture counters when a neighbour's fingerprint equals the current frame's.
    private func noteSamePicture(_ c: Converted) {
        guard let cur = c.fpCur else { return }
        let p = c.fpPrev.map { $0 == cur } ?? false
        let n = c.fpNext.map { $0 == cur } ?? false
        guard p || n else { return }
        StepTiming.update { $0.samePicture = (p ? 1 : 0) | (n ? 2 : 0) }
        lock.lock()
        if p { samePrev &+= 1 }
        if n { sameNext &+= 1 }
        if p && n { sameBoth &+= 1 }
        lock.unlock()
    }

    /// Takes pooled buffers and converts the host pictures into them (and fingerprints them if asked). Needs no
    /// engine lock: the buffers belong to this call alone. On an error the buffers go back to the pool.
    private func convertIn(_ entry: EngineEntry, current: HostImage, prev: HostImage?, next: HostImage?,
                           fingerprint: Bool) throws -> Converted {
        var taken: [CVPixelBuffer] = []
        do {
            let inStart = DispatchTime.now().uptimeNanoseconds
            let cur = try entry.takeBuffer(); taken.append(cur)
            try FrameConvert.toHalf(current, into: cur)
            var p: CVPixelBuffer?, n: CVPixelBuffer?
            if let prev { let b = try entry.takeBuffer(); taken.append(b); try FrameConvert.toHalfResized(prev, into: b); p = b }
            if let next { let b = try entry.takeBuffer(); taken.append(b); try FrameConvert.toHalfResized(next, into: b); n = b }
            let output = try entry.takeBuffer(); taken.append(output)
            var c = Converted(taken: taken, cur: cur, prev: p, next: n, output: output)
            if fingerprint {
                c.fpCur = try FrameConvert.fingerprint(cur)
                if let p { c.fpPrev = try FrameConvert.fingerprint(p) }
                if let n { c.fpNext = try FrameConvert.fingerprint(n) }
            }
            let inMs = elapsedMs(from: inStart)
            StepTiming.update { $0.convertInMs = inMs }
            if fingerprint { noteSamePicture(c) }
            testHookAfterConvertIn?()
            return c
        } catch {
            entry.giveBack(taken)
            throw error
        }
    }

    private func perform(_ ref: Unmanaged<EngineEntry>, creator: Bool, current: HostImage, prev: HostImage?,
                         next: HostImage?, amount: Float, out: HostImage, onMainThread: Bool) -> Int32 {
        let entry = ref.takeUnretainedValue()
        let useFlows = amount > 0 && (prev != nil || next != nil)
        // The pictures of this call, converted before the lock when this is a render thread that has to queue
        // for it (the main thread never waits, and the creator already holds the lock). Their buffers go back to
        // the pool on every path except a timeout.
        var converted: Converted?
        var returnBuffers = true
        defer { if returnBuffers, let c = converted { entry.giveBack(c.taken) } }
        if !creator && !onMainThread {
            // Fingerprints are made whenever flows are used (cachingOff is read once per call, under the lock: if a
            // timeout switched caching off meanwhile, the fingerprints are simply not used).
            do {
                converted = try convertIn(entry, current: current, prev: prev, next: next, fingerprint: useFlows)
            } catch {
                return FMB_ERR_ENGINE.rawValue
            }
        }
        var heldSince = DispatchTime.now().uptimeNanoseconds
        if creator {
            // The entry's lock is already ours; build the engine (about a second the first time).
            do {
                let e = try factory(entry.key.width, entry.key.height)
                guard e.width == entry.key.width, e.height == entry.key.height else { throw ConvertMismatch() }
                entry.engine = e
            } catch {
                entry.dead = true
                entry.lock.unlock()
                retire(entry, timedOut: false)
                return FMB_ERR_ENGINE.rawValue
            }
        } else if onMainThread {
            guard entry.lock.tryLock() else { return FMB_PASS_THROUGH.rawValue }
            heldSince = DispatchTime.now().uptimeNanoseconds
        } else {
            // First come, first served (see FairLock): the wait is bounded by the queue, not by luck.
            let waitSince = heldSince
            guard entry.lock.lock(before: Date(timeIntervalSinceNow: config.lockTimeout)) else {
                StepTiming.update { $0.lockWaitMs = elapsedMs(from: waitSince) }
                return FMB_PASS_THROUGH.rawValue
            }
            heldSince = DispatchTime.now().uptimeNanoseconds
            StepTiming.update { $0.lockWaitMs = elapsedMs(from: waitSince) }
        }
        let lockedAt = heldSince
        var unlocked = false
        func unlockEntry() {
            guard !unlocked else { return }
            unlocked = true
            entry.lock.unlock()
            StepTiming.update { $0.lockHeldMs = elapsedMs(from: lockedAt) }
        }
        defer { unlockEntry() }

        // Somebody else may have found the engine hanging while we waited.
        if entry.dead { return FMB_PASS_THROUGH.rawValue }
        guard let engine = entry.engine else { return FMB_PASS_THROUGH.rawValue }
        if engine.inFlight { return markDead(entry, status: FMB_ERR_TIMEOUT.rawValue) }

        var times = SyncStepTimes.zero
        var computed: Int32 = 0, reused: Int32 = 0
        defer {
            // Also when a step fails: what ran before the error keeps its time and its count.
            let t = times, c = computed, r = reused
            StepTiming.update {
                $0.flowPrevMs = t.flowPrevious; $0.flowNextMs = t.flowNext; $0.smearMs = t.smear
                $0.flowsComputed = c; $0.flowsReused = r
            }
        }
        let result: CVPixelBuffer
        do {
            // Flow pairs are kept only while no engine has timed out in this process (a timed-out request can let
            // the flow gate overlap again, and overlap once produced a wrong flow with no error). Read once.
            let cachingIsOff = cachingOff.isOn
            if cachingIsOff { entry.flows.removeAll() }
            if converted == nil {
                // The main thread and the creator convert here, inside the lock.
                // Fingerprints are made here also when caching is off: they feed the same-picture count.
                converted = try convertIn(entry, current: current, prev: prev, next: next,
                                          fingerprint: useFlows)
            }
            guard let c = converted else { return FMB_ERR_ENGINE.rawValue }
            let cur = c.cur, p = c.prev, n = c.next
            let keep = useFlows && !cachingIsOff && c.fpCur != nil

            // One deadline for every engine call of this bridge call.
            let engineEnd = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(config.engineTimeout, 0) * 1e9)
            func remaining() -> TimeInterval {
                let now = DispatchTime.now().uptimeNanoseconds
                return now >= engineEnd ? 0 : Double(engineEnd - now) / 1e9
            }
            let w = entry.key.width, h = entry.key.height
            var fromPrevious: FlowPair?, toNext: FlowPair?
            if useFlows {
                // Pairs always run from the earlier frame to the later one; the flow towards the previous frame
                // is the swapped pair (the engine swaps `flowFromPrevious` itself).
                if let p {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    defer { times.flowPrevious = elapsedMs(from: t0) }
                    let key = keep ? c.fpPrev.flatMap { a in c.fpCur.map { FlowKey(earlier: a, later: $0, width: w, height: h) } } : nil
                    if let key, let hit = entry.flows.get(key) {
                        fromPrevious = hit; reused += 1
                    } else {
                        let pair = try engine.flowSync(from: p, to: cur, timeout: remaining())
                        if let key { entry.flows.put(key, pair) }
                        fromPrevious = pair; computed += 1
                    }
                }
                if let n {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    defer { times.flowNext = elapsedMs(from: t0) }
                    let key = keep ? c.fpCur.flatMap { a in c.fpNext.map { FlowKey(earlier: a, later: $0, width: w, height: h) } } : nil
                    if let key, let hit = entry.flows.get(key) {
                        toNext = hit; reused += 1
                    } else {
                        let pair = try engine.flowSync(from: cur, to: n, timeout: remaining())
                        if let key { entry.flows.put(key, pair) }
                        toNext = pair; computed += 1
                    }
                }
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            defer { times.smear = elapsedMs(from: t0) }
            result = try engine.renderSync(previous: p, current: cur, next: n, flowFromPrevious: fromPrevious,
                                           flowToNext: toNext, amount: amount, samples: 16, timeout: remaining(),
                                           output: c.output)
        } catch {
            if Self.isTimeout(error) || engine.inFlight {
                // The stuck call still uses the engine and every buffer taken for it (inputs and output): none
                // goes back to the pool, and the engine is kept (retired) until the late completion has fired.
                // Its flow pairs go with it.
                returnBuffers = false
                entry.flows.removeAll()
                return markDead(entry, status: FMB_ERR_TIMEOUT.rawValue)
            }
            return FMB_ERR_ENGINE.rawValue
        }

        // The picture is finished: the engine lock goes before the conversion back to the host's format, so the
        // next thread can start its flows meanwhile.
        unlockEntry()
        do {
            let outStart = DispatchTime.now().uptimeNanoseconds
            try FrameConvert.fromHalf(result, into: out)
            StepTiming.update { $0.convertOutMs = elapsedMs(from: outStart) }
            return FMB_OK.rawValue
        } catch {
            return FMB_ERR_ENGINE.rawValue
        }
    }

    private struct ConvertMismatch: Error {}

    private static func isTimeout(_ error: Error) -> Bool {
        if let e = error as? BlurEngineError, case let .processingFailed(text) = e, text == "timeout" { return true }
        return false
    }

    /// Marks the engine dead (entry lock held by the caller), retires it and counts the timeout.
    private func markDead(_ entry: EngineEntry, status: Int32) -> Int32 {
        entry.dead = true
        entry.closePool()
        retire(entry, timedOut: true)
        return status
    }

    // MARK: - Registry bookkeeping

    /// Looks the entry for `key` up and counts a user. For a size without an engine, a new entry is made
    /// (at most once per `createInterval` per size) and returned with its lock already held and
    /// `creator == true`: the caller builds the engine and keeps the lock for its call. nil: pass through.
    /// The reference is unretained: the registry owns the entry for as long as `users > 0`.
    private func acquire(_ key: SizeKey, onMainThread: Bool) -> (Unmanaged<EngineEntry>, Bool)? {
        lock.lock(); defer { lock.unlock() }
        sweepLocked()
        if timeouts >= config.timeoutLimit { return nil }
        clock &+= 1
        if let e = engines[key] {
            e.users += 1; e.lastUsed = clock
            return (Unmanaged.passUnretained(e), false)
        }
        if onMainThread { return nil }
        let t = now()
        if let last = lastCreate[key], t &- last < UInt64(config.createInterval * 1e9) { return nil }
        lastCreate[key] = t
        if lastCreate.count > 64 { lastCreate = [key: t] }
        if engines.count >= config.maxEngines, let victim = engines.values.min(by: { $0.lastUsed < $1.lastUsed }) {
            engines[victim.key] = nil
            victim.retired = true
            retired.append(victim)
        }
        let e = EngineEntry(key: key, flowCacheCapacity: config.flowCacheCapacity, poolCap: maxPoolBuffers)
        e.lock.lock()
        e.users = 1; e.lastUsed = clock
        engines[key] = e
        return (Unmanaged.passUnretained(e), true)
    }

    private func release(_ ref: Unmanaged<EngineEntry>) {
        lock.lock(); defer { lock.unlock() }
        ref._withUnsafeGuaranteedRef { $0.users -= 1 }
        sweepLocked()
    }

    /// Takes the entry out of `engines` and keeps it in `retired` (the entry stays valid for its users).
    private func retire(_ entry: EngineEntry, timedOut: Bool) {
        lock.lock(); defer { lock.unlock() }
        if engines[entry.key] === entry { engines[entry.key] = nil }
        if !entry.retired { entry.retired = true; retired.append(entry) }
        if timedOut {
            entry.timedOut = true; timeouts += 1; cachingOff.turnOn()
            if timeouts >= config.timeoutLimit {
                // From now on every call passes through, so no live entry is reached again: let them all go (the
                // sweep frees each one when nobody uses it). Calls still inside one finish normally.
                for (_, e) in engines where !e.retired { e.retired = true; retired.append(e) }
                engines.removeAll()
            }
        }
    }

    /// Holds entries on their way out; emptied on the release queue.
    private final class Graveyard: @unchecked Sendable {
        var items: [EngineEntry]
        init(_ items: consuming [EngineEntry]) { self.items = items }
    }

    /// Lets retired engines go that nobody uses and whose late call (if any) has completed. The last
    /// reference is dropped on a private queue, never on a render thread or a completion's queue: the
    /// entries are moved into a graveyard, and only the queue's block ever empties it.
    private func sweepLocked() {
        guard !retired.isEmpty else { return }
        let t = now()
        var keep: [EngineEntry] = []
        var buried: [EngineEntry] = []
        while let e = retired.popLast() {
            var releasable = e.users == 0
            if releasable, let engine = e.engine, engine.inFlight { releasable = false; e.quietSince = nil }
            if releasable, e.timedOut {
                if let q = e.quietSince {
                    releasable = t &- q >= UInt64(config.graceAfterCompletion * 1e9)
                } else {
                    e.quietSince = t
                    releasable = false
                }
            }
            if releasable { buried.append(e) } else { keep.append(e) }
        }
        retired = keep
        if !buried.isEmpty {
            let graveyard = Graveyard(buried)
            buried = []
            releaseQueue.async { graveyard.items.removeAll() }
        }
    }

    /// GLOBAL_SETDOWN: detaches every engine from the registry without waiting on any engine lock. Engines
    /// in use stay alive in the hands of the calls using them and are let go by the sweep afterwards.
    func shutdown() {
        lock.lock(); defer { lock.unlock() }
        for (_, e) in engines where !e.retired {
            e.retired = true
            retired.append(e)
        }
        engines.removeAll()
        lastCreate.removeAll()
        sweepLocked()
    }

    /// Runs the sweep (tests, and calls that want retired engines gone sooner).
    func sweep() { lock.lock(); defer { lock.unlock() }; sweepLocked() }
}

// MARK: - Speed history

/// Estimates the speed of a clip (clip frames per shown frame) from the clip times one effect instance is
/// asked for. Premiere asks for clip times spaced by speed x step (1000 at 100%, 620 at 62%), whereas the
/// sequence time moves in step with clip time even inside a time-remap ramp, so only clip times are used.
final class SpeedHistory: @unchecked Sendable {
    static let maxTimes = 32          // distinct clip times kept per instance
    static let maxInstances = 64
    static let windowSteps = 40.0     // only stored times this close (in steps) to the new one count
    static let minEqualGaps = 3
    static let agree = 0.05           // relative
    static let speedRange = 0.05...20.0

    private struct History { var times: [Int64] = []; var touched: UInt64 = 0 }

    private let lock = NSLock()
    private var instances: [UInt64: History] = [:]
    private var clock: UInt64 = 0

    var trackedInstances: Int { lock.lock(); defer { lock.unlock() }; return instances.count }

    /// Records clipTime and returns the estimated speed, or 0 if unknown. A time that is an exact multiple of
    /// the step is estimated too (a time-remapped clip that runs flat from its first frame lies on the grid),
    /// but only a speed that is not about 1.0 is accepted for it: an ordinary clip stays at 0 (unknown = 1).
    func note(instance: UInt64, clipTime: Int64, clipTimeStep: Int64) -> Double {
        guard clipTimeStep > 0 else { return 0 }

        lock.lock(); defer { lock.unlock() }
        clock &+= 1
        if instances[instance] == nil, instances.count >= Self.maxInstances,
           let oldest = instances.min(by: { $0.value.touched < $1.value.touched })?.key {
            instances[oldest] = nil
        }
        var h = instances[instance] ?? History()
        h.touched = clock

        let stored = h.times
        if let i = h.times.firstIndex(of: clipTime) { h.times.remove(at: i) }
        h.times.append(clipTime)
        if h.times.count > Self.maxTimes { h.times.removeFirst(h.times.count - Self.maxTimes) }
        instances[instance] = h

        let onGrid = clipTime % clipTimeStep == 0
        let step = Double(clipTimeStep), now = Double(clipTime)
        var near: [Double] = [now]
        for t in stored where t != clipTime {
            let d = abs(Double(t) - now)
            if d.isFinite, d <= Self.windowSteps * step { near.append(Double(t)) }
        }
        let v = Self.speed(of: near, now: now, step: step)
        // On the grid, "about 1.0" is the ordinary clip: not estimated (0). Anything else needs the same 3
        // equal gaps as off the grid. Price: during playback with dropped frames an
        // ordinary clip can read as 2x for a moment.
        if onGrid, abs(v - 1) <= Self.agree { return 0 }
        return v
    }

    /// The rule: the smallest positive gap g between neighbours of the sorted list (the new time and the
    /// stored times within 40 steps of it), as g / step, valid if at least 3 gaps of the list equal g within
    /// 5% and the result is within 0.05...20; else 0.
    ///
    /// Lenient on purpose: Premiere asks frames slightly out of order across
    /// threads, and a stricter rule ("an unbroken run through the new time") then gives 0 far too often. The
    /// price: one id can serve two clips (both halves of a razor cut, or two clips of one effect instance
    /// rendered interleaved), and then the merged times can give a speed that is neither clip's own; likewise a
    /// set of times that holds only every 2nd frame of a slower clip looks like a faster clip. Only the clip
    /// speed of the frame just asked for is affected, only for a few frames, and unknown (0) is always safe.
    static func speed(of times: [Double], now: Double, step: Double) -> Double {
        guard step > 0, step.isFinite, times.count > minEqualGaps else { return 0 }
        let sorted = times.sorted()
        var gaps: [Double] = []
        for i in 1..<sorted.count {
            let g = sorted[i] - sorted[i - 1]
            if g.isFinite, g > 0 { gaps.append(g) }
        }
        guard let g = gaps.min() else { return 0 }
        let equal = gaps.filter { abs($0 - g) <= agree * g }.count
        guard equal >= minEqualGaps else { return 0 }
        let v = g / step
        return v.isFinite && speedRange.contains(v) ? v : 0
    }
}
