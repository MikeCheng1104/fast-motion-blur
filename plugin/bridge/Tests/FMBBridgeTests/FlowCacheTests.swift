import CFMB
import CoreVideo
import Foundation
import XCTest
@testable import FMBBridge
@testable import BlurEngine

private let F8 = Int32(FMB_FORMAT_BGRA8.rawValue)
private let F32 = Int32(FMB_FORMAT_BGRA32F.rawValue)

/// The flow cache and the order of calls in the bridge. Fake engines count `flowSync` calls.
final class FlowCacheTests: XCTestCase {
    private let w = 64, h = 48

    private func frames(_ n: Int, seedBase: UInt64 = 0, width: Int? = nil, height: Int? = nil) -> [HostBuf] {
        (0..<n).map { i in
            let b = HostBuf(width: width ?? w, height: height ?? h, format: F8)
            b.fillRandom(seed: seedBase + UInt64(i)); return b
        }
    }

    private func registry(_ counter: FlowCounter, config: Registry.Config = Registry.Config.fourSlots()) -> Registry {
        Registry(config: config) { width, height in CountingFlowEngine(width: width, height: height, counter: counter) }
    }

    /// One bridge call for frame `i` of `f`, neighbours clamped at the ends.
    @discardableResult
    private func blurFrame(_ reg: Registry, _ f: [HostBuf], _ i: Int, out: HostBuf? = nil) -> Int32 {
        let o = out ?? HostBuf(width: f[i].width, height: f[i].height, format: F8)
        return reg.blur(current: f[i].host, prev: f[max(i - 1, 0)].host, next: f[min(i + 1, f.count - 1)].host,
                        amount: 1.5, out: o.host, onMainThread: false)
    }

    /// The flows an LRU of 64 pairs computes when frames are rendered in the given order.
    private func lruMisses(order: [Int], count: Int, capacity: Int = 64) -> Int {
        struct K: Hashable { let a: Int, b: Int }
        var lru: [K] = []
        var misses = 0
        func touch(_ k: K) {
            if let i = lru.firstIndex(of: k) { lru.remove(at: i); lru.append(k); return }
            misses += 1
            lru.append(k)
            if lru.count > capacity { lru.removeFirst() }
        }
        for i in order {
            touch(K(a: max(i - 1, 0), b: i))
            touch(K(a: i, b: min(i + 1, count - 1)))
        }
        return misses
    }

