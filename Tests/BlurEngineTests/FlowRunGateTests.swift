import XCTest
import CoreVideo
@testable import BlurEngine

/// The process-wide gate that lets one optical flow request run at a time (see FlowRunGate).
final class FlowRunGateTests: XCTestCase {
    func testSecondCallerWaitsItsLimitThenGivesUp() {
        let gate = FlowRunGate()
        let first = gate.acquire(before: Date(timeIntervalSinceNow: 1))
        XCTAssertNotNil(first)
        let t = Date()
        XCTAssertNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.3)))
        let waited = Date().timeIntervalSince(t)
        XCTAssertGreaterThanOrEqual(waited, 0.25)
        XCTAssertLessThan(waited, 1.0)
        gate.release(first!)
        XCTAssertNotNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.1)))
    }

    func testWaiterGetsTheGateWhenItIsReleased() {
        let gate = FlowRunGate()
        let first = gate.acquire(before: Date(timeIntervalSinceNow: 1))!
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gate.release(first) }
        let t = Date()
        XCTAssertNotNil(gate.acquire(before: Date(timeIntervalSinceNow: 5)))
        XCTAssertLessThan(Date().timeIntervalSince(t), 2)
    }

    func testStaleReleaseDoesNotFreeANewHolder() {
        let gate = FlowRunGate()
        let first = gate.acquire(before: Date(timeIntervalSinceNow: 1))!
        gate.release(first)
        let second = gate.acquire(before: Date(timeIntervalSinceNow: 1))!
        gate.release(first)                                  // late, stale: must do nothing
        XCTAssertNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.1)))
        gate.release(second)
        XCTAssertNotNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.1)))
    }

    func testHungHolderTurnsCallersAwayAtOnceAndIsReleasedByItsLateCompletion() {
        let gate = FlowRunGate()
        let hung = gate.acquire(before: Date(timeIntervalSinceNow: 1))!
        gate.markHung(hung, quarantine: 60)
        let t = Date()
        XCTAssertNil(gate.acquire(before: Date(timeIntervalSinceNow: 5)))      // does not wait the 5 s
        XCTAssertLessThan(Date().timeIntervalSince(t), 1)
        gate.release(hung)                                                    // the late completion
        XCTAssertNotNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.1)))
    }

    func testWaiterAlreadyWaitingIsTurnedAwayWhenTheHolderIsMarkedHung() {
        let gate = FlowRunGate()
        let hung = gate.acquire(before: Date(timeIntervalSinceNow: 1))!
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gate.markHung(hung, quarantine: 60) }
        let t = Date()
        XCTAssertNil(gate.acquire(before: Date(timeIntervalSinceNow: 5)))
        XCTAssertLessThan(Date().timeIntervalSince(t), 1.5)
    }

    func testGateOfAHungRequestIsLetGoAfterTheQuarantine() {
        let gate = FlowRunGate()
        let hung = gate.acquire(before: Date(timeIntervalSinceNow: 1))!
        gate.markHung(hung, quarantine: 0.3)
        XCTAssertNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.05)))
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertNotNil(gate.acquire(before: Date(timeIntervalSinceNow: 0.1)), "never blocked forever")
    }

    /// The real estimator goes through the shared gate: while somebody else holds it, a flow request
    /// answers "flow request busy" within its limit instead of running (and does not retire anything).
    func testFlowRequestAnswersBusyWhileTheSharedGateIsHeld() throws {
        let w = 448, h = 256
        let a = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 8, contrast: 1)
        let b = try SyntheticFrames.pan(width: w, height: h, shiftX: 24, shiftY: 4, cell: 8, contrast: 1)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let hold = try XCTUnwrap(FlowRunGate.shared.acquire(before: Date(timeIntervalSinceNow: 5)))
        defer { FlowRunGate.shared.release(hold) }
        let t = Date()
        XCTAssertThrowsError(try est.flowSync(from: a, to: b, timeout: 0.4)) { error in
            guard case let BlurEngineError.processingFailed(text) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(text, "flow request busy")
        }
        XCTAssertLessThan(Date().timeIntervalSince(t), 2)
        XCTAssertFalse(est.inFlight)
        FlowRunGate.shared.release(hold)
        let pair = try est.flowSync(from: a, to: b, timeout: 20)              // and works again afterwards
        let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 200, y: 128)
        XCTAssertEqual(f.x, 24, accuracy: 8)
    }

    /// On the main thread a held gate is not waited for: the request answers "flow request busy" at once,
    /// even with a long limit (Premiere's main thread must not stall behind other sizes' requests).
    @MainActor
    func testMainThreadDoesNotWaitForTheGate() throws {
        XCTAssertTrue(Thread.isMainThread)
        let w = 448, h = 256
        let a = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 8, contrast: 1)
        let b = try SyntheticFrames.pan(width: w, height: h, shiftX: 24, shiftY: 4, cell: 8, contrast: 1)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let hold = try XCTUnwrap(FlowRunGate.shared.acquire(before: Date(timeIntervalSinceNow: 5)))
        defer { FlowRunGate.shared.release(hold) }
        let t = Date()
        XCTAssertThrowsError(try est.flowSync(from: a, to: b, timeout: 8)) { error in
            guard case let BlurEngineError.processingFailed(text) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(text, "flow request busy")
        }
        XCTAssertLessThan(Date().timeIntervalSince(t), 1.0, "main thread must not wait for the gate")
        XCTAssertFalse(est.inFlight)
    }
}
