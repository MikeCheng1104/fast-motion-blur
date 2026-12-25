import CFMB
import CoreVideo
import Foundation
import XCTest
@testable import FMBBridge
@testable import BlurEngine

private let F8 = Int32(FMB_FORMAT_BGRA8.rawValue)
private let W = 64, H = 48

/// The admission gate before the neighbour checkouts. Fake engines only.
final class AdmissionTests: XCTestCase {
    private let w = W, h = H

    /// A thread that runs the closures it is given one at a time, so a test can make the same thread admit twice
    /// (the nested-render rule is about the thread).
    private final class Holder: @unchecked Sendable {
        private let lock = NSLock()
        private var task: (@Sendable () -> Void)?
        private let wake = DispatchSemaphore(value: 0)
        private let done = DispatchSemaphore(value: 0)
        init() {
            let t = Thread { [self] in
                while true {
                    wake.wait()
                    lock.lock(); let job = task; task = nil; lock.unlock()
                    guard let job else { return }
                    job()
                    done.signal()
                }
            }
            t.stackSize = 1 << 20
            t.start()
        }
        func run(_ job: @escaping @Sendable () -> Void) {
            lock.lock(); task = job; lock.unlock()
            wake.signal(); done.wait()
        }
        func stop() { wake.signal() }
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var v: T
        init(_ v: T) { self.v = v }
        var value: T { lock.lock(); defer { lock.unlock() }; return v }
        func set(_ x: T) { lock.lock(); v = x; lock.unlock() }
        func update(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
    }

    private func registry(_ config: Registry.Config = Registry.Config.fourSlots(),
                          mode: @escaping @Sendable () -> FakeEngine.Mode = { .instant }) -> Registry {
        let probe = Probe()
        return Registry(config: config) { width, height in FakeEngine(width: width, height: height, mode: mode(), probe: probe) }
    }

    /// `count` threads that each take a slot of the size and keep it until `stopAll()`.
    private final class Occupants: @unchecked Sendable {
        let holders: [Holder]
        let tickets = Box<[UInt64]>([])
        init(_ reg: Registry, count: Int, width: Int, height: Int) {
            holders = (0..<count).map { _ in Holder() }
            for hd in holders {
                hd.run {
                    let r = reg.admit(width: width, height: height, onMainThread: false)
                    precondition(r.status == FMB_OK.rawValue && r.ticket != 0)
                    self.tickets.update { $0.append(r.ticket) }
                }
            }
        }
        func stopAll() { holders.forEach { $0.stop() } }
    }

    private func frame(_ seed: UInt64, width: Int? = nil, height: Int? = nil) -> HostBuf {
        let b = HostBuf(width: width ?? w, height: height ?? h, format: F8)
        b.fillRandom(seed: seed)
        return b
    }

    func testAtMostFourCallsAdmittedPerSize() {
        let reg = registry()
        let inside = Box(0), peak = Box(0), statuses = Box<[Int32]>([])
        let group = DispatchGroup()
        for _ in 0..<10 {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                let r = reg.admit(width: W, height: H, onMainThread: false)
                statuses.update { $0.append(r.status) }
                guard r.status == FMB_OK.rawValue else { return }
                inside.update { $0 += 1 }
                peak.update { $0 = max($0, inside.value) }
                Thread.sleep(forTimeInterval: 0.1)
                inside.update { $0 -= 1 }
                reg.leave(ticket: r.ticket)
            }
            t.stackSize = 1 << 20
            t.start()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(peak.value, 4)
        XCTAssertEqual(statuses.value.count, 10)
        XCTAssertTrue(statuses.value.allSatisfy { $0 == FMB_OK.rawValue })
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders ?? 0, 0)
    }

    // MARK: - Turns by memory (4 / 8 / 16)

    func testAdmissionSlotsByPhysicalMemory() {
        let gib: UInt64 = 1 << 30
        let table: [(UInt64, Int)] = [
            (0, 4), (8 * gib, 4), (16 * gib, 4), (24 * gib - 1, 4), (24 * gib, 8), (32 * gib, 8),
            (40 * gib - 1, 8), (40 * gib, 16), (48 * gib, 16), (128 * gib, 16),
        ]
        for (bytes, slots) in table {
            XCTAssertEqual(Registry.admissionSlots(forPhysicalMemoryBytes: bytes), slots, "\(bytes) bytes")
        }
        // An absurd value (above 16 TiB, far beyond any Mac) is a wrong reading, not a big Mac: it gets 4, like 0.
        XCTAssertEqual(Registry.admissionSlots(forPhysicalMemoryBytes: 16 * 1024 * gib), 16, "16 TiB is still believed")
        XCTAssertEqual(Registry.admissionSlots(forPhysicalMemoryBytes: 16 * 1024 * gib + 1), 4)
        XCTAssertEqual(Registry.admissionSlots(forPhysicalMemoryBytes: UInt64.max), 4)
    }

