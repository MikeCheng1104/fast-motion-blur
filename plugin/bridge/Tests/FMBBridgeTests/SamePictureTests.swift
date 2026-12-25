import CFMB
import Foundation
import XCTest
@testable import FMBBridge

private let F8 = Int32(FMB_FORMAT_BGRA8.rawValue)

/// Counts of frames whose neighbour has the same picture as the current frame (diagnosis of a
/// rare wrong frame). Counting only: what is rendered does not change.
final class SamePictureTests: XCTestCase {
    private let w = 64, h = 48

    private func registry(_ cfg: Registry.Config = Registry.Config.fourSlots()) -> Registry {
        let probe = Probe()
        return Registry(config: cfg) { width, height in FakeEngine(width: width, height: height, mode: .instant, probe: probe) }
    }

    private func frame(_ seed: UInt64) -> HostBuf {
        let b = HostBuf(width: w, height: h, format: F8)
        b.fillRandom(seed: seed)
        return b
    }

    /// One blur call on a render thread (the first call of a size builds the engine, which may pass through once).
    @discardableResult
    private func blur(_ reg: Registry, _ cur: HostBuf, _ prev: HostBuf?, _ next: HostBuf?) -> Int32 {
        let out = HostBuf(width: w, height: h, format: F8)
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<20 where status != FMB_OK.rawValue {
            status = reg.blur(current: cur.host, prev: prev?.host, next: next?.host, amount: 1, out: out.host, onMainThread: false)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.06) }
        }
        return status
    }

    private func counts(_ reg: Registry) -> [UInt64] {
        let c = reg.samePictureCounts
        return [c.prev, c.next, c.both]
    }

    func testDifferentNeighboursCountNothing() {
        let reg = registry()
        XCTAssertEqual(blur(reg, frame(1), frame(2), frame(3)), FMB_OK.rawValue)
        XCTAssertEqual(counts(reg), [0, 0, 0])
    }

    func testIdenticalPreviousIsCounted() {
        let reg = registry()
        // Same content in another buffer: the fingerprint is of the content, not of the address.
        XCTAssertEqual(blur(reg, frame(1), frame(1), frame(3)), FMB_OK.rawValue)
        XCTAssertEqual(counts(reg), [1, 0, 0])
    }

    func testIdenticalNextIsCounted() {
        let reg = registry()
        XCTAssertEqual(blur(reg, frame(1), frame(2), frame(1)), FMB_OK.rawValue)
        XCTAssertEqual(counts(reg), [0, 1, 0])
    }

    func testBothIdenticalIsCountedInAllThree() {
        let reg = registry()
        XCTAssertEqual(blur(reg, frame(1), frame(1), frame(1)), FMB_OK.rawValue)
        // "previous same" and "next same" include the frames where both are the same.
        XCTAssertEqual(counts(reg), [1, 1, 1])
    }

    func testAbsentNeighboursAreNotCounted() {
        let reg = registry()
        XCTAssertEqual(blur(reg, frame(1), nil, frame(1)), FMB_OK.rawValue)
        XCTAssertEqual(counts(reg), [0, 1, 0], "an absent previous cannot be the same picture, and not both")
        XCTAssertEqual(blur(reg, frame(1), nil, nil), FMB_OK.rawValue)
        XCTAssertEqual(counts(reg), [0, 1, 0])
    }

    func testCountsAddUpOverFramesAndCountsAreNotKeptByTheCache() {
        let reg = registry()
        for _ in 0..<3 { XCTAssertEqual(blur(reg, frame(1), frame(1), frame(3)), FMB_OK.rawValue) }
        XCTAssertEqual(counts(reg), [3, 0, 0], "a frame answered from the flow cache is counted too")
    }

    func testMainThreadAndNoFlowCachePathsAreCounted() {
        let reg = registry()
        XCTAssertEqual(blur(reg, frame(2), frame(3), frame(4)), FMB_OK.rawValue)   // builds the engine
        let out = HostBuf(width: w, height: h, format: F8)
        // The main thread converts inside the engine lock.
        let s = reg.blur(current: frame(1).host, prev: frame(1).host, next: frame(1).host, amount: 1, out: out.host, onMainThread: true)
        XCTAssertEqual(s, FMB_OK.rawValue)
        XCTAssertEqual(counts(reg), [1, 1, 1])
        // No flow cache (capacity 0): the fingerprints are still made for the count.
        var cfg = Registry.Config.fourSlots(); cfg.flowCacheCapacity = 0
        let reg2 = registry(cfg)
        XCTAssertEqual(blur(reg2, frame(1), frame(1), frame(2)), FMB_OK.rawValue)
        XCTAssertEqual(counts(reg2), [1, 0, 0])
    }

    func testCEntryPointReportsTheCounts() {
        Bridge.registry.shutdown()
        let probe = Probe()
        Bridge.registry = Registry(config: .fourSlots()) { w, h in FakeEngine(width: w, height: h, mode: .instant, probe: probe) }
        defer { Bridge.registry = Bridge.makeRegistry() }
        let cur = frame(1), same = frame(1), other = frame(2), out = HostBuf(width: w, height: h, format: F8)
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<20 where status != FMB_OK.rawValue {
            status = call(cur, prev: same, next: other, out: out)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.06) }
        }
        XCTAssertEqual(status, FMB_OK.rawValue)
        var p: UInt64 = 99, n: UInt64 = 99, b: UInt64 = 99
        fmbSamePictureCounts(&p, &n, &b)
        XCTAssertEqual([p, n, b], [1, 0, 0])
        fmbSamePictureCounts(nil, nil, nil)   // harmless
    }
}