    func testInOrderComputesOnePairPerFrame() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let f = frames(100)
        for i in 0..<100 { XCTAssertEqual(blurFrame(reg, f, i), FMB_OK.rawValue, "frame \(i)") }
        XCTAssertEqual(counter.flows(width: w), 101)
    }

    func testNearSequentialFortyThreads() throws {
        let counter = FlowCounter()
        counter.flowSleep = 0.001
        let reg = registry(counter)
        let n = 400
        let f = frames(n)
        let next = IndexSource()
        let statuses = StatusList()
        let group = DispatchGroup()
        for _ in 0..<40 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                while let i = next.take(n) { statuses.add(self.blurFrame(reg, f, i)) }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 120), .success)
        XCTAssertEqual(statuses.all.count, n)
        XCTAssertTrue(statuses.all.allSatisfy { $0 == FMB_OK.rawValue })
        // Frame index of every render, in the order the engine lock was held.
        var byContent: [FrameFingerprint: Int] = [:]
        for (i, b) in f.enumerated() { byContent[try fingerprint(of: b)] = i }
        let order = counter.renderOrder.map { byContent[$0] ?? -1 }
        XCTAssertEqual(order.count, n)
        XCTAssertFalse(order.contains(-1))
        let model = lruMisses(order: order, count: n)
        XCTAssertEqual(counter.flows(width: w), model, "flows computed must equal the LRU(64) model in lock order")
        XCTAssertLessThanOrEqual(counter.flows(width: w), 420)
    }

    func testRandomOrderMatchesTheLRUModel() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let n = 400
        let f = frames(n)
        var order = Array(0..<n)
        var rng = SplitMix(state: 7)
        var i = n - 1
        while i > 0 { order.swapAt(i, Int(rng.next() % UInt64(i + 1))); i -= 1 }
        for k in order { XCTAssertEqual(blurFrame(reg, f, k), FMB_OK.rawValue) }
        XCTAssertEqual(counter.flows(width: w), lruMisses(order: order, count: n))
    }

    func testSameContentInOtherBuffersHits() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let first = frames(10)
        for i in 0..<10 { blurFrame(reg, first, i) }
        XCTAssertEqual(counter.flows(width: w), 11)
        let again = frames(10)   // the same contents in new buffers
        for i in 0..<10 { blurFrame(reg, again, i) }
        XCTAssertEqual(counter.flows(width: w), 11)
    }

    func testChangedUpstreamPictureMissesTheCache() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let original = frames(10)
        for i in 0..<10 { blurFrame(reg, original, i) }
        XCTAssertEqual(counter.flows(width: w), 11)
        // The same frames with every byte of channel G raised by 1 (saturating at 255): an edit above the effect.
        let changed = frames(10)
        for (i, b) in changed.enumerated() {
            for y in 0..<h {
                let p = b.rowPtr(y)
                for x in 0..<w {
                    let v = p.load(fromByteOffset: x * 4 + 1, as: UInt8.self)
                    p.storeBytes(of: v == 255 ? 255 : v + 1, toByteOffset: x * 4 + 1, as: UInt8.self)
                }
            }
            XCTAssertNotEqual(b.bytes(), original[i].bytes(), "frame \(i) must differ in at least one byte")
        }
        for i in 0..<10 { blurFrame(reg, changed, i) }
        XCTAssertEqual(counter.flows(width: w), 22)
    }

    func testAfterATimeoutNothingIsCached() {
        let counter = FlowCounter()
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 1; cfg.createInterval = 0.3
        let reg = registry(counter, config: cfg)
        let a = frames(10), b = frames(10, seedBase: 500, width: 80, height: 60)
        for i in 0..<10 { blurFrame(reg, a, i); blurFrame(reg, b, i) }
        XCTAssertEqual(counter.flows(width: 64), 11)
        XCTAssertEqual(counter.flows(width: 80), 11)
        XCTAssertEqual(reg.flowCacheCount(width: 64, height: 48), 11)
        XCTAssertEqual(reg.flowCacheCount(width: 80, height: 60), 11)

        // One timeout, on the small size.
        counter.hangFlows.set(true)
        let fresh = frames(3, seedBase: 900)
        XCTAssertEqual(blurFrame(reg, fresh, 1), FMB_ERR_TIMEOUT.rawValue)
        counter.hangFlows.set(false)
        counter.release.signal()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(reg.timeoutCount, 1)

        let before64 = counter.flows(width: 64), before80 = counter.flows(width: 80)
        for i in 0..<10 { XCTAssertEqual(blurFrame(reg, a, i), FMB_OK.rawValue); XCTAssertEqual(blurFrame(reg, b, i), FMB_OK.rawValue) }
        // Nothing is reused any more: both sides of every frame are computed (2 per frame).
        XCTAssertEqual(counter.flows(width: 64) - before64, 20, "frames already seen compute again (small size)")
        XCTAssertEqual(counter.flows(width: 80) - before80, 20, "frames already seen compute again (other size)")
        // And again: still nothing is kept.
        for i in 0..<10 { blurFrame(reg, a, i); blurFrame(reg, b, i) }
        XCTAssertEqual(counter.flows(width: 64) - before64, 40)
        XCTAssertEqual(counter.flows(width: 80) - before80, 40)
        XCTAssertEqual(reg.flowCacheCount(width: 64, height: 48), 0)
        XCTAssertEqual(reg.flowCacheCount(width: 80, height: 60), 0)
    }

    func testResizedNeighbourIsKeyedAfterResizing() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let cur = frames(1)[0]
        let bigPrev = frames(1, seedBase: 70, width: 77, height: 58)[0]   // 1.2x larger
        let bigNext = frames(1, seedBase: 71, width: 77, height: 58)[0]
        let out = HostBuf(width: w, height: h, format: F8)
        XCTAssertEqual(reg.blur(current: cur.host, prev: bigPrev.host, next: bigNext.host, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w), 2)
        XCTAssertEqual(reg.blur(current: cur.host, prev: bigPrev.host, next: bigNext.host, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w), 2, "the second call must reuse both pairs")
    }

    /// The first test cannot tell "keyed after resizing" from "keyed before resizing".
    /// Here the neighbours come the second time as 64x48 float pictures that hold exactly the converted, resized
    /// content of the 77x58 ones. Their host bytes, size and format differ from the first call's, so only a key
    /// made from the converted engine-size picture hits.
    func testResizedNeighbourHitsThePictureMadeAtEngineSize() throws {
        let counter = FlowCounter()
        let reg = registry(counter)
        let cur = frames(1)[0]
        // Smooth, mid-range pictures: scaling them makes no overshoot below 0 (which the conversion clamps), so the
        // resized content survives a trip through float exactly.
        func gradient(_ k: Int) -> HostBuf {
            let b = HostBuf(width: 77, height: 58, format: F8)
            for y in 0..<58 {
                let p = b.rowPtr(y)
                for x in 0..<77 {
                    p.storeBytes(of: UInt8(70 + (x * 2 + k * 9) % 100), toByteOffset: x * 4, as: UInt8.self)
                    p.storeBytes(of: UInt8(90 + (y * 2 + k * 5) % 80), toByteOffset: x * 4 + 1, as: UInt8.self)
                    p.storeBytes(of: UInt8(100 + ((x + y) + k * 7) % 90), toByteOffset: x * 4 + 2, as: UInt8.self)
                    p.storeBytes(of: 255, toByteOffset: x * 4 + 3, as: UInt8.self)
                }
            }
            return b
        }
        let bigPrev = gradient(1), bigNext = gradient(2)
        func atEngineSize(_ big: HostBuf) throws -> (picture: HostBuf, fingerprint: FrameFingerprint, resized: FrameFingerprint) {
            let pb = try PixelBuffers.make(width: w, height: h)
            try FrameConvert.toHalfResized(big.host, into: pb)
            let small = HostBuf(width: w, height: h, format: F32)
            try FrameConvert.fromHalf(pb, into: small.host)
            let again = try PixelBuffers.make(width: w, height: h)
            try FrameConvert.toHalf(small.host, into: again)
            return (small, try FrameConvert.fingerprint(again), try FrameConvert.fingerprint(pb))
        }
        let p = try atEngineSize(bigPrev), n = try atEngineSize(bigNext)
        XCTAssertEqual(p.fingerprint, p.resized, "premise: the engine-size picture converts back to the very same content")
        XCTAssertEqual(n.fingerprint, n.resized, "premise: the engine-size picture converts back to the very same content")
        let out = HostBuf(width: w, height: h, format: F8)
        XCTAssertEqual(reg.blur(current: cur.host, prev: bigPrev.host, next: bigNext.host, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w), 2)
        XCTAssertEqual(reg.blur(current: cur.host, prev: p.picture.host, next: n.picture.host, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w), 2, "the same converted content at another host size and format must hit")
        // Control: other content at the same size misses on both sides.
        let other = frames(2, seedBase: 300)
        XCTAssertEqual(reg.blur(current: cur.host, prev: other[0].host, next: other[1].host, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w), 4)
    }

    /// After a timeout, calls that already converted their pictures and were queued on
    /// the entry's lock find it dead. They pass through without touching the engine or the cache, and the buffers
    /// they give back are not pooled in an entry nobody will use again.
    func testQueuedCallsOfATimedOutEntryPassThroughAndLeaveNoPool() {
        let counter = FlowCounter()
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 1; cfg.createInterval = 0.3
        let reg = registry(counter, config: cfg)
        let f = frames(10)
        for i in 0..<10 { blurFrame(reg, f, i) }
        XCTAssertGreaterThan(reg.pooledBufferCount(width: w, height: h), 0)
        let flowsBefore = counter.flows(width: w)
        counter.hangFlows.set(true)
        let statuses = StatusList()
        let group = DispatchGroup()
        let fresh = frames(3, seedBase: 900)
        group.enter()
        Thread.detachNewThread { defer { group.leave() }; statuses.add(self.blurFrame(reg, fresh, 1)) }
        let until = Date().addingTimeInterval(5)
        while counter.flows(width: w) == flowsBefore && Date() < until { usleep(1000) }
        for k in 0..<3 {
            let q = frames(3, seedBase: 1000 + UInt64(10 * k))
            group.enter()
            Thread.detachNewThread { defer { group.leave() }; statuses.add(self.blurFrame(reg, q, 1)) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        // The late completion has not fired: the entry is still held, with everything it holds.
        XCTAssertEqual(reg.retiredCount, 1)
        XCTAssertEqual(statuses.all.sorted(), [FMB_ERR_TIMEOUT.rawValue, FMB_PASS_THROUGH.rawValue, FMB_PASS_THROUGH.rawValue, FMB_PASS_THROUGH.rawValue].sorted())
        XCTAssertEqual(counter.flows(width: w) - flowsBefore, 1, "only the call that hung asked the engine; the queued ones found the entry dead")
        XCTAssertEqual(reg.pooledBufferCount(width: w, height: h), 0, "a dead entry keeps no pooled buffers")
        XCTAssertEqual(reg.retiredFlowCacheCount(width: w, height: h), 0)
        counter.hangFlows.set(false)
        counter.release.signal()
    }

    /// After the second timeout every call passes through, so no live entry is reached
    /// again; they are let go (pool, cache and engine) instead of staying until the host quits.
    func testSecondTimeoutLetsGoOfTheLiveEntriesOfOtherSizes() {
        let counter = FlowCounter()
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 0.5; cfg.createInterval = 0.2
        let reg = registry(counter, config: cfg)
        let other = frames(10, seedBase: 500, width: 80, height: 60)
        for i in 0..<10 { blurFrame(reg, other, i) }
        XCTAssertEqual(reg.liveEngineCount, 1)
        XCTAssertGreaterThan(reg.pooledBufferCount(width: 80, height: 60), 0)
        XCTAssertEqual(reg.flowCacheCount(width: 80, height: 60), 11)
        counter.hangFlows.set(true)
        let fresh = frames(3, seedBase: 900)
        XCTAssertEqual(blurFrame(reg, fresh, 1), FMB_ERR_TIMEOUT.rawValue)
        XCTAssertEqual(reg.liveEngineCount, 1, "one timeout: the other size keeps its engine")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(blurFrame(reg, fresh, 1), FMB_ERR_TIMEOUT.rawValue)
        XCTAssertEqual(reg.timeoutCount, 2)
        XCTAssertEqual(reg.liveEngineCount, 0, "after the limit no live entry stays")
        reg.sweep()
        XCTAssertEqual(reg.pooledBufferCount(width: 80, height: 60), 0)
        XCTAssertEqual(reg.retiredFlowCacheCount(width: 80, height: 60), 0)
        XCTAssertEqual(reg.retiredCount, 2, "only the two stuck engines are kept, until their late completions fire")
        XCTAssertEqual(blurFrame(reg, other, 3), FMB_PASS_THROUGH.rawValue)
        counter.hangFlows.set(false)
        counter.release.signal(); counter.release.signal()
    }

    func testCacheHoldsAtMost64Pairs() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let cur = frames(1)[0]
        let out = HostBuf(width: w, height: h, format: F8)
        for i in 0..<200 {
            let p = HostBuf(width: w, height: h, format: F8); p.fillRandom(seed: UInt64(10_000 + 2 * i))
            let n = HostBuf(width: w, height: h, format: F8); n.fillRandom(seed: UInt64(10_001 + 2 * i))
            XCTAssertEqual(reg.blur(current: cur.host, prev: p.host, next: n.host, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        }
        XCTAssertEqual(counter.flows(width: w), 400)
        XCTAssertEqual(reg.flowCacheCount(width: w, height: h), 64)
    }

    func testTimeoutDropsTheCacheWithTheEngine() {
        let counter = FlowCounter()
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 1; cfg.createInterval = 0.3
        let reg = registry(counter, config: cfg)
        let f = frames(10)
        for i in 0..<10 { blurFrame(reg, f, i) }
        XCTAssertEqual(reg.flowCacheCount(width: w, height: h), 11)
        counter.hangFlows.set(true)
        let fresh = frames(3, seedBase: 900)
        XCTAssertEqual(blurFrame(reg, fresh, 1), FMB_ERR_TIMEOUT.rawValue)
        counter.hangFlows.set(false)
        counter.release.signal()
        Thread.sleep(forTimeInterval: 0.5)   // longer than createInterval
        XCTAssertEqual(reg.retiredCount, 1, "the timed-out entry is kept until its late completion has fired")
        XCTAssertEqual(reg.flowCacheCount(width: w, height: h), 0, "no live engine holds pairs")
        XCTAssertEqual(reg.retiredFlowCacheCount(width: w, height: h), 0, "the cache goes with the retired engine")
        let before = counter.flows(width: w)
        XCTAssertEqual(blurFrame(reg, f, 3), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w) - before, 2, "the next engine's first call computes its flows again")
    }

    func testTimingCountsMissesAndHits() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let f = frames(5)
        blurFrame(reg, f, 2)
        var t = StepTiming.current()
        XCTAssertEqual(t.flowsComputed, 2)
        XCTAssertEqual(t.flowsReused, 0)
        blurFrame(reg, f, 3)       // its previous side (2, 3) was computed as frame 2's next side
        t = StepTiming.current()
        XCTAssertEqual(t.flowsComputed, 1)
        XCTAssertEqual(t.flowsReused, 1)
        blurFrame(reg, f, 3)
        t = StepTiming.current()
        XCTAssertEqual(t.flowsComputed, 0)
        XCTAssertEqual(t.flowsReused, 2)
    }

    func testAmountZeroAndNoNeighboursComputeNoFlow() {
        let counter = FlowCounter()
        let reg = registry(counter)
        let f = frames(3)
        let out = HostBuf(width: w, height: h, format: F8)
        XCTAssertEqual(reg.blur(current: f[1].host, prev: f[0].host, next: f[2].host, amount: 0, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(reg.blur(current: f[1].host, prev: nil, next: nil, amount: 1.5, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(counter.flows(width: w), 0)
        XCTAssertEqual(counter.renderOrder.count, 2, "every call that reaches the engine renders once")
    }

    func testFingerprintIgnoresPaddingAndSeesOneBit() throws {
        let w = 40, h = 7
        var s: UInt64 = 99
        func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s }
        let content = (0..<(w * h)).map { _ in next() }     // one 8-byte pixel each
        func make(pitch: Int, padByte: UInt8, flip: Int? = nil) throws -> (CVPixelBuffer, UnsafeMutableRawPointer) {
            let mem = UnsafeMutableRawPointer.allocate(byteCount: pitch * h, alignment: 64)
            memset(mem, Int32(padByte), pitch * h)
            for y in 0..<h { for x in 0..<w {
                var v = content[y * w + x]
                if let flip, flip / 64 == y * w + x { v ^= 1 << UInt64(flip % 64) }
                mem.storeBytes(of: v, toByteOffset: y * pitch + x * 8, as: UInt64.self)
            } }
            var pb: CVPixelBuffer?
            let st = CVPixelBufferCreateWithBytes(nil, w, h, kCVPixelFormatType_64RGBAHalf, mem, pitch, nil, nil, nil, &pb)
            XCTAssertEqual(st, kCVReturnSuccess)
            return (pb!, mem)
        }
        let (tight, m1) = try make(pitch: w * 8, padByte: 0)
        let (padded, m2) = try make(pitch: w * 8 + 64, padByte: 0xEE)
        defer { m1.deallocate(); m2.deallocate() }
        let base = try FrameConvert.fingerprint(tight)
        XCTAssertEqual(base, try FrameConvert.fingerprint(padded))
        var seen: Set<FrameFingerprint> = [base]
        var gen = SplitMix(state: 5)
        for _ in 0..<64 {
            let bit = Int(gen.next() % UInt64(w * h * 64))
            let (flipped, m) = try make(pitch: w * 8, padByte: 0, flip: bit)
            defer { m.deallocate() }
            let f = try FrameConvert.fingerprint(flipped)
            XCTAssertNotEqual(f, base, "bit \(bit)")
            seen.insert(f)
        }
        XCTAssertGreaterThanOrEqual(seen.count, 64)
    }

    func testFlowCacheEvictsLeastRecentlyUsedAndCountsBytes() throws {
        let cache = FlowCache(capacity: 3)
        func key(_ i: UInt64) -> FlowKey {
            FlowKey(earlier: FrameFingerprint(a: i, b: 0), later: FrameFingerprint(a: 0, b: i), width: 4, height: 4)
        }
        let pair = try makeTinyFlowPair()
        for i in 0..<3 { cache.put(key(UInt64(i)), pair) }
        XCTAssertEqual(cache.count, 3)
        let one = CVPixelBufferGetDataSize(pair.forward) + CVPixelBufferGetDataSize(pair.backward)
        XCTAssertEqual(cache.bytes, 3 * one)
        XCTAssertNotNil(cache.get(key(0)))        // 0 is now the most recent, 1 the least
        cache.put(key(3), pair)
        XCTAssertNil(cache.get(key(1)))
        XCTAssertNotNil(cache.get(key(0)))
        XCTAssertNotNil(cache.get(key(2)))
        XCTAssertNotNil(cache.get(key(3)))
        XCTAssertEqual(cache.bytes, 3 * one)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.bytes, 0)
    }

    private func fingerprint(of b: HostBuf) throws -> FrameFingerprint {
        let pb = try PixelBuffers.make(width: b.width, height: b.height)
        try FrameConvert.toHalf(b.host, into: pb)
        return try FrameConvert.fingerprint(pb)
    }
}

/// Through the real engine: the shared path gives the bytes `blurSync` gives, in both host formats.
final class CachedPathPictureTests: XCTestCase {
    private let w = 640, h = 360

    override func setUp() { Bridge.registry.shutdown(); Bridge.registry = Bridge.makeRegistry() }
    override func tearDown() { Bridge.registry = Bridge.makeRegistry() }

    func testCachedPathEqualsBlurSyncBytes() throws {
        for format in [F8, F32] {
            let f: [HostBuf] = (0..<12).map { i in
                let b = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
                b.fillPan(frame: i); return b
            }
            let engine = try SharedBlurEngine(width: w, height: h)
            func half(_ b: HostBuf) throws -> CVPixelBuffer {
                let pb = try PixelBuffers.make(width: w, height: h)
                try FrameConvert.toHalf(b.host, into: pb)
                return pb
            }
            // Warm-up: the first call after a fresh registry may pass through while the engine is created.
            let warm = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
            var status: Int32 = -1
            for _ in 0..<30 where status != FMB_OK.rawValue {
                status = call(f[0], prev: nil, next: f[1], out: warm)
                if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.1) }
            }
            XCTAssertEqual(status, FMB_OK.rawValue)
            for i in 0..<f.count {
                let out = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
                XCTAssertEqual(call(f[i], prev: i > 0 ? f[i - 1] : nil, next: i + 1 < f.count ? f[i + 1] : nil, out: out), FMB_OK.rawValue)
                let result = try engine.blurSync(previous: i > 0 ? try half(f[i - 1]) : nil, current: try half(f[i]),
                                                 next: i + 1 < f.count ? try half(f[i + 1]) : nil, amount: 1.5)
                let expected = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
                try FrameConvert.fromHalf(result, into: expected.host)
                for y in 0..<h {
                    XCTAssertEqual(memcmp(out.rowPtr(y), expected.rowPtr(y), w * out.bpp), 0, "format \(format) frame \(i) row \(y)")
                    if memcmp(out.rowPtr(y), expected.rowPtr(y), w * out.bpp) != 0 { break }
                }
            }
        }
    }
}