    func testDefaultSlotsFollowThisMacsMemory() {
        XCTAssertEqual(Registry.Config().admissionSlots,
                       Registry.admissionSlots(forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory))
        XCTAssertEqual(fmbAdmissionSlots(), Int32(Bridge.registry.config.admissionSlots))
        XCTAssertEqual(fmbPhysicalMemoryBytes(), ProcessInfo.processInfo.physicalMemory)
    }

    func testPoolCapFollowsTheSlots() {
        XCTAssertEqual(Registry.poolCap(forSlots: 4), 20)
        XCTAssertEqual(Registry.poolCap(forSlots: 8), 36)
        XCTAssertEqual(Registry.poolCap(forSlots: 16), 68)
        for slots in [4, 8, 16] {
            var cfg = Registry.Config.fourSlots(); cfg.admissionSlots = slots
            XCTAssertEqual(registry(cfg).maxPoolBuffers, 4 * (slots + 1))
        }
    }

    func testSixteenSlotsAdmitAtMostSixteenPerSizeAndThePoolCapIs68() throws {
        var cfg = Registry.Config.fourSlots(); cfg.admissionSlots = 16; cfg.createInterval = 0.05
        let reg = registry(cfg) { .sleep(0.002) }
        XCTAssertEqual(reg.maxPoolBuffers, 68)
        let cur = frame(1), prev = frame(2), next = frame(3)
        let first = frame(0)
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<20 where status != FMB_OK.rawValue {
            status = reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: first.host, onMainThread: false)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.06) }
        }
        XCTAssertEqual(status, FMB_OK.rawValue)
        let inside = Box(0), peak = Box(0), failures = Box(0)
        let group = DispatchGroup()
        for _ in 0..<24 {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                let out = HostBuf(width: W, height: H, format: F8)
                for _ in 0..<30 {
                    let r = reg.admit(width: W, height: H, onMainThread: false)
                    if r.status != FMB_OK.rawValue || r.ticket == 0 { failures.update { $0 += 1 }; continue }
                    var now = 0
                    inside.update { $0 += 1; now = $0 }
                    peak.update { $0 = max($0, now) }
                    let s = reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host, onMainThread: false)
                    if s != FMB_OK.rawValue { failures.update { $0 += 1 } }
                    inside.update { $0 -= 1 }
                    reg.leave(ticket: r.ticket)
                }
            }
            t.stackSize = 4 << 20
            t.start()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 120), .success)
        XCTAssertEqual(failures.value, 0)
        XCTAssertLessThanOrEqual(peak.value, 16, "at most 16 calls admitted at once")
        XCTAssertGreaterThan(peak.value, 4, "more than the old 4 really run together")
        // 16 admitted threads x 4 buffers + the main thread's 4: never more than 68 buffers made, so a call
        // does not allocate a new buffer on most frames.
        XCTAssertLessThanOrEqual(reg.allocationCount(width: w, height: h), 68)
        XCTAssertLessThanOrEqual(reg.pooledBufferCount(width: w, height: h), 68)
    }

    func testSixteenSlotsAdmitExactlySixteenAtOnce() {
        var cfg = Registry.Config.fourSlots(); cfg.admissionSlots = 16; cfg.admissionTimeout = 0.3
        let reg = registry(cfg)
        let occupants = Occupants(reg, count: 16, width: w, height: h)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 16)
        // The 17th waits the (short) limit and goes on without a slot.
        let r = reg.admit(width: w, height: h, onMainThread: false)
        XCTAssertEqual(r.status, FMB_OK.rawValue)
        XCTAssertEqual(r.ticket, 0)
        XCTAssertEqual(reg.admittedWithoutSlot, 1)
        occupants.stopAll()
    }

    func testFifoOrder() {
        var cfg = Registry.Config.fourSlots(); cfg.admissionSlots = 2
        let reg = registry(cfg)
        let occupants = Occupants(reg, count: 2, width: w, height: h)
        let order = Box<[Int]>([])
        let proceed = (0..<5).map { _ in DispatchSemaphore(value: 0) }
        let group = DispatchGroup()
        for i in 0..<5 {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                let r = reg.admit(width: W, height: H, onMainThread: false)
                XCTAssertEqual(r.status, FMB_OK.rawValue)
                order.update { $0.append(i) }
                // Stays in until the test has seen it, so the next one is let in only by the test's release.
                proceed[i].wait()
                reg.leave(ticket: r.ticket)
            }
            t.stackSize = 1 << 20
            t.start()
            // The next one asks only when this one is in the queue.
            let until = Date().addingTimeInterval(5)
            while (reg.gateState(width: w, height: h)?.waiting ?? 0) < i + 1 && Date() < until { usleep(1000) }
        }
        XCTAssertEqual(reg.gateState(width: w, height: h)?.waiting, 5)
        func waitForCount(_ n: Int) {
            let until = Date().addingTimeInterval(5)
            while order.value.count < n && Date() < until { usleep(1000) }
        }
        // One slot at a time, so each admitted thread has written its place before the next is let in.
        reg.leave(ticket: occupants.tickets.value[0]); waitForCount(1)
        reg.leave(ticket: occupants.tickets.value[1]); waitForCount(2)
        for k in 0..<3 { proceed[k].signal(); waitForCount(3 + k) }
        proceed[3].signal(); proceed[4].signal()
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(order.value, [0, 1, 2, 3, 4])
        occupants.stopAll()
    }

    func testMainThreadIsNeverHeld() {
        let reg = registry()
        let occupants = Occupants(reg, count: 4, width: w, height: h)
        defer { occupants.stopAll() }
        let t0 = Date()
        let r = reg.admit(width: w, height: h, onMainThread: true)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.005)
        XCTAssertEqual(r.status, FMB_OK.rawValue)
        XCTAssertEqual(r.ticket, 0)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 4)
    }

    func testNestedAdmitOnTheSameThreadDoesNotWait() {
        let reg = registry()
        let occupants = Occupants(reg, count: 4, width: w, height: h)
        defer { occupants.stopAll() }
        let result = Box<(status: Int32, ticket: UInt64, seconds: Double)>((-9, 99, 99))
        occupants.holders[0].run {
            let t0 = Date()
            let r = reg.admit(width: W, height: H, onMainThread: false)
            result.set((r.status, r.ticket, Date().timeIntervalSince(t0)))
            reg.leave(ticket: r.ticket)
        }
        XCTAssertEqual(result.value.status, FMB_OK.rawValue)
        XCTAssertEqual(result.value.ticket, 0)
        XCTAssertLessThan(result.value.seconds, 0.05)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 4, "leave(0) changes nothing")
        XCTAssertEqual(reg.gateState(width: w, height: h)?.waiting, 0)
    }

    func testNestedAdmitOfAnotherSizeDoesNotWait() {
        let reg = registry()
        let b = (width: 80, height: 60)
        let fullB = Occupants(reg, count: 4, width: b.width, height: b.height)
        let one = Occupants(reg, count: 1, width: w, height: h)
        defer { fullB.stopAll(); one.stopAll() }
        let result = Box<(status: Int32, ticket: UInt64, seconds: Double)>((-9, 99, 99))
        one.holders[0].run {
            let t0 = Date()
            let r = reg.admit(width: b.width, height: b.height, onMainThread: false)
            result.set((r.status, r.ticket, Date().timeIntervalSince(t0)))
        }
        XCTAssertEqual(result.value.status, FMB_OK.rawValue)
        XCTAssertEqual(result.value.ticket, 0)
        XCTAssertLessThan(result.value.seconds, 0.05)
        XCTAssertEqual(reg.gateState(width: b.width, height: b.height)?.holders, 4)
    }

    func testSlotIsFreeAgainAfterTheNestedOuterLeaves() {
        // After the holder leaves, its thread is an ordinary thread again: a second admit on it takes a slot.
        let reg = registry()
        let hd = Holder()
        defer { hd.stop() }
        let tickets = Box<[UInt64]>([])
        hd.run {
            let a = reg.admit(width: W, height: H, onMainThread: false)
            reg.leave(ticket: a.ticket)
            let b = reg.admit(width: W, height: H, onMainThread: false)
            tickets.set([a.ticket, b.ticket])
        }
        XCTAssertNotEqual(tickets.value[0], 0)
        XCTAssertNotEqual(tickets.value[1], 0)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 1)
    }

    func testFourAdmittedThreadsReuseThePool() throws {
        var cfg = Registry.Config.fourSlots(); cfg.createInterval = 0.05
        let reg = registry(cfg) { .sleep(0.005) }
        let cur = frame(1), prev = frame(2), next = frame(3)
        // The engine is made by the first call, before the crowd starts.
        let first = frame(0)
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<20 where status != FMB_OK.rawValue {
            status = reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: first.host, onMainThread: false)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.06) }
        }
        XCTAssertEqual(status, FMB_OK.rawValue)
        let failures = Box(0)
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                let out = HostBuf(width: W, height: H, format: F8)
                for _ in 0..<100 {
                    let r = reg.admit(width: W, height: H, onMainThread: false)
                    if r.status != FMB_OK.rawValue { failures.update { $0 += 1 }; continue }
                    let s = reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host, onMainThread: false)
                    if s != FMB_OK.rawValue { failures.update { $0 += 1 } }
                    reg.leave(ticket: r.ticket)
                }
            }
            t.stackSize = 4 << 20
            t.start()
        }
        group.enter()
        let mainish = Thread {
            defer { group.leave() }
            let out = HostBuf(width: W, height: H, format: F8)
            for _ in 0..<20 {
                let r = reg.admit(width: W, height: H, onMainThread: true)
                XCTAssertEqual(r.status, FMB_OK.rawValue)
                _ = reg.blur(current: cur.host, prev: prev.host, next: next.host, amount: 1, out: out.host, onMainThread: true)
                reg.leave(ticket: r.ticket)
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        mainish.stackSize = 4 << 20
        mainish.start()
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(failures.value, 0)
        XCTAssertLessThanOrEqual(reg.allocationCount(width: w, height: h), 20)
    }

    /// "Always blur": a caller that has waited the whole admission limit goes on
    /// without a slot (FMB_OK, ticket 0) and is counted in `admittedWithoutSlot`, not in `passedThrough`.
    func testAdmissionWaitIsLimited() {
        var cfg = Registry.Config.fourSlots(); cfg.admissionTimeout = 0.2
        let reg = registry(cfg)
        let occupants = Occupants(reg, count: 4, width: w, height: h)
        defer { occupants.stopAll() }
        let before = reg.passedThrough
        let beforeNoSlot = reg.admittedWithoutSlot
        let result = Box<(status: Int32, ticket: UInt64, seconds: Double)>((-9, 99, 99))
        let hd = Holder()
        defer { hd.stop() }
        hd.run {
            let t0 = Date()
            let r = reg.admit(width: W, height: H, onMainThread: false)
            result.set((r.status, r.ticket, Date().timeIntervalSince(t0)))
        }
        XCTAssertEqual(result.value.status, FMB_OK.rawValue)
        XCTAssertEqual(result.value.ticket, 0)
        XCTAssertGreaterThanOrEqual(result.value.seconds, 0.2)
        XCTAssertLessThan(result.value.seconds, 0.5)
        XCTAssertEqual(reg.passedThrough, before, "a timed-out wait is blurred, not passed through")
        XCTAssertEqual(reg.admittedWithoutSlot, beforeNoSlot + 1)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.waiting, 0, "the thread that gave up is out of the queue")
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 4, "no slot was taken")
    }

    /// After the timed-out wait the call goes on: it blurs without a slot, and fmb_leave(0) changes nothing.
    func testCallThatWaitedTooLongStillBlursAndLeaveZeroDoesNothing() {
        var cfg = Registry.Config.fourSlots(); cfg.admissionTimeout = 0.2
        let reg = registry(cfg)
        let occupants = Occupants(reg, count: 4, width: w, height: h)
        defer { occupants.stopAll() }
        let cur = frame(1), prev = frame(2), out = frame(3)
        let hd = Holder()
        defer { hd.stop() }
        let blurStatus = Box<Int32>(-9)
        let admitted = Box<(status: Int32, ticket: UInt64)>((-9, 99))
        hd.run {
            let a = reg.admit(width: W, height: H, onMainThread: false)
            admitted.set((a.status, a.ticket))
            blurStatus.set(reg.blur(current: cur.host, prev: prev.host, next: nil, amount: 1, out: out.host, onMainThread: false))
            reg.leave(ticket: a.ticket)
        }
        XCTAssertEqual(admitted.value.status, FMB_OK.rawValue)
        XCTAssertEqual(admitted.value.ticket, 0)
        XCTAssertEqual(blurStatus.value, FMB_OK.rawValue)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 4, "leave(0) gave nothing back")
        XCTAssertEqual(reg.gateState(width: w, height: h)?.waiting, 0)
        XCTAssertEqual(reg.admittedWithoutSlot, 1)
    }

    /// The immediate refusals stay pass-through and are not counted as admitted without a slot.
    func testImmediateRefusalsStillPassThrough() {
        // Side above the limit.
        let reg = registry()
        let r1 = reg.admit(width: Registry.maxEngineSide + 1, height: 100, onMainThread: false)
        XCTAssertEqual(r1.status, FMB_PASS_THROUGH.rawValue)
        XCTAssertEqual(r1.ticket, 0)
        XCTAssertEqual(reg.admittedWithoutSlot, 0)
        // No gate available: 16 sizes busy, the 17th.
        var cfg = Registry.Config.fourSlots(); cfg.admissionTimeout = 0.2
        let reg2 = registry(cfg)
        var occupants: [Occupants] = []
        defer { occupants.forEach { $0.stopAll() } }
        for i in 0..<Registry.maxGates { occupants.append(Occupants(reg2, count: 1, width: 40 + i, height: 30)) }
        let t0 = Date()
        let r2 = reg2.admit(width: 200, height: 100, onMainThread: false)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.1)
        XCTAssertEqual(r2.status, FMB_PASS_THROUGH.rawValue)
        XCTAssertEqual(r2.ticket, 0)
        XCTAssertEqual(reg2.admittedWithoutSlot, 0)
        XCTAssertEqual(reg2.passedThrough, 1)
        // The two-timeout switch is covered by testAdmitAfterTwoTimeoutsPassesThroughAtOnce.
    }

    /// All four slots of a size are held by outer
    /// renders, and each outer render waits for a render that Premiere runs on ANOTHER thread (a checkout that
    /// makes it render the effect below ours, or a nested sequence). The inner render asks for a slot of the same
    /// size, joins the queue behind the waiting threads, and nobody can leave before it is done. The same-thread
    /// rule does not help. With "Always blur" the inner admit no longer passes
    /// through: after the whole admission limit it goes on without a slot and the frame is blurred. What is still
    /// true: it is slow (the inner render waits the full limit, and the outer frame is held up as long). Expected
    /// failure on the time check: how to avoid the wait is still open. If the wait goes
    /// away, this test starts to pass and the mark must be removed.
    func testRenderOnAnotherThreadWhileAllSlotsAreHeldDoesNotWaitForTheLimit() {
        var cfg = Registry.Config.fourSlots(); cfg.admissionTimeout = 1
        let reg = registry(cfg)
        // Three occupants hold a slot each; the fourth outer render is on `outer`, which holds the last one.
        let occupants = Occupants(reg, count: 3, width: w, height: h)
        defer { occupants.stopAll() }
        let outer = Holder()
        defer { outer.stop() }
        let inner = Box<(status: Int32, ticket: UInt64, seconds: Double)>((-9, 99, 99))
        outer.run {
            let mine = reg.admit(width: W, height: H, onMainThread: false)
            precondition(mine.status == FMB_OK.rawValue && mine.ticket != 0)
            // The checkout: the outer thread blocks until a render on another thread has finished.
            let done = DispatchSemaphore(value: 0)
            let t = Thread {
                let t0 = Date()
                let r = reg.admit(width: W, height: H, onMainThread: false)
                inner.set((r.status, r.ticket, Date().timeIntervalSince(t0)))
                reg.leave(ticket: r.ticket)
                done.signal()
            }
            t.stackSize = 1 << 20
            t.start()
            done.wait()
            reg.leave(ticket: mine.ticket)
        }
        // Outside the expected failure: the scenario itself must have run.
        XCTAssertNotEqual(inner.value.seconds, 99)
        // Blurred anyway since "Always blur": this part is not an expected failure.
        XCTAssertEqual(inner.value.status, FMB_OK.rawValue)
        XCTAssertEqual(reg.passedThrough, 0)
        XCTExpectFailure("slot held across the checkouts starves a render on another thread: slow, but blurred, see the comment above")
        XCTAssertLessThan(inner.value.seconds, 0.2, "the inner render must not wait for the admission limit")
    }

    func testOtherSizesAreNotBlocked() {
        let reg = registry()
        let occupants = Occupants(reg, count: 4, width: w, height: h)
        defer { occupants.stopAll() }
        let hd = Holder()
        defer { hd.stop() }
        let result = Box<(status: Int32, ticket: UInt64, seconds: Double)>((-9, 99, 99))
        hd.run {
            let t0 = Date()
            let r = reg.admit(width: 80, height: 60, onMainThread: false)
            result.set((r.status, r.ticket, Date().timeIntervalSince(t0)))
        }
        XCTAssertEqual(result.value.status, FMB_OK.rawValue)
        XCTAssertNotEqual(result.value.ticket, 0)
        XCTAssertLessThan(result.value.seconds, 0.005)
    }

    func testLeaveWithUnknownTicketDoesNothing() {
        let reg = registry()
        let a = reg.admit(width: w, height: h, onMainThread: false)
        XCTAssertEqual(a.status, FMB_OK.rawValue)
        XCTAssertNotEqual(a.ticket, 0)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 1)
        reg.leave(ticket: a.ticket)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders ?? 0, 0)
        let b = reg.admit(width: w, height: h, onMainThread: false)
        XCTAssertNotEqual(b.ticket, a.ticket, "tickets are single-use")
        reg.leave(ticket: a.ticket)               // already left
        reg.leave(ticket: 987_654_321)            // never existed
        reg.leave(ticket: 0)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders, 1, "b still holds its slot")
        reg.leave(ticket: b.ticket)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders ?? 0, 0)
    }

    func testAdmitAfterTwoTimeoutsPassesThroughAtOnce() {
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 0.3; cfg.createInterval = 0.05
        let release = DispatchSemaphore(value: 0)
        let reg = registry(cfg) { .hang(release: release) }
        let cur = frame(1), prev = frame(2), out = frame(3)
        XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_ERR_TIMEOUT.rawValue)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(reg.blur(current: cur.host, prev: prev.host, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_ERR_TIMEOUT.rawValue)
        XCTAssertEqual(reg.timeoutCount, 2)
        let before = reg.passedThrough
        let t0 = Date()
        let r = reg.admit(width: w, height: h, onMainThread: false)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.05)
        XCTAssertEqual(r.status, FMB_PASS_THROUGH.rawValue)
        XCTAssertEqual(r.ticket, 0)
        XCTAssertEqual(reg.passedThrough, before + 1)
        XCTAssertEqual(reg.gateState(width: w, height: h)?.holders ?? 0, 0, "no slot was taken")
        release.signal(); release.signal()
    }

    func testSizeAboveTheLimitPassesThroughAtOnce() {
        let reg = registry()
        let r = reg.admit(width: Registry.maxEngineSide + 1, height: 100, onMainThread: false)
        XCTAssertEqual(r.status, FMB_PASS_THROUGH.rawValue)
        XCTAssertEqual(r.ticket, 0)
        XCTAssertEqual(reg.gateCount, 0)
        let bad = reg.admit(width: 0, height: 100, onMainThread: false)
        XCTAssertEqual(bad.status, FMB_PASS_THROUGH.rawValue)
        XCTAssertEqual(bad.ticket, 0)
    }

    func testAtMost16Gates() {
        let reg = registry()
        // 16 sizes, each used once and let go: their gates are idle, the 17th size still gets a slot.
        for i in 0..<16 {
            let r = reg.admit(width: 100 + i, height: 50, onMainThread: false)
            XCTAssertEqual(r.status, FMB_OK.rawValue)
            reg.leave(ticket: r.ticket)
        }
        XCTAssertLessThanOrEqual(reg.gateCount, 16)
        let r17 = reg.admit(width: 200, height: 50, onMainThread: false)
        XCTAssertEqual(r17.status, FMB_OK.rawValue)
        XCTAssertNotEqual(r17.ticket, 0)
        XCTAssertLessThanOrEqual(reg.gateCount, 16)
        reg.leave(ticket: r17.ticket)

        // 40 sizes held at once by 40 threads: never more than 16 gates, and every call returns.
        let reg2 = registry()
        let holders = (0..<40).map { _ in Holder() }
        defer { holders.forEach { $0.stop() } }
        let statuses = Box<[Int32]>([])
        for (i, hd) in holders.enumerated() {
            hd.run {
                let r = reg2.admit(width: 300 + i, height: 50, onMainThread: false)
                statuses.update { $0.append(r.status) }
            }
        }
        XCTAssertEqual(statuses.value.count, 40)
        XCTAssertTrue(statuses.value.allSatisfy { $0 == FMB_OK.rawValue || $0 == FMB_PASS_THROUGH.rawValue })
        XCTAssertLessThanOrEqual(reg2.gateCount, 16)
    }
}

