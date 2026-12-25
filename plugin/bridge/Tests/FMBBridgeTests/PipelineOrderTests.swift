import CFMB
import CoreVideo
import Foundation
import XCTest
@testable import FMBBridge
@testable import BlurEngine

private let F8 = Int32(FMB_FORMAT_BGRA8.rawValue)

/// Where the conversions happen and who owns the buffers. Fake engines only.
final class PipelineOrderTests: XCTestCase {
    private let w = 64, h = 48

    private func frame(_ seed: UInt64) -> HostBuf {
        let b = HostBuf(width: w, height: h, format: F8)
        b.fillRandom(seed: seed)
        return b
    }

    private func sameBytes(_ a: HostBuf, _ b: HostBuf) -> Bool {
        for y in 0..<a.height {
            if memcmp(a.rowPtr(y), b.rowPtr(y), a.width * 4) != 0 { return false }
        }
        return true
    }

    /// The fake engines the registry made, newest last.
    private final class Made: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [FakeEngine] = []
        func add(_ e: FakeEngine) { lock.lock(); list.append(e); lock.unlock() }
        var all: [FakeEngine] { lock.lock(); defer { lock.unlock() }; return list }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        /// Adds one and returns the new count.
        func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private func registry(config: Registry.Config = Registry.Config.fourSlots(), made: Made = Made(), probe: Probe = Probe(),
                          mode: @escaping @Sendable () -> FakeEngine.Mode) -> Registry {
        Registry(config: config) { width, height in
            let e = FakeEngine(width: width, height: height, mode: mode(), probe: probe)
            made.add(e)
            return e
        }
    }

    func testHostGetsTheEngineOutput() {
        let reg = registry { .instant }
        let cur = frame(1), prev = frame(2), next = frame(3)
        for _ in 0..<3 {
            let out = HostBuf(width: w, height: h, format: F8)
            XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                    onMainThread: false), FMB_OK.rawValue)
            XCTAssertTrue(sameBytes(out, cur))
            XCTAssertTrue(out.guardsIntact())
        }
        // The main thread (conversion inside the lock) gives the same picture from the same pool.
        let out = HostBuf(width: w, height: h, format: F8)
        XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                onMainThread: true), FMB_OK.rawValue)
        XCTAssertTrue(sameBytes(out, cur))
    }

    func testSecondCallConvertsWhileFirstIsInTheEngine() throws {
        let gate = DispatchSemaphore(value: 0)
        let made = Made()
        let reg = registry(made: made) { .waitFirst(gate) }
        let calls = Counter()
        // Only the second conversion (thread B's) lets A's engine call finish.
        reg.testHookAfterConvertIn = { if calls.bump() == 2 { gate.signal() } }
        let cur = frame(1), prev = frame(2), next = frame(3)
        let statuses = ResultBox()
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            let out = HostBuf(width: self.w, height: self.h, format: F8)
            statuses.set(0, reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                     onMainThread: false))
        }
        // A is in the engine (its lock is held) before B starts.
        var engine: FakeEngine?
        let until = Date().addingTimeInterval(3)
        while engine == nil && Date() < until {
            engine = made.all.first
            Thread.sleep(forTimeInterval: 0.005)
        }
        let e = try XCTUnwrap(engine)
        XCTAssertEqual(e.entered.wait(timeout: .now() + 3), .success)
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            let out = HostBuf(width: self.w, height: self.h, format: F8)
            statuses.set(1, reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                     onMainThread: false))
        }
        // With the conversion under the lock this would wait for the lock limit (10 s) or the gate's 5 s.
        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(statuses.get(0), FMB_OK.rawValue)
        XCTAssertEqual(statuses.get(1), FMB_OK.rawValue)
        XCTAssertEqual(calls.value, 2)
    }

    func testTimedOutCallKeepsItsBuffersOutOfThePool() throws {
        let release = DispatchSemaphore(value: 0)
        let made = Made()
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 0.3; cfg.createInterval = 30
        let reg = registry(config: cfg, made: made) { .hang(release: release) }
        let cur = frame(1), prev = frame(2), next = frame(3)
        let out = HostBuf(width: w, height: h, format: F8)
        XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                onMainThread: false), FMB_ERR_TIMEOUT.rawValue)
        let engine = try XCTUnwrap(made.all.first)
        let handed = Set(engine.seenBuffers)
        XCTAssertEqual(handed.count, 4, "current, previous, next and the output buffer")
        XCTAssertTrue(reg.pooledBufferIDs(width: w, height: h).isDisjoint(with: handed), "in the pool while in flight")
        XCTAssertEqual(reg.pooledBufferCount(width: w, height: h), 0)
        // The late completion fires: still none of them goes to the pool.
        release.signal()
        let until = Date().addingTimeInterval(3)
        while engine.inFlight && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(engine.inFlight)
        XCTAssertTrue(reg.pooledBufferIDs(width: w, height: h).isDisjoint(with: handed), "in the pool after the late completion")
        XCTAssertEqual(reg.pooledBufferCount(width: w, height: h), 0)
    }

    func testBuffersGoBackAfterAnOrdinaryEngineError() {
        let failing = Flag()
        failing.set(true)
        let reg = registry { .failWhen(failing, "flow request busy") }
        let cur = frame(1), prev = frame(2), next = frame(3)
        let out = HostBuf(width: w, height: h, format: F8)
        XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                onMainThread: false), FMB_ERR_ENGINE.rawValue)
        XCTAssertEqual(reg.pooledBufferCount(width: w, height: h), 4)
        // A call that cannot get the engine lock (here: nobody holds it, so it works) never keeps buffers either.
        failing.set(false)
        XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(reg.pooledBufferCount(width: w, height: h), 4)
    }

    func testPoolHoldsAtMost20Buffers() {
        let reg = registry { .instant }
        let frames = (0..<3).map { frame(UInt64($0)) }
        let group = DispatchGroup()
        let bad = Counter()
        for t in 0..<32 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                let out = HostBuf(width: self.w, height: self.h, format: F8)
                for i in 0..<20 {
                    let k = (t + i) % 3
                    let s = reg.blur(current: frames[k].host, prev: frames[(k + 2) % 3].host, next: frames[(k + 1) % 3].host,
                                     amount: 1, out: out.host, onMainThread: false)
                    if s != FMB_OK.rawValue { _ = bad.bump() }
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(bad.value, 0)
        XCTAssertLessThanOrEqual(reg.pooledBufferCount(width: w, height: h), 20)
        XCTAssertGreaterThan(reg.pooledBufferCount(width: w, height: h), 0)
        XCTAssertEqual(reg.maxPoolBuffers, 20)
    }

    func testOutputBufferIsReused() {
        let reg = registry { .instant }
        let cur = frame(1), prev = frame(2), next = frame(3)
        let out = HostBuf(width: w, height: h, format: F8)
        for _ in 0..<100 {
            XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host,
                                    onMainThread: false), FMB_OK.rawValue)
        }
        XCTAssertLessThanOrEqual(reg.allocationCount(width: w, height: h), 4)
        XCTAssertEqual(reg.pooledBufferCount(width: w, height: h), 4)
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int: Int32] = [:]
    func set(_ k: Int, _ v: Int32) { lock.lock(); values[k] = v; lock.unlock() }
    func get(_ k: Int) -> Int32? { lock.lock(); defer { lock.unlock() }; return values[k] }
}