/// The shared path (one pair per two neighbouring frames, the swapped pair for the
/// other direction) is byte-equal to `blurSync` only if VideoToolbox returns flow(a -> b) as the exact swap of
/// flow(b -> a). That was measured at 2560x1440 and 640x360; this asks again at the sizes Premiere also delivers.
final class CachedPathPictureAtOtherSizesTests: XCTestCase {
    override func setUp() { Bridge.registry.shutdown(); Bridge.registry = Bridge.makeRegistry() }
    override func tearDown() { Bridge.registry = Bridge.makeRegistry() }

    func testCachedPathEqualsBlurSyncBytesAtMorePreviewAndSequenceSizes() throws {
        let sizes = [(320, 180), (1280, 720), (1920, 1080), (3840, 2160)]
        let onlySize = ProcessInfo.processInfo.environment["FMB_TEST_SWAP_SIZES"].map { $0.split(separator: ",").compactMap { Int($0) } }
        for (w, h) in sizes where onlySize?.contains(w) ?? true {
            let count = w >= 3840 ? 6 : 10
            let f: [HostBuf] = (0..<count).map { i in
                let b = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
                b.fillPanFast(frame: i, dx: 5, dy: 2); return b
            }
            let engine = try SharedBlurEngine(width: w, height: h)
            func half(_ b: HostBuf) throws -> CVPixelBuffer {
                let pb = try PixelBuffers.make(width: w, height: h)
                try FrameConvert.toHalf(b.host, into: pb)
                return pb
            }
            let warm = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
            var status: Int32 = -1
            for _ in 0..<30 where status != FMB_OK.rawValue {
                status = call(f[0], prev: nil, next: f[1], out: warm)
                if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.1) }
            }
            XCTAssertEqual(status, FMB_OK.rawValue, "\(w)x\(h)")
            // In order, so every pair is shared between two calls (computed once, swapped for the other direction).
            for i in 0..<f.count {
                let out = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
                XCTAssertEqual(call(f[i], prev: i > 0 ? f[i - 1] : nil, next: i + 1 < f.count ? f[i + 1] : nil, out: out), FMB_OK.rawValue)
                let result = try engine.blurSync(previous: i > 0 ? try half(f[i - 1]) : nil, current: try half(f[i]),
                                                 next: i + 1 < f.count ? try half(f[i + 1]) : nil, amount: 1.5)
                let expected = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
                try FrameConvert.fromHalf(result, into: expected.host)
                var firstBad: Int?
                for y in 0..<h where memcmp(out.rowPtr(y), expected.rowPtr(y), w * out.bpp) != 0 { firstBad = y; break }
                XCTAssertNil(firstBad, "\(w)x\(h) frame \(i): first differing row \(firstBad ?? -1)")
            }
            XCTAssertGreaterThan(Bridge.registry.flowCacheCount(width: w, height: h), 0, "\(w)x\(h): pairs were kept and reused")
        }
    }
}

// MARK: - Small helpers

private struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private final class IndexSource: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func take(_ limit: Int) -> Int? { lock.lock(); defer { lock.unlock() }; if n >= limit { return nil }; n += 1; return n - 1 }
}

private final class StatusList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int32] = []
    func add(_ s: Int32) { lock.lock(); items.append(s); lock.unlock() }
    var all: [Int32] { lock.lock(); defer { lock.unlock() }; return items }
}
