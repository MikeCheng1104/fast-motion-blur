import XCTest
import CoreVideo
@testable import BlurEngine

final class SyncBlurTests: XCTestCase {
    private let w = 2560, h = 1440

    /// 12 panning textured frames (a rigid pan of 24 pixels per frame).
    private func frames() throws -> [CVPixelBuffer] {
        try (0..<12).map { try SyntheticFrames.pan(width: w, height: h, shiftX: $0 * 24, shiftY: $0 * 4, cell: 8, contrast: 1) }
    }

    private func neighbours(_ f: [CVPixelBuffer], _ i: Int) -> (CVPixelBuffer?, CVPixelBuffer?) {
        (i > 0 ? f[i - 1] : nil, i + 1 < f.count ? f[i + 1] : nil)
    }

    private func meanAbsDiff(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float {
        var sum: Float = 0, n: Float = 0
        for y in stride(from: 0, to: h, by: 3) {
            for x in stride(from: 0, to: w, by: 3) {
                let p = PixelBuffers.read(a, x: x, y: y), q = PixelBuffers.read(b, x: x, y: y)
                sum += abs(p.x - q.x) + abs(p.y - q.y) + abs(p.z - q.z); n += 3
            }
        }
        return sum / n
    }

    private func smearSettings() -> BlurSettings {
        var s = BlurSettings()
        s.mode = .smear
        s.blurAmount = 1.5
        return s
    }

    private func waitUntilIdle(_ engine: SharedBlurEngine, seconds: Double = 10) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while engine.inFlight && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        return !engine.inFlight
    }

    func testMatchesBlurEngine() async throws {
        let f = try frames()
        let reference = try BlurEngine(width: w, height: h, settings: smearSettings())
        let shared = try SharedBlurEngine(width: w, height: h)
        for i in 0..<f.count {
            let (p, n) = neighbours(f, i)
            let expected = try await reference.process(previous: p, current: f[i], next: n, sequential: false)
            let got = try shared.blurSync(previous: p, current: f[i], next: n, amount: 1.5)
            XCTAssertLessThan(meanAbsDiff(got, expected), 1e-3, "frame \(i)")
        }
    }