// MARK: - The C entry points and the timing record

final class AdmissionBridgeTests: XCTestCase {
    override func setUp() { Bridge.registry.shutdown() }
    override func tearDown() { Bridge.registry = Bridge.makeRegistry() }

    private func frame(_ seed: UInt64) -> HostBuf {
        let b = HostBuf(width: 64, height: 48, format: F8)
        b.fillRandom(seed: seed)
        return b
    }

    private func onThread(_ body: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        let t = Thread { body(); done.signal() }
        t.stackSize = 4 << 20
        t.start()
        done.wait()
    }

    private final class Out: @unchecked Sendable {
        private let lock = NSLock()
        var waits: [Double] = []
        var statuses: [Int32] = []
        var tickets: [UInt64] = []
        func add(wait: Double, status: Int32, ticket: UInt64) { lock.lock(); waits.append(wait); statuses.append(status); tickets.append(ticket); lock.unlock() }
    }

    func testVersionIs6() {
        XCTAssertEqual(fmbBridgeVersion(), 6)
    }

    func testAdmitWaitIsReportedOnTheCallAndNeverCarriedOver() {
        var cfg = Registry.Config.fourSlots(); cfg.admissionSlots = 1
        let probe = Probe()
        Bridge.registry = Registry(config: cfg) { w, h in FakeEngine(width: w, height: h, mode: .instant, probe: probe) }
        let cur = frame(1), prev = frame(2), next = frame(3)
        let outBuf = HostBuf(width: 64, height: 48, format: F8)
        // A holder takes the only slot for 0.2 s.
        let held = DispatchSemaphore(value: 0), letGo = DispatchSemaphore(value: 0)
        let holderThread = Thread {
            var ticket: UInt64 = 0
            _ = fmbAdmit(64, 48, 0, &ticket)
            held.signal()
            letGo.wait()
            fmbLeave(ticket)
        }
        holderThread.stackSize = 1 << 20
        holderThread.start()
        held.wait()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { letGo.signal() }

        let out = Out()
        onThread {
            // 1: waited for the slot.
            var ticket: UInt64 = 0
            let st = fmbAdmit(64, 48, 0, &ticket)
            XCTAssertEqual(st, FMB_OK.rawValue)
            XCTAssertNotEqual(ticket, 0)
            var blurStatus = call(cur, prev: prev, next: next, out: outBuf)
            for _ in 0..<20 where blurStatus != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.06); blurStatus = call(cur, prev: prev, next: next, out: outBuf) }
            var t = fmb_timing(); fmbLastTiming(&t)
            out.add(wait: t.admitWaitMs, status: blurStatus, ticket: ticket)
            fmbLeave(ticket)
            // 2: a call that took no slot (main thread flag) reports 0, not the 200 ms of the call before.
            var t2: UInt64 = 99
            XCTAssertEqual(fmbAdmit(64, 48, 1, &t2), FMB_OK.rawValue)
            XCTAssertEqual(t2, 0)
            _ = call(cur, prev: prev, next: next, out: outBuf)
            var tm = fmb_timing(); fmbLastTiming(&tm)
            out.add(wait: tm.admitWaitMs, status: 0, ticket: t2)
            // 3: a blur call that was not preceded by an admit reports 0 too.
            _ = call(cur, prev: prev, next: next, out: outBuf)
            var tn = fmb_timing(); fmbLastTiming(&tn)
            out.add(wait: tn.admitWaitMs, status: 0, ticket: 0)
        }
        XCTAssertEqual(out.statuses.first, FMB_OK.rawValue)
        XCTAssertGreaterThanOrEqual(out.waits[0], 150)
        XCTAssertEqual(out.waits[1], 0)
        XCTAssertEqual(out.waits[2], 0)
    }

    func testAdmitEntryPointWithoutTicketPointerIsHarmless() {
        Bridge.registry = Bridge.makeRegistry()
        XCTAssertEqual(fmbAdmit(64, 48, 0, nil), FMB_ERR_ARGS.rawValue)
        fmbLeave(0)
        fmbLeave(12345)
    }
}