    /// True when both buffers hold exactly the same bytes in every row.
    private func bytesEqual(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return false }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b) else { return false }
        let sa = CVPixelBufferGetBytesPerRow(a), sb = CVPixelBufferGetBytesPerRow(b)
        let rowBytes = CVPixelBufferGetWidth(a) * 8
        for y in 0..<CVPixelBufferGetHeight(a) where memcmp(pa + y * sa, pb + y * sb, rowBytes) != 0 { return false }
        return true
    }

    func testStepTimesAreSetAndDoNotChangeThePicture() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        for i in 0..<f.count {
            let (p, n) = neighbours(f, i)
            let plain = try shared.blurSync(previous: p, current: f[i], next: n, amount: 1.5)
            var times = SyncStepTimes(flowPrevious: 9, flowNext: 9, smear: 9)   // must be reset at entry
            let timed = try shared.blurSync(previous: p, current: f[i], next: n, amount: 1.5, times: &times)
            XCTAssertTrue(bytesEqual(plain, timed), "frame \(i): picture differs when times are asked for")
            XCTAssertGreaterThan(times.smear, 0, "frame \(i)")
            if p != nil { XCTAssertGreaterThan(times.flowPrevious, 0, "frame \(i)") } else { XCTAssertEqual(times.flowPrevious, 0) }
            if n != nil { XCTAssertGreaterThan(times.flowNext, 0, "frame \(i)") } else { XCTAssertEqual(times.flowNext, 0) }
        }
        var times = SyncStepTimes.zero
        _ = try shared.blurSync(previous: f[2], current: f[3], next: nil, amount: 1.5, times: &times)
        XCTAssertGreaterThan(times.flowPrevious, 0)
        XCTAssertEqual(times.flowNext, 0)
        _ = try shared.blurSync(previous: nil, current: f[3], next: f[4], amount: 1.5, times: &times)
        XCTAssertEqual(times.flowPrevious, 0)
        XCTAssertGreaterThan(times.flowNext, 0)
    }

    func testStepTimesZeroForCopyPath() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        var times = SyncStepTimes(flowPrevious: 5, flowNext: 5, smear: 5)
        _ = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 0, times: &times)
        XCTAssertEqual(times, .zero)
    }

    func testRandomOrderGivesSamePictures() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        var inOrder: [CVPixelBuffer] = []
        for i in 0..<f.count {
            let (p, n) = neighbours(f, i)
            inOrder.append(try shared.blurSync(previous: p, current: f[i], next: n, amount: 1.5))
        }
        for i in [7, 2, 11, 0, 5, 9, 1, 10, 3, 8, 4, 6] {
            let (p, n) = neighbours(f, i)
            let again = try shared.blurSync(previous: p, current: f[i], next: n, amount: 1.5)
            XCTAssertLessThan(meanAbsDiff(again, inOrder[i]), 1e-3, "frame \(i)")
        }
    }

    func testAbsentNeighbours() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let first = try shared.blurSync(previous: nil, current: f[0], next: f[1], amount: 1.5)
        let last = try shared.blurSync(previous: f[10], current: f[11], next: nil, amount: 1.5)
        for out in [first, last] {
            XCTAssertEqual(CVPixelBufferGetWidth(out), w)
            XCTAssertEqual(CVPixelBufferGetHeight(out), h)
        }
        XCTAssertGreaterThan(meanAbsDiff(first, f[0]), 1e-4, "first frame is blurred from its next frame")
        XCTAssertGreaterThan(meanAbsDiff(last, f[11]), 1e-4, "last frame is blurred from its previous frame")
    }

    func testBothAbsentAndZeroAmountReturnACopy() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let alone = try shared.blurSync(previous: nil, current: f[3], next: nil, amount: 1.5)
        XCTAssertFalse(alone === f[3])
        XCTAssertEqual(meanAbsDiff(alone, f[3]), 0)
        let zero = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 0)
        XCTAssertFalse(zero === f[3])
        XCTAssertEqual(meanAbsDiff(zero, f[3]), 0)
        let nan = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: .nan)
        XCTAssertEqual(meanAbsDiff(nan, f[3]), 0)
    }

    func testAmountIsClampedToTwo() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let two = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 2)
        let five = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 5)
        XCTAssertLessThan(meanAbsDiff(two, five), 1e-3)
    }

    func testFlowTimeoutThrowsAndEngineRecovers() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        XCTAssertThrowsError(try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 1.5, timeout: 0)) { error in
            guard case BlurEngineError.processingFailed(let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "timeout")
        }
        XCTAssertTrue(waitUntilIdle(shared), "late completion must clear inFlight")
        let out = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 1.5)
        XCTAssertGreaterThan(meanAbsDiff(out, f[3]), 1e-4)
    }

    /// When the estimator's own wait runs out, the flow request is still running
    /// inside VideoToolbox, so the process-wide gate must stay taken (other requests are turned away at once)
    /// until the late completion releases it. Before, only the gate class and an estimator against a gate held by
    /// the test were tested; replacing `markHung` by `release` in processSync passed every test.
    func testTimedOutFlowRequestKeepsTheGateUntilItsLateCompletion() throws {
        let f = try frames()
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let other = try FlowEstimator(width: 640, height: 360, quality: .normal)
        let sa = try SyntheticFrames.pan(width: 640, height: 360, shiftX: 0, shiftY: 0, cell: 8, contrast: 1)
        let sb = try SyntheticFrames.pan(width: 640, height: 360, shiftX: 24, shiftY: 4, cell: 8, contrast: 1)
        func idle(_ e: FlowEstimator, _ seconds: Double = 10) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while e.inFlight && Date() < end { Thread.sleep(forTimeInterval: 0.005) }
            return !e.inFlight
        }
        var proven = 0
        for attempt in 0..<20 where proven < 3 {
            XCTAssertTrue(idle(est) && idle(other), "attempt \(attempt): left over from the last one")
            XCTAssertThrowsError(try est.flowSync(from: f[3], to: f[4], timeout: 0)) { error in
                guard case BlurEngineError.processingFailed(let message) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(message, "timeout")
            }
            // Probes while the request may still be running. They only count if it was running before and after
            // both of them (the late completion can win the race on a fast machine; then try again).
            let before = est.inFlight
            var otherMessage: String?
            do { _ = try other.flowSync(from: sa, to: sb, timeout: 0) }
            catch BlurEngineError.processingFailed(let m) { otherMessage = m }
            catch { XCTFail("\(error)") }
            let token = FlowRunGate.shared.acquire(before: Date())
            let after = est.inFlight
            if let token { FlowRunGate.shared.release(token) }
            if before && after {
                proven += 1
                XCTAssertEqual(otherMessage, "flow request busy", "a second estimator must be turned away while the request runs")
                XCTAssertNil(token, "the gate was obtainable while a timed-out request was still running")
            }
            XCTAssertTrue(idle(est), "late completion must clear inFlight")
            XCTAssertTrue(idle(other))
        }
        XCTAssertGreaterThanOrEqual(proven, 1, "the request never outlived the throw: cannot test the gate")
        // The late completion has released the gate.
        let token = FlowRunGate.shared.acquire(before: Date(timeIntervalSinceNow: 5))
        XCTAssertNotNil(token, "the gate was never given back")
        if let token { FlowRunGate.shared.release(token) }
        XCTAssertNoThrow(try est.flowSync(from: f[3], to: f[4], timeout: 10))
    }

    func testFlowTimeoutAfterCalibrationAlsoRecovers() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        _ = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 1.5)   // calibrates
        XCTAssertThrowsError(try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 1.5, timeout: 0))
        XCTAssertTrue(waitUntilIdle(shared))
        XCTAssertNoThrow(try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 1.5))
    }

    func testMetalTimeoutThrowsAndRendererRecovers() throws {
        let f = try frames()
        let flow = try FlowEstimator(width: w, height: h, quality: .normal)
        let smear = try SmearRenderer(width: w, height: h)
        let toPrev = try flow.flowSync(from: f[3], to: f[2], timeout: 10)
        let toNext = try flow.flowSync(from: f[3], to: f[4], timeout: 10)
        XCTAssertThrowsError(try smear.render(previous: f[2], current: f[3], next: f[4],
                                              flowToPrevious: toPrev, flowToNext: toNext,
                                              blurAmount: 1.5, samples: 16, timeout: 0)) { error in
            guard case BlurEngineError.processingFailed(let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "timeout")
        }
        let end = Date().addingTimeInterval(10)
        while smear.inFlight && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(smear.inFlight)
        let out = try smear.render(previous: f[2], current: f[3], next: f[4],
                                   flowToPrevious: toPrev, flowToNext: toNext,
                                   blurAmount: 1.5, samples: 16, timeout: 10)
        XCTAssertGreaterThan(meanAbsDiff(out, f[3]), 1e-4)
    }

    func testWrongSizeAndFormatThrow() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let small = try SyntheticFrames.flat(width: 640, height: 360, color: SIMD4(0, 0, 0, 1))
        XCTAssertThrowsError(try shared.blurSync(previous: nil, current: small, next: nil, amount: 1)) { error in
            guard case BlurEngineError.unsupportedSize(let sw, let sh) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(sw, 640); XCTAssertEqual(sh, 360)
        }
        XCTAssertThrowsError(try shared.blurSync(previous: small, current: f[0], next: nil, amount: 1))
        XCTAssertThrowsError(try shared.blurSync(previous: nil, current: f[0], next: small, amount: 1))
        var bgra: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &bgra)
        XCTAssertThrowsError(try shared.blurSync(previous: nil, current: bgra!, next: nil, amount: 1))
    }

    func testWorksFromAPlainThread() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        final class Result: @unchecked Sendable { var buffer: CVPixelBuffer?; var error: Error? }
        let result = Result()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do { result.buffer = try shared.blurSync(previous: f[2], current: f[3], next: f[4], amount: 1.5) }
            catch { result.error = error }
            done.signal()
        }
        thread.start()
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success)
        XCTAssertNil(result.error)
        XCTAssertNotNil(result.buffer)
    }

    func testEightThreadsTakingTurnsUnderALock() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let lock = NSLock()
        final class Slots: @unchecked Sendable { var out = [CVPixelBuffer?](repeating: nil, count: 8); var errors = 0 }
        let slots = Slots()
        let group = DispatchGroup()
        for t in 0..<8 {
            group.enter()
            let thread = Thread {
                let i = t + 2
                lock.lock()
                do { slots.out[t] = try shared.blurSync(previous: f[i - 1], current: f[i], next: f[i + 1], amount: 1.5) }
                catch { slots.errors += 1 }
                lock.unlock()
                group.leave()
            }
            thread.stackSize = 8 << 20
            thread.start()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 120), .success)
        XCTAssertEqual(slots.errors, 0)
        // Same picture as a calm, single-threaded call.
        for t in 0..<8 {
            let i = t + 2
            let expected = try shared.blurSync(previous: f[i - 1], current: f[i], next: f[i + 1], amount: 1.5)
            XCTAssertLessThan(meanAbsDiff(try XCTUnwrap(slots.out[t]), expected), 1e-3, "thread \(t)")
        }
    }

    // MARK: - Shared motion analysis

    func testSwappedExchangesForwardAndBackward() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let p = try shared.flowSync(from: f[3], to: f[4], timeout: 10)
        let s = p.swapped
        XCTAssertTrue(s.forward === p.backward)
        XCTAssertTrue(s.backward === p.forward)
        XCTAssertEqual(s.scaleX, p.scaleX)
        XCTAssertEqual(s.scaleY, p.scaleY)
        // The public init keeps what it is given.
        let made = FlowPair(forward: p.forward, backward: p.backward, scaleX: 2, scaleY: 4)
        XCTAssertTrue(made.forward === p.forward)
        XCTAssertTrue(made.backward === p.backward)
        XCTAssertEqual(made.scaleX, 2)
        XCTAssertEqual(made.scaleY, 4)
        XCTAssertTrue(made.swapped.swapped.forward === p.forward)
    }

    /// Plumbing only: handing renderSync the flows that blurSync computes itself gives blurSync's bytes.
    /// It does not test VideoToolbox symmetry; that is `fmbbench swapcheck`'s job.
    func testRenderSyncWithReadyFlowsEqualsBlurSync() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        for i in 0..<f.count {
            let (p, n) = neighbours(f, i)
            let expected = try shared.blurSync(previous: p, current: f[i], next: n, amount: 1.5)
            let fromPrevious = try p.map { try shared.flowSync(from: f[i], to: $0, timeout: 10).swapped }
            let toNext = try n.map { try shared.flowSync(from: f[i], to: $0, timeout: 10) }
            let got = try shared.renderSync(previous: p, current: f[i], next: n, flowFromPrevious: fromPrevious,
                                            flowToNext: toNext, amount: 1.5)
            XCTAssertTrue(bytesEqual(got, expected), "frame \(i)")
            XCTAssertFalse(got === f[i])
        }
    }

    func testRenderSyncAmountZeroIsACopyAndRunsNoFlow() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let zero = try shared.renderSync(previous: f[2], current: f[3], next: f[4], flowFromPrevious: nil,
                                         flowToNext: nil, amount: 0)
        XCTAssertFalse(zero === f[3])
        XCTAssertTrue(bytesEqual(zero, f[3]))
        let nan = try shared.renderSync(previous: f[2], current: f[3], next: f[4], flowFromPrevious: nil,
                                        flowToNext: nil, amount: .nan)
        XCTAssertTrue(bytesEqual(nan, f[3]))
        let alone = try shared.renderSync(previous: nil, current: f[3], next: nil, flowFromPrevious: nil,
                                          flowToNext: nil, amount: 1.5)
        XCTAssertTrue(bytesEqual(alone, f[3]))
    }

    func testFlowSyncTimeoutKeepsInFlight() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        XCTAssertThrowsError(try shared.flowSync(from: f[3], to: f[4], timeout: 0)) { error in
            guard case BlurEngineError.processingFailed(let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "timeout")
        }
        XCTAssertTrue(waitUntilIdle(shared), "late completion must clear inFlight")
        let pair = try shared.flowSync(from: f[3], to: f[4], timeout: 10)
        XCTAssertGreaterThan(pair.scaleX, 0)
    }

    func testFlowSyncWrongSizeThrows() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let small = try SyntheticFrames.flat(width: 640, height: 360, color: SIMD4(0, 0, 0, 1))
        XCTAssertThrowsError(try shared.flowSync(from: small, to: f[0], timeout: 10))
        XCTAssertThrowsError(try shared.flowSync(from: f[0], to: small, timeout: 10))
    }
    // MARK: - Pooled output

    func testRenderSyncIntoGivenOutputWritesThatBuffer() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let fromPrevious = try shared.flowSync(from: f[3], to: f[4], timeout: 10).swapped
        let toNext = try shared.flowSync(from: f[4], to: f[5], timeout: 10)
        let plain = try shared.renderSync(previous: f[3], current: f[4], next: f[5], flowFromPrevious: fromPrevious,
                                          flowToNext: toNext, amount: 1.5)
        // A used output (dirty content) must be overwritten completely.
        let out = try PixelBuffers.make(width: w, height: h)
        PixelBuffers.fill(out, SIMD4(0.25, 0.5, 0.75, 1))
        let got = try shared.renderSync(previous: f[3], current: f[4], next: f[5], flowFromPrevious: fromPrevious,
                                        flowToNext: toNext, amount: 1.5, output: out)
        XCTAssertTrue(got === out)
        XCTAssertTrue(bytesEqual(got, plain))
        // The copy path writes into it too.
        PixelBuffers.fill(out, SIMD4(0.25, 0.5, 0.75, 1))
        let copy = try shared.renderSync(previous: f[3], current: f[4], next: f[5], flowFromPrevious: nil,
                                         flowToNext: nil, amount: 0, output: out)
        XCTAssertTrue(copy === out)
        XCTAssertTrue(bytesEqual(copy, f[4]))
        PixelBuffers.fill(out, SIMD4(0.25, 0.5, 0.75, 1))
        let alone = try shared.renderSync(previous: nil, current: f[4], next: nil, flowFromPrevious: nil,
                                          flowToNext: nil, amount: 1.5, output: out)
        XCTAssertTrue(alone === out)
        XCTAssertTrue(bytesEqual(alone, f[4]))
    }

    func testRenderSyncRejectsWrongOutputBuffer() throws {
        let f = try frames()
        let shared = try SharedBlurEngine(width: w, height: h)
        let small = try PixelBuffers.make(width: 640, height: 360)
        XCTAssertThrowsError(try shared.renderSync(previous: f[3], current: f[4], next: f[5], flowFromPrevious: nil,
                                                   flowToNext: nil, amount: 1.5, output: small))
        XCTAssertThrowsError(try shared.renderSync(previous: nil, current: f[4], next: nil, flowFromPrevious: nil,
                                                   flowToNext: nil, amount: 0, output: small))
        var other: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
                                      kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &other),
                       kCVReturnSuccess)
        XCTAssertThrowsError(try shared.renderSync(previous: f[3], current: f[4], next: f[5], flowFromPrevious: nil,
                                                   flowToNext: nil, amount: 1.5, output: try XCTUnwrap(other))) { error in
            guard case BlurEngineError.processingFailed(let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "output is not 64RGBAHalf")
        }
        XCTAssertFalse(shared.inFlight)
        // The engine still works afterwards.
        XCTAssertNoThrow(try shared.renderSync(previous: nil, current: f[4], next: nil, flowFromPrevious: nil,
                                               flowToNext: nil, amount: 1.5))
    }
}
