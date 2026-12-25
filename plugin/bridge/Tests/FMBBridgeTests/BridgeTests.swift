import CFMB
import CoreVideo
import Foundation
import XCTest
@testable import FMBBridge
@testable import BlurEngine

private let F8 = Int32(FMB_FORMAT_BGRA8.rawValue)
private let F32 = Int32(FMB_FORMAT_BGRA32F.rawValue)

// MARK: - Conversion

final class ConversionTests: XCTestCase {
    private func roundTrip(_ src: HostBuf, into dst: HostBuf) throws {
        let pb = try PixelBuffers.make(width: src.width, height: src.height)
        try FrameConvert.toHalf(src.host, into: pb)
        try FrameConvert.fromHalf(pb, into: dst.host)
    }

    func testBGRA8RoundTripExactForEveryLayout() throws {
        for (pad, neg) in [(0, false), (24, false), (0, true), (40, true)] {
            let src = HostBuf(width: 97, height: 61, format: F8, pad: pad, negative: neg)
            src.fillRandom(seed: 7)
            let dst = HostBuf(width: 97, height: 61, format: F8, pad: pad, negative: neg)
            try roundTrip(src, into: dst)
            for y in 0..<61 { for x in 0..<97 { XCTAssertEqual(src.get(x, y), dst.get(x, y), "pad \(pad) neg \(neg) at \(x),\(y)") } }
            XCTAssertTrue(src.guardsIntact()); XCTAssertTrue(dst.guardsIntact())
        }
    }

    func testBGRA8MeaningIsValueOver255AndChannelsAreSwapped() throws {
        let src = HostBuf(width: 4, height: 2, format: F8)
        src.set(1, 1, [10.0 / 255, 20.0 / 255, 30.0 / 255, 1])   // b g r a
        let pb = try PixelBuffers.make(width: 4, height: 2)
        try FrameConvert.toHalf(src.host, into: pb)
        let p = PixelBuffers.read(pb, x: 1, y: 1)               // r g b a
        XCTAssertEqual(Double(p.x), 30.0 / 255, accuracy: 1e-3)
        XCTAssertEqual(Double(p.y), 20.0 / 255, accuracy: 1e-3)
        XCTAssertEqual(Double(p.z), 10.0 / 255, accuracy: 1e-3)
        XCTAssertEqual(Double(p.w), 1, accuracy: 1e-6)
    }

    func testBGRA32FRoundTripWithinHalfPrecision() throws {
        for (pad, neg) in [(0, false), (48, false), (0, true), (16, true)] {
            let src = HostBuf(width: 83, height: 47, format: F32, pad: pad, negative: neg)
            src.fillRandom(seed: 11, floats: true)
            let dst = HostBuf(width: 83, height: 47, format: F32, pad: pad, negative: neg)
            try roundTrip(src, into: dst)
            for y in 0..<47 { for x in 0..<83 {
                let a = src.get(x, y), b = dst.get(x, y)
                for c in 0..<4 {
                    let tol = max(abs(a[c]), pow(2, -14)) * pow(2, -11)
                    XCTAssertLessThanOrEqual(abs(a[c] - b[c]), tol, "pad \(pad) neg \(neg) at \(x),\(y) ch \(c)")
                }
            } }
            XCTAssertTrue(src.guardsIntact()); XCTAssertTrue(dst.guardsIntact())
        }
    }

    func testBGRA32FNegativesNaNAndHugeValues() throws {
        let src = HostBuf(width: 4, height: 1, format: F32)
        src.set(0, 0, [-0.5, Double.nan, 1.5, 2])
        src.set(1, 0, [-Double.infinity, 1e9, 0.25, Double.infinity])
        let dst = HostBuf(width: 4, height: 1, format: F32)
        try roundTrip(src, into: dst)
        XCTAssertEqual(dst.get(0, 0), [0, 0, 1.5, 2])               // negatives and NaN become 0, above 1 stays
        XCTAssertEqual(dst.get(1, 0), [0, 65504, 0.25, 65504])      // held at the largest half
    }

    func testNegativeRowBytesKeepRowOrder() throws {
        // Row y of the host picture must come back as row y, whatever the sign of rowBytes, also when the
        // pictures differ in sign.
        let src = HostBuf(width: 16, height: 9, format: F8, negative: true)
        for y in 0..<9 { for x in 0..<16 { src.set(x, y, [Double(y) / 10, Double(x) / 20, 0.5, 1]) } }
        let pb = try PixelBuffers.make(width: 16, height: 9)
        try FrameConvert.toHalf(src.host, into: pb)
        let top = PixelBuffers.read(pb, x: 3, y: 0), bottom = PixelBuffers.read(pb, x: 3, y: 8)
        XCTAssertEqual(Double(top.z), 0.0, accuracy: 2e-3)          // b of row 0 = 0/10
        XCTAssertEqual(Double(bottom.z), 0.8, accuracy: 2e-3)
        let dst = HostBuf(width: 16, height: 9, format: F8, negative: false)
        try FrameConvert.fromHalf(pb, into: dst.host)
        for y in 0..<9 { for x in 0..<16 { XCTAssertEqual(src.get(x, y), dst.get(x, y)) } }
    }

    func testResizedNeighbourHasTheSizeOfTheEngine() throws {
        let src = HostBuf(width: 77, height: 43, format: F8)
        src.fillPan(frame: 0)
        let pb = try PixelBuffers.make(width: 64, height: 36)
        try FrameConvert.toHalfResized(src.host, into: pb)
        XCTAssertEqual(CVPixelBufferGetWidth(pb), 64)
        let flat = HostBuf(width: 77, height: 43, format: F32)
        for y in 0..<43 { for x in 0..<77 { flat.set(x, y, [0.25, 0.5, 0.75, 1]) } }
        try FrameConvert.toHalfResized(flat.host, into: pb)
        let p = PixelBuffers.read(pb, x: 30, y: 20)
        XCTAssertEqual(Double(p.x), 0.75, accuracy: 2e-3)
        XCTAssertEqual(Double(p.z), 0.25, accuracy: 2e-3)
    }
}

// MARK: - Arguments at the C boundary

final class ArgumentTests: XCTestCase {
    private func make(_ w: Int = 64, _ h: Int = 64, _ f: Int32 = F8) -> HostBuf {
        let b = HostBuf(width: w, height: h, format: f); b.fillPan(frame: 0); return b
    }

    /// Every case must answer FMB_ERR_ARGS and leave `out` (guard bytes included) as it was.
    func testBadArgumentsAreRefusedAndLeaveOutUntouched() {
        let cur = make(), out = make()
        let before = out.bytes()
        func check(_ name: String, _ status: Int32, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(status, FMB_ERR_ARGS.rawValue, name, file: file, line: line)
            XCTAssertEqual(out.bytes(), before, "\(name): out changed", file: file, line: line)
        }
        check("NaN amount", call(cur, prev: nil, next: nil, amount: .nan, out: out))
        check("negative amount", call(cur, prev: nil, next: nil, amount: -0.1, out: out))
        check("infinite amount", call(cur, prev: nil, next: nil, amount: .infinity, out: out))
        check("out one row smaller", call(cur, prev: nil, next: nil, out: make(64, 63)))
        check("out one column smaller", call(cur, prev: nil, next: nil, out: make(63, 64)))
        check("out other format", call(cur, prev: nil, next: nil, out: make(64, 64, F32)))
        let hostile: [(String, (inout fmb_image) -> Void)] = [
            ("zero width", { $0.width = 0 }), ("negative width", { $0.width = -4 }),
            ("zero height", { $0.height = 0 }), ("negative height", { $0.height = -1 }),
            ("huge width", { $0.width = Int32.max }),
            ("unknown format", { $0.format = 7 }), ("format 0", { $0.format = 0 }),
            ("rowBytes too small", { $0.rowBytes = 64 * 4 - 1 }),
            ("negative rowBytes too small", { $0.rowBytes = -(64 * 4 - 1) }),
            ("rowBytes zero", { $0.rowBytes = 0 }),
            ("NULL data", { $0.data = nil }),
        ]
        for (name, edit) in hostile {
            var bad = cur.img; edit(&bad)
            let status = withUnsafePointer(to: &bad) { b in out.withImage { o in fmbBlur(b, nil, nil, 1, o, 0) } }
            check("current: \(name)", status)
            var badOut = out.img; edit(&badOut)
            let status2 = cur.withImage { c in withUnsafePointer(to: &badOut) { o in fmbBlur(c, nil, nil, 1, o, 0) } }
            check("out: \(name)", status2)
            var badNb = cur.img; edit(&badNb)
            let status3 = cur.withImage { c in out.withImage { o in withUnsafePointer(to: &badNb) { n in fmbBlur(c, nil, n, 1, o, 0) } } }
            check("next: \(name)", status3)
        }
        XCTAssertEqual(fmbBlur(nil, nil, nil, 1, nil, 0), FMB_ERR_ARGS.rawValue)
        XCTAssertEqual(cur.withImage { fmbBlur($0, nil, nil, 1, nil, 0) }, FMB_ERR_ARGS.rawValue)
        XCTAssertEqual(out.withImage { fmbBlur(nil, nil, nil, 1, $0, 0) }, FMB_ERR_ARGS.rawValue)
        XCTAssertTrue(out.guardsIntact())
    }

    func testPaddedRowBytesAreAccepted() {
        let img = HostBuf(width: 64, height: 64, format: F8, pad: 100)
        XCTAssertNotNil(img.host)
    }
}

// MARK: - Pictures through the real engine

final class PictureTests: XCTestCase {
    private let w = 640, h = 360

    private func frames(_ format: Int32, count: Int = 12, width: Int? = nil, height: Int? = nil,
                        negative: Bool = true) -> [HostBuf] {
        (0..<count).map { i in
            let b = HostBuf(width: width ?? w, height: height ?? h, format: format, pad: 32, negative: negative)
            b.fillPan(frame: i); return b
        }
    }

    override func setUp() { Bridge.registry.shutdown() }
    override func tearDown() { Bridge.registry = Bridge.makeRegistry() }

    private func reference(_ f: [HostBuf], _ i: Int, format: Int32, amount: Float = 1.5) throws -> HostBuf {
        let engine = try SharedBlurEngine(width: w, height: h)
        func half(_ b: HostBuf) throws -> CVPixelBuffer {
            let pb = try PixelBuffers.make(width: w, height: h); try FrameConvert.toHalf(b.host, into: pb); return pb
        }
        let result = try engine.blurSync(previous: i > 0 ? try half(f[i - 1]) : nil, current: try half(f[i]),
                                         next: i + 1 < f.count ? try half(f[i + 1]) : nil, amount: amount)
        let out = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
        try FrameConvert.fromHalf(result, into: out.host)
        return out
    }

    private func runPan(_ format: Int32) throws {
        let f = frames(format)
        let engine = try SharedBlurEngine(width: w, height: h)   // one reference engine for all frames
        func half(_ b: HostBuf) throws -> CVPixelBuffer {
            let pb = try PixelBuffers.make(width: w, height: h); try FrameConvert.toHalf(b.host, into: pb); return pb
        }
        var worst = 1000.0
        var blurredSomething = false
        for i in 0..<f.count {
            let out = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
            var status = FMB_PASS_THROUGH.rawValue
            // The first call of a size builds its engine; a call during the build passes through.
            for _ in 0..<40 where status != FMB_OK.rawValue {
                status = call(f[i], prev: i > 0 ? f[i - 1] : nil, next: i + 1 < f.count ? f[i + 1] : nil, out: out)
                if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.25) }
            }
            XCTAssertEqual(status, FMB_OK.rawValue, "frame \(i)")
            XCTAssertTrue(out.guardsIntact())
            let result = try engine.blurSync(previous: i > 0 ? try half(f[i - 1]) : nil, current: try half(f[i]),
                                             next: i + 1 < f.count ? try half(f[i + 1]) : nil, amount: 1.5)
            let expected = HostBuf(width: w, height: h, format: format, pad: 32, negative: true)
            try FrameConvert.fromHalf(result, into: expected.host)
            worst = min(worst, psnr(out, expected))
            if psnr(out, f[i]) < 60 { blurredSomething = true }
        }
        XCTAssertGreaterThanOrEqual(worst, 50, "worst PSNR against SharedBlurEngine.blurSync, format \(format)")
        XCTAssertTrue(blurredSomething, "the picture was not blurred at all")
        print("pan format \(format): worst PSNR vs blurSync \(worst) dB")
    }

    func testPanEqualsEngineBGRA8() throws { try runPan(F8) }
    func testPanEqualsEngineBGRA32F() throws { try runPan(F32) }

    private func blurOK(_ cur: HostBuf, prev: HostBuf?, next: HostBuf?, out: HostBuf) -> Int32 {
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<40 where status != FMB_OK.rawValue {
            status = call(cur, prev: prev, next: next, out: out)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.25) }
        }
        return status
    }

    func testNeighbourOfOtherSizeAndFormat() throws {
        let f = frames(F8)
        let ref = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(blurOK(f[5], prev: f[4], next: f[6], out: ref), FMB_OK.rawValue)
        // Neighbour 1.2x larger (picture of the same scene, scaled).
        let bigPrev = HostBuf(width: w * 6 / 5, height: h * 6 / 5, format: F8)
        for y in 0..<bigPrev.height { for x in 0..<bigPrev.width { bigPrev.set(x, y, f[4].get(x * 5 / 6, y * 5 / 6)) } }
        let out1 = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(call(f[5], prev: bigPrev, next: f[6], out: out1), FMB_OK.rawValue)
        XCTAssertTrue(out1.guardsIntact())
        // Neighbour in the other format.
        let floatNext = HostBuf(width: w, height: h, format: F32, pad: 8)
        for y in 0..<h { for x in 0..<w { floatNext.set(x, y, f[6].get(x, y)) } }
        let out2 = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(call(f[5], prev: f[4], next: floatNext, out: out2), FMB_OK.rawValue)
        XCTAssertGreaterThanOrEqual(psnr(out2, ref), 45, "other format neighbour")
        XCTAssertGreaterThanOrEqual(psnr(out1, ref), 20, "larger neighbour")
        // Smaller neighbour.
        let small = HostBuf(width: w / 2, height: h / 2, format: F8)
        for y in 0..<small.height { for x in 0..<small.width { small.set(x, y, f[4].get(x * 2, y * 2)) } }
        let out3 = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(call(f[5], prev: small, next: f[6], out: out3), FMB_OK.rawValue)
        XCTAssertTrue(out3.guardsIntact())
    }

    func testNeighbourBeyondTheEngineSideLimitIsAbsent() {
        let f = frames(F8)
        let plain = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(blurOK(f[5], prev: nil, next: f[6], out: plain), FMB_OK.rawValue)
        // Wide and thin, and tall and thin: far beyond 8192 on one side, but tiny in memory.
        let wide = HostBuf(width: 9000, height: 4, format: F8)
        let tall = HostBuf(width: 4, height: 9000, format: F8)
        let o1 = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(blurOK(f[5], prev: wide, next: f[6], out: o1), FMB_OK.rawValue)
        XCTAssertGreaterThanOrEqual(psnr(o1, plain), 55, "wide neighbour is treated as absent")
        let o2 = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(blurOK(f[5], prev: tall, next: f[6], out: o2), FMB_OK.rawValue)
        XCTAssertGreaterThanOrEqual(psnr(o2, plain), 55, "tall neighbour is treated as absent")
        XCTAssertTrue(o1.guardsIntact()); XCTAssertTrue(o2.guardsIntact())
    }

    func testAbsentNeighboursAndFirstAndLastFrame() {
        let f = frames(F8)
        let out = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(blurOK(f[0], prev: nil, next: f[1], out: out), FMB_OK.rawValue)
        XCTAssertEqual(blurOK(f[11], prev: f[10], next: nil, out: out), FMB_OK.rawValue)
        let both = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(blurOK(f[3], prev: nil, next: nil, out: both), FMB_OK.rawValue)
        XCTAssertGreaterThanOrEqual(psnr(both, f[3]), 55, "no neighbours: a copy")
        let zero = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        XCTAssertEqual(call(f[3], prev: f[2], next: f[4], amount: 0, out: zero), FMB_OK.rawValue)
        XCTAssertGreaterThanOrEqual(psnr(zero, f[3]), 55, "amount 0: a copy")
    }

    /// Every call runs its own motion analysis (no flow pair is kept or reused), so flow requests of the three sizes
    /// really overlap between the threads: this is the guard for the VideoToolbox defect described below.
    func testSixteenThreadsThreeSizesEqualSingleThread() throws {
        try runSixteenThreads(cached: false)
    }

    /// The same load with the flow cache on (the default): the pictures must equal the cache-off single-thread
    /// pictures, and pairs must really have been reused.
    func testSixteenThreadsThreeSizesWithTheFlowCacheEqualSingleThreadWithout() throws {
        try runSixteenThreads(cached: true)
    }

    private func runSixteenThreads(cached: Bool) throws {
        // 100 calls per thread; the thread-sanitizer run is slow and sets FMB_TEST_ITERATIONS lower.
        let iterations = Int(ProcessInfo.processInfo.environment["FMB_TEST_ITERATIONS"] ?? "") ?? 100
        // A debug build on a busy machine can need more than the real lock limit (10 s) when 16
        // threads queue for one engine; a thread that gave up would answer PASS_THROUGH, which is correct
        // behaviour but not what this test is about.
        var cfg = Registry.Config.fourSlots(); cfg.lockTimeout = 120
        // Flow cache: the baselines always run without it (every pair computed). The 16-thread phase of
        // the main test does too; the cached variant switches it on after the baselines.
        cfg.flowCacheCapacity = 0
        Bridge.registry = Bridge.makeRegistry(config: cfg)
        let sizes = [(640, 360), (512, 288), (448, 256)]
        var inputs: [[HostBuf]] = []
        var singles: [[HostBuf]] = []
        for (sw, sh) in sizes {
            let f = frames(F8, count: 8, width: sw, height: sh)
            inputs.append(f)
            var outs: [HostBuf] = []
            for i in 0..<8 {
                let o = HostBuf(width: sw, height: sh, format: F8, pad: 32, negative: true)
                XCTAssertEqual(blurOK(f[i], prev: i > 0 ? f[i - 1] : nil, next: i < 7 ? f[i + 1] : nil, out: o), FMB_OK.rawValue)
                outs.append(o)
            }
            singles.append(outs)
        }
        if cached {
            cfg.flowCacheCapacity = FlowCache.capacity
            Bridge.registry.shutdown()
            Bridge.registry = Bridge.makeRegistry(config: cfg)
            // Engines are made before the threads start (a call that asks too soon after a creation passes through).
            for (s, (sw, sh)) in sizes.enumerated() {
                var st: Int32 = -1
                // Up to 60 s: under the thread sanitizer the first engine build took more than the 3 s tried before.
                for _ in 0..<240 where st != FMB_OK.rawValue {
                    let o = HostBuf(width: sw, height: sh, format: F8, pad: 32, negative: true)
                    st = call(inputs[s][0], prev: nil, next: inputs[s][1], out: o)
                    if st != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.25) }
                }
                XCTAssertEqual(st, FMB_OK.rawValue, "engine \(sw)x\(sh) is ready")
            }
        } else {
            for (sw, sh) in sizes { XCTAssertEqual(Bridge.registry.flowCacheCount(width: sw, height: sh), 0) }
        }
        let bad = NSLock()
        nonisolated(unsafe) var failureText: [String] = []
        nonisolated(unsafe) var outliers = 0
        nonisolated(unsafe) var hardFailures = 0
        let group = DispatchGroup()
        for t in 0..<16 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                for n in 0..<iterations {
                    let s = (t + n) % 3, i = (t * 7 + n) % 8
                    let (sw, sh) = sizes[s]
                    let o = HostBuf(width: sw, height: sh, format: F8, pad: 32, negative: true)
                    let f = inputs[s]
                    let st = call(f[i], prev: i > 0 ? f[i - 1] : nil, next: i < 7 ? f[i + 1] : nil, out: o)
                    var ok = st == FMB_OK.rawValue
                    var p = 0.0
                    if ok { p = psnr(o, singles[s][i]); ok = p >= 50 }
                    if !ok {
                        // Any status other than FMB_OK, and any picture that differs from the single-thread
                        // picture, is a failure. (Before the process-wide flow lock in the engine, about 1 call in
                        // 7000 came back with another blur when flow requests of several sizes overlapped:
                        // VideoToolbox handed one session the previous result of that session.)
                        // Diagnostics: ask again at once (a one-off difference or a wrong baseline?).
                        let o2 = HostBuf(width: sw, height: sh, format: F8, pad: 32, negative: true)
                        let st2 = call(f[i], prev: i > 0 ? f[i - 1] : nil, next: i < 7 ? f[i + 1] : nil, out: o2)
                        let again = st2 == FMB_OK.rawValue ? psnr(o2, singles[s][i]) : -1
                        bad.lock()
                        if st == FMB_OK.rawValue && st2 == FMB_OK.rawValue && again >= 50 { outliers += 1 } else { hardFailures += 1 }
                        failureText.append("thread \(t) call \(n) size \(sw)x\(sh) frame \(i): status \(st) psnr \(p) dB, asked again: status \(st2) psnr \(again) dB, result vs unblurred input \(st == FMB_OK.rawValue ? psnr(o, f[i]) : -1) dB, baseline vs unblurred input \(psnr(singles[s][i], f[i])) dB; \(st == FMB_OK.rawValue ? diffMap(o, singles[s][i]) : "")"); bad.unlock()
                    }
                }
            }
        }
        group.wait()
        print("16 threads: \(outliers) outlier picture(s), \(hardFailures) hard failure(s) in \(16 * iterations) calls \(failureText.prefix(3))")
        XCTAssertEqual(hardFailures, 0, failureText.prefix(5).joined(separator: "; "))
        XCTAssertEqual(outliers, 0, "a picture differs from the single-thread picture: " + failureText.prefix(5).joined(separator: "; "))
        XCTAssertLessThanOrEqual(Bridge.registry.liveEngineCount, 3)
        for (sw, sh) in sizes {
            let kept = Bridge.registry.flowCacheCount(width: sw, height: sh)
            if cached { XCTAssertGreaterThan(kept, 0, "\(sw)x\(sh): pairs were kept") } else { XCTAssertEqual(kept, 0, "\(sw)x\(sh): the run kept no pair, so every call ran its flows") }
        }
    }
}

// MARK: - Fair lock

final class FairLockTests: XCTestCase {
    func testHandsOverInTheOrderThreadsAsked() {
        let lock = FairLock()
        lock.lock()
        let order = ResultList()
        let group = DispatchGroup()
        for i in 0..<12 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                XCTAssertTrue(lock.lock(before: Date(timeIntervalSinceNow: 10)))
                order.add(Int32(i), 0)
                lock.unlock()
            }
            // Wait until that thread is queued, so the order of asking is known.
            let end = Date().addingTimeInterval(5)
            while lock.waiting < i + 1 && Date() < end { Thread.sleep(forTimeInterval: 0.002) }
        }
        lock.unlock()
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(order.all.map { $0.0 }, (0..<12).map { Int32($0) })
    }

    func testAThreadThatLetGoCannotJumpTheQueue() {
        let lock = FairLock()
        lock.lock()
        let got = Flag()
        let group = DispatchGroup(); group.enter()
        Thread.detachNewThread { _ = lock.lock(before: Date(timeIntervalSinceNow: 5)); got.set(true); lock.unlock(); group.leave() }
        while lock.waiting < 1 { Thread.sleep(forTimeInterval: 0.002) }
        lock.unlock()
        // The lock was handed to the waiter: this thread (which asks at once) is behind it, or waits for it.
        XCTAssertTrue(lock.lock(before: Date(timeIntervalSinceNow: 5)))
        XCTAssertTrue(got.value, "the waiter must have had its turn first")
        lock.unlock()
        group.wait()
    }

    func testTimeoutLeavesTheQueueAndTryLockNeverJumpsIt() {
        let lock = FairLock()
        lock.lock()
        let t = Date()
        XCTAssertFalse(lock.lock(before: Date(timeIntervalSinceNow: 0.2)))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t), 0.15)
        XCTAssertEqual(lock.waiting, 0)
        XCTAssertFalse(lock.tryLock())
        lock.unlock()
        XCTAssertTrue(lock.tryLock())
        XCTAssertFalse(lock.tryLock())
        lock.unlock()
        // A waiter is queued: tryLock must not take the free-looking lock from under it.
        lock.lock()
        let group = DispatchGroup(); group.enter()
        Thread.detachNewThread { _ = lock.lock(before: Date(timeIntervalSinceNow: 5)); Thread.sleep(forTimeInterval: 0.3); lock.unlock(); group.leave() }
        while lock.waiting < 1 { Thread.sleep(forTimeInterval: 0.002) }
        lock.unlock()
        XCTAssertFalse(lock.tryLock())
        group.wait()
        XCTAssertTrue(lock.tryLock()); lock.unlock()
    }

    func testMutualExclusionUnderContention() {
        let lock = FairLock()
        nonisolated(unsafe) var counter = 0
        nonisolated(unsafe) var inside = 0
        nonisolated(unsafe) var overlaps = 0
        let group = DispatchGroup()
        for _ in 0..<16 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                for k in 0..<500 {
                    let ok = k % 7 == 0 ? lock.lock(before: Date(timeIntervalSinceNow: 5)) : { lock.lock(); return true }()
                    guard ok else { continue }
                    inside += 1; if inside != 1 { overlaps += 1 }
                    counter += 1
                    inside -= 1
                    lock.unlock()
                }
            }
        }
        group.wait()
        XCTAssertEqual(overlaps, 0)
        XCTAssertEqual(counter, 16 * 500)
        XCTAssertEqual(lock.waiting, 0)
    }
}

// MARK: - The real engine under export-like load and under a busy flow gate

final class RealEngineLoadTests: XCTestCase {
    override func setUp() { Bridge.registry.shutdown(); Bridge.registry = Bridge.makeRegistry() }
    override func tearDown() { Bridge.registry = Bridge.makeRegistry() }

    /// The reason for the long lock wait: about 40 render threads of an export queue for
    /// one 2560x1440 engine, with the DEFAULT limits and a cold start. With a 2 s lock limit, 12 to 44%
    /// of the frames of such a burst came back unblurred.
    func testFortyThreadsAtFullHDWithDefaultLimitsPassNoFrameThrough() {
        let w = 2560, h = 1440
        let threads = Int(ProcessInfo.processInfo.environment["FMB_TEST_BURST_THREADS"] ?? "") ?? 40
        let perThread = Int(ProcessInfo.processInfo.environment["FMB_TEST_BURST_FRAMES"] ?? "") ?? 5
        XCTAssertGreaterThanOrEqual(Registry.Config.fourSlots().lockTimeout, 10)
        // The default limits, but no flow cache: every call runs both motion analyses, as every frame of an export
        // does on a first render (with the cache, the same three frames would make this about 5 times lighter).
        var cfg = Registry.Config.fourSlots(); cfg.flowCacheCapacity = 0
        Bridge.registry.shutdown()
        Bridge.registry = Bridge.makeRegistry(config: cfg)
        let f = (0..<3).map { i -> HostBuf in
            let b = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true); b.fillPanFast(frame: i); return b
        }
        let statusLock = NSLock()
        nonisolated(unsafe) var statuses: [Int32] = []
        let start = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        for _ in 0..<threads {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                let out = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
                start.wait()
                for _ in 0..<perThread {
                    let st = call(f[1], prev: f[0], next: f[2], out: out)
                    statusLock.lock(); statuses.append(st); statusLock.unlock()
                }
            }
        }
        let t0 = Date()
        for _ in 0..<threads { start.signal() }
        group.wait()
        let ok = statuses.filter { $0 == FMB_OK.rawValue }.count
        print("burst: \(threads) threads x \(perThread) frames at \(w)x\(h): \(ok) blurred, \(statuses.count - ok) not, \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        XCTAssertEqual(statuses.count, threads * perThread)
        XCTAssertEqual(ok, statuses.count, "frames that were not blurred: \(Dictionary(grouping: statuses, by: { $0 }).mapValues { $0.count })")
        XCTAssertEqual(Bridge.registry.passedThrough, 0)
        XCTAssertEqual(Bridge.registry.timeoutCount, 0)
        XCTAssertEqual(Bridge.registry.flowCacheCount(width: w, height: h), 0, "no pair was kept, so every call ran its flows")
    }

    /// With the real engine: somebody else holds the process-wide flow gate, the
    /// blur cannot get its flow request in time, and the bridge answers an engine error: no engine retired, no
    /// timeout counted, and the next call (gate free again) is blurred.
    func testBusyFlowGateIsAnEngineErrorAndNotATimeout() {
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 3
        Bridge.registry = Bridge.makeRegistry(config: cfg)
        let w = 640, h = 360
        let f = (0..<3).map { i -> HostBuf in
            let b = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true); b.fillPanFast(frame: i); return b
        }
        let out = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true)
        // Engine (and its unit calibration) made while the gate is free.
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<20 where status != FMB_OK.rawValue {
            status = call(f[1], prev: f[0], next: f[2], out: out)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.25) }
        }
        XCTAssertEqual(status, FMB_OK.rawValue)
        let engines = Bridge.registry.liveEngineCount
        let timeoutsBefore = Bridge.registry.timeoutCount
        // Pairs already computed are reused without the gate, so the calls with the gate held
        // use pictures the cache has not seen.
        let g = (10..<13).map { i -> HostBuf in
            let b = HostBuf(width: w, height: h, format: F8, pad: 32, negative: true); b.fillPanFast(frame: i); return b
        }
        guard let token = FlowRunGate.shared.acquire(before: Date(timeIntervalSinceNow: 5)) else { return XCTFail("gate not free") }
        let t = Date()
        // On a render thread: the estimator never waits for the gate on the main thread.
        nonisolated(unsafe) var held: [Int32] = []
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for _ in 0..<2 { held.append(call(g[1], prev: g[0], next: g[2], out: out)) }
            done.signal()
        }
        done.wait()
        XCTAssertEqual(held, [FMB_ERR_ENGINE.rawValue, FMB_ERR_ENGINE.rawValue], "with the gate held")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t), 5, "each call waits its budget (3 s) for the gate")
        FlowRunGate.shared.release(token)
        XCTAssertEqual(Bridge.registry.timeoutCount, timeoutsBefore)
        XCTAssertEqual(Bridge.registry.retiredCount, 0)
        XCTAssertEqual(Bridge.registry.liveEngineCount, engines)
        XCTAssertEqual(call(f[1], prev: f[0], next: f[2], out: out), FMB_OK.rawValue)
    }
}

// MARK: - Safety (fake engines)

final class SafetyTests: XCTestCase {
    private func img(_ w: Int = 64, _ h: Int = 48) -> HostBuf { let b = HostBuf(width: w, height: h, format: F8); b.fillPan(frame: 1); return b }

    private func registry(config: Registry.Config = Registry.Config.fourSlots(), probe: Probe,
                          mode: @escaping @Sendable () -> FakeEngine.Mode) -> Registry {
        Registry(config: config) { w, h in FakeEngine(width: w, height: h, mode: mode(), probe: probe) }
    }

    func testInjectedHangAllThreadsReturnAndNothingIsReleasedWhileInFlight() throws {
        let probe = Probe()
        let release = DispatchSemaphore(value: 0)
        let hang = Flag()   // true: engines hang
        // A new engine for a size is made at most once per createInterval; 12 s keeps the new engine
        // out of the way of the checks right after the 10 s timeout.
        var cfg = Registry.Config.fourSlots(); cfg.createInterval = 12
        let reg = registry(config: cfg, probe: probe) { hang.value ? .hang(release: release) : .instant }
        hang.set(true)
        let cur = img(), out0 = img()
        let t0 = Date()
        let results = ResultList()
        let renderThreads = ThreadList()
        let group = DispatchGroup()
        for _ in 0..<16 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                renderThreads.addCurrent()
                let out = self.img()
                let s = reg.blur(current: cur.host, prev: cur.host, next: cur.host, amount: 1, out: out.host, onMainThread: false)
                results.add(s, Date().timeIntervalSince(t0))
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 14), .success, "16 threads must return within 14 s")
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 14)
        let all = results.all
        XCTAssertEqual(all.count, 16)
        XCTAssertEqual(all.filter { $0.0 == FMB_ERR_TIMEOUT.rawValue }.count, 1, "one thread pays the timeout")
        XCTAssertEqual(all.filter { $0.0 == FMB_PASS_THROUGH.rawValue }.count, 15)
        XCTAssertGreaterThan(all.map { $0.1 }.sorted()[14], 9, "the waiting threads waited for the lock (10 s limit) or for the dead flag")
        XCTAssertEqual(reg.timeoutCount, 1)
        XCTAssertEqual(reg.retiredCount, 1)

        // Later calls pass through at once (a new engine for the size is made at most once per second).
        let t1 = Date()
        XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out0.host, onMainThread: false),
                       FMB_PASS_THROUGH.rawValue)
        XCTAssertLessThan(Date().timeIntervalSince(t1), 0.5)

        // Nothing is released while the call is still in flight.
        for _ in 0..<5 { reg.sweep(); Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertEqual(probe.deinits, 0, "the stuck engine was released while in flight")
        XCTAssertEqual(reg.retiredCount, 1)

        // The late completion fires: the engine is let go only after the grace period, and not on this thread.
        release.signal()
        Thread.sleep(forTimeInterval: 0.2)
        reg.sweep()
        XCTAssertEqual(probe.deinits, 0, "released before the grace period")
        Thread.sleep(forTimeInterval: 1.2)
        reg.sweep()
        let deadline = Date().addingTimeInterval(3)
        while probe.deinits == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(probe.deinits, 1)
        XCTAssertFalse(probe.deinitThreads.contains { $0 === Thread.current || renderThreads.contains($0) }, "released on a render thread")
        XCTAssertEqual(reg.retiredCount, 0)

        // A new engine can be made now, and works.
        hang.set(false)
        let wait = 12.5 - Date().timeIntervalSince(t0)
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out0.host, onMainThread: false),
                       FMB_OK.rawValue)
    }

    // The flow gate's "flow request busy" is an engine error, not a timeout.
    func testBusyAnswersAreEngineErrorsNotTimeouts() {
        let probe = Probe()
        let failing = Flag()
        let reg = registry(probe: probe) { .failWhen(failing, "flow request busy") }
        let cur = img(), out = img()
        XCTAssertEqual(reg.blur(current: cur.host, prev: cur.host, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_OK.rawValue)
        let engines = reg.liveEngineCount
        failing.set(true)
        // More often than the timeout limit (2): were busy answers counted as timeouts, the bridge would be in
        // permanent pass-through after two of them.
        for i in 0..<6 {
            XCTAssertEqual(reg.blur(current: cur.host, prev: cur.host, next: nil, amount: 1, out: out.host, onMainThread: false),
                           FMB_ERR_ENGINE.rawValue, "call \(i)")
            XCTAssertEqual(reg.timeoutCount, 0)
            XCTAssertEqual(reg.retiredCount, 0)
            XCTAssertEqual(reg.liveEngineCount, engines)
        }
        failing.set(false)
        XCTAssertEqual(reg.blur(current: cur.host, prev: cur.host, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_OK.rawValue)
        XCTAssertEqual(reg.timeoutCount, 0)
        XCTAssertEqual(reg.retiredCount, 0)
        XCTAssertEqual(reg.liveEngineCount, engines)
        XCTAssertEqual(reg.passedThrough, 6)
    }

    func testSecondTimeoutSwitchesToPassThrough() {
        var cfg = Registry.Config.fourSlots(); cfg.engineTimeout = 0.3; cfg.createInterval = 0.05
        let probe = Probe()
        let release = DispatchSemaphore(value: 0)
        let reg = registry(config: cfg, probe: probe) { .hang(release: release) }
        let cur = img(), out = img()
        XCTAssertEqual(reg.blur(current: cur.host, prev: cur.host, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_ERR_TIMEOUT.rawValue)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(reg.blur(current: cur.host, prev: cur.host, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_ERR_TIMEOUT.rawValue)
        XCTAssertEqual(reg.timeoutCount, 2)
        let engines = reg.liveEngineCount
        for _ in 0..<5 {
            XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_PASS_THROUGH.rawValue)
        }
        XCTAssertEqual(reg.liveEngineCount, engines)
        XCTAssertEqual(reg.passedThrough, 7)
        release.signal(); release.signal()
    }

    func testMainThreadNeverWaitsForTheLock() {
        let probe = Probe()
        let reg = registry(probe: probe) { .sleep(1.0) }
        let cur = img(), out = img(), out2 = img()
        // No engine yet: the main thread does not create one.
        var t = Date()
        XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: true), FMB_PASS_THROUGH.rawValue)
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
        XCTAssertEqual(reg.liveEngineCount, 0)
        // Another thread holds the lock inside a call.
        let group = DispatchGroup(); group.enter()
        Thread.detachNewThread {
            _ = reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false)
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.4)
        t = Date()
        XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out2.host, onMainThread: true), FMB_PASS_THROUGH.rawValue)
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2, "the main thread waited")
        group.wait()
        // Lock free again: the main thread may use the engine.
        XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out2.host, onMainThread: true), FMB_OK.rawValue)
    }

    func testShutdownWhileThreadsAreInsideBlur() {
        let probe = Probe()
        var cfg = Registry.Config.fourSlots(); cfg.lockTimeout = 5
        let reg = registry(config: cfg, probe: probe) { .sleep(0.3) }
        let cur = img()
        let results = ResultList()
        let renderThreads = ThreadList()
        let group = DispatchGroup()
        for _ in 0..<4 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                renderThreads.addCurrent()
                let out = self.img()
                results.add(reg.blur(current: cur.host, prev: cur.host, next: nil, amount: 1, out: out.host, onMainThread: false), 0)
            }
        }
        Thread.sleep(forTimeInterval: 0.15)
        let t = Date()
        reg.shutdown()
        reg.shutdown()   // may be called more than once
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.1, "shutdown waited on an engine")
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(results.all.count, 4)
        XCTAssertTrue(results.all.allSatisfy { $0.0 == FMB_OK.rawValue || $0.0 == FMB_PASS_THROUGH.rawValue }, "\(results.all)")
        // A later call works: the engine is created again lazily.
        let out = img()
        XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_OK.rawValue)
        // Idle engines are let go after shutdown.
        reg.sweep()
        let deadline = Date().addingTimeInterval(3)
        while probe.deinits == 0 && Date() < deadline { reg.sweep(); Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertGreaterThanOrEqual(probe.deinits, 1)
        XCTAssertFalse(probe.deinitThreads.contains { $0 === Thread.current || renderThreads.contains($0) },
                       "an engine was released on a render thread")
    }

    func testAtMostThreeEnginesOverFiveSizes() {
        let probe = Probe()
        var cfg = Registry.Config.fourSlots(); cfg.createInterval = 0
        let reg = registry(config: cfg, probe: probe) { .instant }
        let sizes = [(64, 48), (72, 54), (80, 60), (88, 66), (96, 72)]
        for round in 0..<4 {
            for (w, h) in sizes {
                let cur = img(w, h), out = img(w, h)
                XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_OK.rawValue, "round \(round)")
                XCTAssertLessThanOrEqual(reg.liveEngineCount, 3)
            }
        }
        // Evicted engines are released on the private queue.
        let deadline = Date().addingTimeInterval(3)
        while probe.deinits < 15 && Date() < deadline { reg.sweep(); Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertGreaterThanOrEqual(probe.deinits, 15)
    }

    func testEngineCreatedAtMostOncePerSecondPerSize() {
        let probe = Probe()
        let created = Counter()
        let reg = Registry { w, h in created.bump(); throw BlurEngineError.processorUnavailable }
        let cur = img(), out = img()
        for _ in 0..<5 { XCTAssertNotEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_OK.rawValue) }
        XCTAssertEqual(created.value, 1)
        _ = probe
        Thread.sleep(forTimeInterval: 1.1)
        _ = reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false)
        XCTAssertEqual(created.value, 2)
    }

    func testEnginesOfDifferentSizesDoNotBlockEachOther() {
        let probe = Probe()
        var cfg = Registry.Config.fourSlots(); cfg.createInterval = 0
        let reg = registry(config: cfg, probe: probe) { .sleep(0.4) }
        let t = Date()
        let group = DispatchGroup()
        for (w, h) in [(64, 48), (72, 54), (80, 60)] {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                let cur = self.img(w, h), out = self.img(w, h)
                XCTAssertEqual(reg.blur(current: cur.host, prev: nil, next: nil, amount: 1, out: out.host, onMainThread: false), FMB_OK.rawValue)
            }
        }
        group.wait()
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.9)
    }

    func testMemoryStaysFlatOverThreeThousandFramesOnOneBarePthread() throws {
        Bridge.registry.shutdown()
        // No flow cache: with it, the six frames' pairs would all be kept within six calls and no flow request or
        // flow buffer would be made afterwards, so a leak per flow request could not show here.
        var cfg = Registry.Config.fourSlots(); cfg.flowCacheCapacity = 0
        Bridge.registry = Bridge.makeRegistry(config: cfg)
        let w = 320, h = 180
        let frames: [HostBuf] = (0..<6).map { i in let b = HostBuf(width: w, height: h, format: F32, pad: 16, negative: true); b.fillPan(frame: i, dx: 3, dy: 1); return b }
        let out = HostBuf(width: w, height: h, format: F32, pad: 16, negative: true)
        let result = ThreadResult()
        var tid = pthread_t(bitPattern: 0)
        final class Ctx { let body: () -> Void; init(_ b: @escaping () -> Void) { body = b } }
        let ctx = Unmanaged.passRetained(Ctx {
            var okCount = 0
            var after50: UInt64 = 0, maxGrowth: Int64 = 0
            var n = 0
            var guardTries = 0
            while n < 3000 {
                let i = n % 6
                let s = call(frames[i], prev: frames[(i + 5) % 6], next: frames[(i + 1) % 6], out: out)
                if s == FMB_OK.rawValue { okCount += 1; n += 1 } else {
                    guardTries += 1
                    if guardTries > 200 { break }
                    Thread.sleep(forTimeInterval: 0.1)   // the engine is still being built
                    continue
                }
                if n == 50 { after50 = physFootprint() }
                if n > 50 { maxGrowth = max(maxGrowth, Int64(physFootprint()) - Int64(after50)) }
                if n % 500 == 0 { print("footprint after \(n) frames: +\((Int64(physFootprint()) - Int64(after50)) / 1_048_576) MB") }
            }
            result.set(okCount, maxGrowth)
        })
        let rc = pthread_create(&tid, nil, { raw in
            let c = Unmanaged<Ctx>.fromOpaque(raw).takeRetainedValue()
            c.body()
            return nil
        }, ctx.toOpaque())
        XCTAssertEqual(rc, 0)
        pthread_join(tid!, nil)
        XCTAssertEqual(result.ok, 3000)
        XCTAssertEqual(Bridge.registry.flowCacheCount(width: w, height: h), 0, "no pair was kept, so every call ran its flows")
        print("3000 frames: footprint growth after frame 50: \(Double(result.growth) / 1_048_576) MB at most")
        XCTAssertLessThan(result.growth, 100 * 1_048_576)
    }
}

// MARK: - Speed estimate

final class SpeedTests: XCTestCase {
    private let step: Int64 = 1000

    private func feed(_ h: SpeedHistory, _ times: [Int64], inst: UInt64 = 1) -> [Double] {
        times.map { h.note(instance: inst, clipTime: $0, clipTimeStep: step) }
    }

    func testOrdinaryClipOnTheGridGivesZero() {
        // Speed 1.0 on the grid is the ordinary clip: never estimated, in either direction.
        let h = SpeedHistory()
        XCTAssertEqual(feed(h, (0..<50).map { Int64(100 + $0) * step }), Array(repeating: 0.0, count: 50))
        XCTAssertEqual(feed(h, (0..<20).map { -Int64($0) * step }), Array(repeating: 0.0, count: 20))
        XCTAssertEqual(feed(SpeedHistory(), (0..<50).map { Int64(200 - $0) * step }), Array(repeating: 0.0, count: 50))
    }
    // A flat time-remap section that starts on the
    // grid asks for clip times that stay on (or keep returning to) the grid.
    func testFlatTwoHundredPercentFromTheFirstFrameIsEstimated() {
        let r = feed(SpeedHistory(), (0..<30).map { Int64($0) * 2000 })
        XCTAssertEqual(Array(r[0...2]), [0, 0, 0])               // fewer than 3 gaps known
        for v in r[3...] { XCTAssertEqual(v, 2.0, accuracy: 1e-9) }
        let r3 = feed(SpeedHistory(), (0..<30).map { Int64($0) * 3000 })
        for v in r3[3...] { XCTAssertEqual(v, 3.0, accuracy: 1e-9) }
        // The same footage made 200% through Speed/Duration gives the same value off the grid.
        let off = feed(SpeedHistory(), (0..<30).map { 300 + Int64($0) * 2000 })
        XCTAssertEqual(off.last!, r.last!, accuracy: 1e-9)
    }
    func testFlatOneAndAHalfSectionStartingOnTheGridDoesNotAlternate() {
        // 0, 1500, 3000, 4500, ...: half of the times lie on the grid. Before the fix those got 0 (speed 1)
        // and the others 1.5, so the blur strength alternated every frame.
        let times = (0..<40).map { Int64($0) * 1500 }
        let r = feed(SpeedHistory(), times)
        for (t, v) in zip(times, r).dropFirst(3) { XCTAssertEqual(v, 1.5, accuracy: 1e-9, "time \(t)") }
        // Shuffled: every answer is 0 or a whole multiple of 1.5 (a set holding every 2nd frame is a faster clip's
        // grid; no rule on times alone can tell), never a value off that.
        var g = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let h = SpeedHistory()
            for v in feed(h, times.shuffled(using: &g)) where v != 0 {
                let k = (v / 1.5).rounded()
                XCTAssertTrue(k >= 1 && abs(v - k * 1.5) < 1e-9, "shuffled answer \(v)")
            }
            for t in times.prefix(5) { XCTAssertEqual(h.note(instance: 1, clipTime: t, clipTimeStep: step), 1.5, accuracy: 1e-9) }
        }
    }
    func testRampStartingOnTheGridIsFollowed() {
        let h = SpeedHistory()
        let a = (0..<20).map { Int64($0) * 1000 }                          // ordinary: 0 (unknown)
        let b = (1...30).map { a.last! + Int64($0) * 2000 }                // then 200%, still on the grid
        XCTAssertEqual(feed(h, a), Array(repeating: 0.0, count: 20))
        XCTAssertEqual(feed(h, b).last!, 2.0, accuracy: 1e-9)
    }
    func testOnGridEstimateNearOneIsNotAccepted() {
        // 1.04 (spacing 1040 from 0): not off the grid every time, but within 5% of 1.0 on the grid: 0.
        let times = (0..<30).map { Int64($0) * 1040 }
        for (t, v) in zip(times, feed(SpeedHistory(), times)) where t % step == 0 { XCTAssertEqual(v, 0, "time \(t)") }
    }
    func testSpacing620OffTheGridInOrder() {
        let r = feed(SpeedHistory(), (0..<30).map { 50_300 + Int64($0) * 620 })
        XCTAssertEqual(r[0], 0); XCTAssertEqual(r[1], 0); XCTAssertEqual(r[2], 0)
        for v in r[4...] { XCTAssertEqual(v, 0.62, accuracy: 1e-9) }
    }
    func testSpacing620ShuffledOrder() {
        var g = SystemRandomNumberGenerator()
        var shuffledMultiples = 0
        defer { print("shuffled 620: \(shuffledMultiples) intermediate answers were 2x or more of 0.62 in 200 shuffles") }
        for _ in 0..<200 {
            let times = (0..<30).map { 50_300 + Int64($0) * 620 }.shuffled(using: &g)
            let h = SpeedHistory()
            let r = feed(h, times)
            XCTAssertEqual(r[0], 0); XCTAssertEqual(r[1], 0)       // fewer than 3 gaps known
            // Every intermediate answer is 0 or a whole multiple of 0.62 (a set that happens to hold only
            // every 2nd or 3rd frame really is a slower clip's grid; no rule can tell the difference). Never a value off the 0.62 grid.
            for v in r where v != 0 {
                let k = (v / 0.62).rounded()
                XCTAssertTrue(k >= 1 && abs(v - k * 0.62) < 1e-9, "shuffled answer \(v)")
                shuffledMultiples += (k > 1.5 ? 1 : 0)
            }
            // All times known: asking again for any of them gives 0.62.
            for t in times.prefix(5) { XCTAssertEqual(h.note(instance: 1, clipTime: t, clipTimeStep: step), 0.62, accuracy: 1e-9) }
        }
    }
    func testSpacing3000OffTheGrid() {
        let r = feed(SpeedHistory(), (0..<20).map { 7_500 + Int64($0) * 3000 })
        XCTAssertEqual(r.last!, 3.0, accuracy: 1e-9)
        XCTAssertEqual(r[0], 0)
    }
    func testRampGivesEachRegionItsOwnValue() {
        let h = SpeedHistory()
        let a = (0..<60).map { 300 + Int64($0) * 1000 }                  // speed 1.0 off the grid
        let b = (1...60).map { a.last! + Int64($0) * 620 }               // then 0.62
        let ra = feed(h, a), rb = feed(h, b)
        XCTAssertEqual(ra[30], 1.0, accuracy: 1e-9)
        XCTAssertEqual(ra.last!, 1.0, accuracy: 1e-9)
        XCTAssertEqual(rb.last!, 0.62, accuracy: 1e-9)
        XCTAssertEqual(rb[50], 0.62, accuracy: 1e-9)
    }
    func testScatteredTimesGiveZero() {
        let h = SpeedHistory()
        let t: [Int64] = [1_234, 90_100, 400_777, 12_345_678, 777, 55_555_555, 3_141_592, 2_718_281, 99, 424_242_424]
        XCTAssertEqual(feed(h, t), Array(repeating: 0.0, count: t.count))
        // Close together but irregular: gaps 100, 700, 2300, 5100.
        let h2 = SpeedHistory()
        let u: [Int64] = [500, 600, 1300, 3600, 8700]
        XCTAssertEqual(feed(h2, u).last!, 0)
    }
    func testOutOfRangeSpeedGivesZero() {
        XCTAssertEqual(feed(SpeedHistory(), (0..<10).map { 500 + Int64($0) * 10 }).last!, 0)        // 0.01
        XCTAssertEqual(feed(SpeedHistory(), (0..<10).map { 500 + Int64($0) * 30_000 }).last!, 0)    // 30
    }
    func testRepeatedTimesDoNotTrap() {
        let h = SpeedHistory()
        for _ in 0..<50 { XCTAssertEqual(h.note(instance: 1, clipTime: 7_300, clipTimeStep: step), 0) }
        XCTAssertEqual(feed(h, [7_300, 7_300, 7_300]), [0, 0, 0])
    }
    // The speed rule is lenient: the smallest gap g in the new time and the stored times within 40
    // steps, valid if 3 gaps equal g. It tolerates Premiere asking frames slightly out of order, and its price
    // is that two clips of one id, rendered interleaved, can get a mixed speed.

    /// SplitMix64, so that the jittered orders are the same on every run.
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    private func isWholeMultiple(_ v: Double, of speed: Double) -> Bool {
        let k = (v / speed).rounded()
        return k >= 1 && abs(v - k * speed) < 1e-9
    }

    func testOneClipInJitteredOrderGetsItsSpeedOnMostFrames() {
        // Frame i is asked at "position" i + uniform jitter in 0...J (so frames come out of order by up to J
        // frames), clip times 300 + i * spacing (off the step grid). Right speed on at least 90% of the frames
        // (the first few frames have too few neighbours; 620 has a few frames that sit on the step grid and
        // answer 0 by rule), and never a value that is not 0 or a whole multiple of the true speed.
        // One case is looser on purpose: at 3.0 with a jitter of 40 frames the window of 40 steps holds only
        // about 13 frames of the clip, and the rule then is right on about three frames in four (measured).
        let cases: [(spacing: Int64, jitter: Double, minRight: Double)] = [
            (620, 0, 0.90), (620, 4, 0.90), (620, 16, 0.90), (620, 40, 0.90),
            (1500, 0, 0.90), (1500, 4, 0.90), (1500, 16, 0.90), (1500, 40, 0.90),
            (3000, 0, 0.90), (3000, 4, 0.90), (3000, 16, 0.90), (3000, 40, 0.65),
        ]
        let n = 300
        for (seedIndex, c) in cases.enumerated() {
            var rng = SplitMix(state: 0xF00D + UInt64(seedIndex))
            let order = (0..<n).map { ($0, Double($0) + Double.random(in: 0...c.jitter, using: &rng)) }
                .sorted { $0.1 < $1.1 }.map { $0.0 }
            let truth = Double(c.spacing) / 1000
            let h = SpeedHistory()
            var right = 0
            for i in order {
                let v = h.note(instance: 1, clipTime: 300 + Int64(i) * c.spacing, clipTimeStep: step)
                if v == 0 { continue }
                XCTAssertTrue(isWholeMultiple(v, of: truth), "spacing \(c.spacing) jitter \(c.jitter): answer \(v)")
                if abs(v - truth) < 1e-9 { right += 1 }
            }
            XCTAssertGreaterThanOrEqual(Double(right) / Double(n), c.minRight,
                                        "spacing \(c.spacing) jitter \(c.jitter): right on \(right) of \(n) frames")
            print("jitter \(Int(c.jitter)) spacing \(c.spacing): right on \(right) of \(n) frames")
        }
    }

    /// Every non-zero answer is a real gap between two times this instance was asked for (the rule never invents
    /// a speed), and lies in the allowed range.
    private func assertIsARealGap(_ v: Double, asked: Set<Int64>, _ message: @autoclosure () -> String) {
        guard v != 0 else { return }
        XCTAssertTrue(SpeedHistory.speedRange.contains(v), "\(message()): out of range \(v)")
        let want = v * Double(step)
        let sorted = asked.sorted()
        for (i, a) in sorted.enumerated() { for b in sorted[(i + 1)...] where abs(Double(b - a) - want) < 1e-6 { return } }
        XCTFail("\(message()): \(v) is not a gap between two asked times")
    }

    func testTwoClipsOnOneIdFarApartEachGetTheirOwnSpeed() {
        // Premiere ids are not stable: one id can serve both halves of a razor cut. When the time ranges of
        // the two clips are further apart than the 40-step window, each clip is judged on its own times.
        for gap in [Int64(100_000), 3_000_000] {
            let h = SpeedHistory()
            let a = (0..<40).map { 300 + Int64($0) * 620 }                 // clip A: 0.62
            let b = (0..<40).map { 300 + 24_800 + gap + Int64($0) * 2000 } // clip B: 2.0, `gap` after A's end
            var seenA = 0, seenB = 0
            for i in 0..<40 {
                let va = h.note(instance: 1, clipTime: a[i], clipTimeStep: step)
                let vb = h.note(instance: 1, clipTime: b[i], clipTimeStep: step)
                XCTAssertTrue(va == 0 || abs(va - 0.62) < 1e-9, "gap \(gap) A call \(i): \(va)")
                XCTAssertTrue(vb == 0 || abs(vb - 2.0) < 1e-9, "gap \(gap) B call \(i): \(vb)")
                if va != 0 { seenA += 1 }; if vb != 0 { seenB += 1 }
            }
            XCTAssertGreaterThan(seenA, 30); XCTAssertGreaterThan(seenB, 30)
        }
    }

    func testClipsThatTouchEachOtherMayGetAMixedSpeedOnAFewFrames() {
        // Same two clips, but B starts right after A ends (gap 0) or 5000 later, inside the window: the lenient
        // rule can then answer with a speed that belongs to neither clip (accepted residual). Only a handful of
        // the 80 answers are affected, and every answer is still a real gap between asked times.
        for gap in [Int64(0), 5_000] {
            let h = SpeedHistory()
            let a = (0..<40).map { 300 + Int64($0) * 620 }
            let b = (0..<40).map { 300 + 24_800 + gap + Int64($0) * 2000 }
            var asked = Set<Int64>()
            var mixed = 0
            for i in 0..<40 {
                for (t, own) in [(a[i], 0.62), (b[i], 2.0)] {
                    asked.insert(t)
                    let v = h.note(instance: 1, clipTime: t, clipTimeStep: step)
                    assertIsARealGap(v, asked: asked, "gap \(gap) call \(i)")
                    if v != 0 && abs(v - own) > 1e-9 { mixed += 1 }
                }
            }
            XCTAssertLessThanOrEqual(mixed, 12, "gap \(gap): \(mixed) of 80 answers were neither 0 nor the clip's speed")
            print("clips touching, gap \(gap): \(mixed) of 80 answers mixed")
        }
    }

    func testTwoInterleavedClipsOnOneIdAcceptedResidual() {
        // Two clips of one id with overlapping times, asked alternately (or in bursts). What the lenient rule
        // really does: it answers with the smallest gap of the merged times, which is mostly neither clip's own
        // speed (measured: on most of the 40 calls per clip), sometimes 0, rarely the clip's own speed. The
        // properties that hold: no answer is invented (each is a real gap of asked times, in 0.05...20),
        // and the effect only uses it for the blur length of that one frame.
        // Cases: speed A (spacing, offset), clip B (spacing, offset), burst length.
        let cases: [(Int64, Int64, Int64, Int64, Int)] = [
            (1000, 300, 2000, 800, 1), (600, 100, 1200, 400, 1), (1500, 100, 1500, 600, 1),
            (620, 300, 1240, 610, 3), (1000, 300, 2000, 800, 3), (1000, 300, 3000, 800, 1),
            (500, 100, 1500, 700, 1), (2000, 300, 1000, 800, 1), (1000, 300, 1000, 700, 1),
            (1000, 300, 1000, 250, 1), (620, 300, 620, 100, 1), (2000, 300, 2000, 1300, 1),
        ]
        var answers = 0, own = 0, zero = 0, mixed = 0
        for (sa, oa, sb, ob, burst) in cases {
            let h = SpeedHistory()
            var ia: Int64 = 0, ib: Int64 = 0
            var asked = Set<Int64>()
            for _ in 0..<(40 / burst) {
                for _ in 0..<burst {
                    let t = oa + ia * sa; ia += 1; asked.insert(t)
                    let v = h.note(instance: 3, clipTime: t, clipTimeStep: step)
                    assertIsARealGap(v, asked: asked, "A (\(sa)@\(oa) with \(sb)@\(ob), burst \(burst)) call \(ia)")
                    answers += 1
                    if v == 0 { zero += 1 } else if abs(v - Double(sa) / 1000) < 0.05 * Double(sa) / 1000 { own += 1 } else { mixed += 1 }
                }
                for _ in 0..<burst {
                    let t = ob + ib * sb; ib += 1; asked.insert(t)
                    let v = h.note(instance: 3, clipTime: t, clipTimeStep: step)
                    assertIsARealGap(v, asked: asked, "B (\(sa)@\(oa) with \(sb)@\(ob), burst \(burst)) call \(ib)")
                    answers += 1
                    if v == 0 { zero += 1 } else if abs(v - Double(sb) / 1000) < 0.05 * Double(sb) / 1000 { own += 1 } else { mixed += 1 }
                }
            }
        }
        print("interleaved cases: \(answers) answers: \(own) the clip's own speed, \(zero) zero, \(mixed) mixed")
        // The residual is real (this test documents it) and the rule still sometimes finds the true speed.
        XCTAssertGreaterThan(mixed, 0)
        XCTAssertGreaterThan(own, 0)
    }

    func testTwoClipsOnOneIdSameSpacingHalfAWayApartLookLikeOneFasterClip() {
        // The clearest case of the accepted residual: 2.0@300 and 2.0@1300 together are one regular grid of
        // spacing 1000, so both clips are told "1.0".
        let h = SpeedHistory()
        var last = [0.0, 0.0]
        for i in 0..<20 {
            last[0] = h.note(instance: 3, clipTime: 300 + Int64(i) * 2000, clipTimeStep: step)
            last[1] = h.note(instance: 3, clipTime: 1300 + Int64(i) * 2000, clipTimeStep: step)
        }
        XCTAssertEqual(last[1], 1.0, accuracy: 1e-9)
    }

    func testInterleavedSweepAnswersAreRealGaps() {
        // Many spacing pairs and offsets, alternating and in bursts: whatever the answer is, it is 0 or a real
        // gap of the asked times within 0.05...20 (every 50th non-zero answer is checked against the asked times,
        // to keep the run short; the shares are printed).
        let spacings: [Int64] = [500, 620, 1000, 1240, 1500, 2000, 3000]
        var answers = 0, own = 0, zero = 0, mixed = 0
        for sa in spacings { for sb in spacings {
            for off in stride(from: Int64(37), to: 3000, by: 211) {
                for burst in [1, 3] {
                    let h = SpeedHistory()
                    var ia: Int64 = 0, ib: Int64 = 0
                    var asked = Set<Int64>()
                    for _ in 0..<(40 / burst) {
                        for _ in 0..<burst {
                            let t = 300 + ia * sa; ia += 1; asked.insert(t)
                            let v = h.note(instance: 3, clipTime: t, clipTimeStep: step)
                            if v != 0, answers % 50 == 0 { assertIsARealGap(v, asked: asked, "A \(sa) with \(sb)+\(off), burst \(burst)") }
                            answers += 1
                            if v == 0 { zero += 1 } else if abs(v - Double(sa) / 1000) <= 0.05 * Double(sa) / 1000 { own += 1 } else { mixed += 1 }
                        }
                        for _ in 0..<burst {
                            let t = 300 + off + ib * sb; ib += 1; asked.insert(t)
                            let v = h.note(instance: 3, clipTime: t, clipTimeStep: step)
                            if v != 0, answers % 50 == 0 { assertIsARealGap(v, asked: asked, "B \(sb) with \(sa)+\(off), burst \(burst)") }
                            answers += 1
                            if v == 0 { zero += 1 } else if abs(v - Double(sb) / 1000) <= 0.05 * Double(sb) / 1000 { own += 1 } else { mixed += 1 }
                        }
                    }
                }
            }
        } }
        XCTAssertGreaterThan(answers, 100_000)
        print("interleaved sweep: \(answers) answers: \(own) own speed, \(zero) zero, \(mixed) mixed")
    }

    func testSpeedHistoryLimitsAreChecked() {
        // 32 times: an answer uses the 32 times asked before it plus the new one. Two stray times 500 apart
        // (closer than the clip's 620) make the smallest gap 500 and so the answer 0, for as long as both strays
        // are among those 32 times. 30 regular times (620 apart, off the step grid) follow the strays: 32 times
        // are stored then, so the 31st regular time (k = 30) still sees both strays and answers 0. After it,
        // the oldest stray has been pushed out; the other stray alone makes no pair, so the 32nd regular time
        // (k = 31) answers the clip's 0.62. (A history of 31 times answers 0.62 at k = 30; one of 33 still
        // answers 0 at k = 31: both mutations were tried and fail this test.)
        let h = SpeedHistory()
        _ = feed(h, [15_000, 15_500])
        let r = feed(h, (0..<40).map { 20_300 + Int64($0) * 620 })
        for k in 5...30 { XCTAssertEqual(r[k], 0, "regular time \(k): both strays are still among the 32 times") }
        XCTAssertEqual(r[31], 0.62, accuracy: 1e-9, "the first stray has been forgotten")
        XCTAssertEqual(r[39], 0.62, accuracy: 1e-9)
    }
    func testWindowOf40StepsIsChecked() {
        // A run of 3000-spaced times (speed 3.0) and two stray times 500 apart. The stray pair gives a smaller
        // gap, which turns the answer to 0, but only if both lie within 40 steps (40000) of the new time.
        func answer(strayAt: Int64) -> Double {
            let h = SpeedHistory()
            _ = feed(h, [strayAt, strayAt + 500])
            return feed(h, (0..<5).map { 300 + Int64($0) * 3000 }).last!
        }
        XCTAssertEqual(answer(strayAt: 12_300 - 30_000), 0)                       // 30 steps away: counts
        XCTAssertEqual(answer(strayAt: 12_300 - 39_000), 0)                       // 39 steps: counts
        XCTAssertEqual(answer(strayAt: 12_300 - 40_000), 0)                       // exactly 40 steps: counts
        XCTAssertEqual(answer(strayAt: 12_300 - 40_100), 3.0, accuracy: 1e-9)     // 40.1: the lower stray is out, no pair
        XCTAssertEqual(answer(strayAt: 12_300 - 50_000), 3.0, accuracy: 1e-9)     // 50 steps: ignored
        XCTAssertEqual(answer(strayAt: 12_300 + 60_000), 3.0, accuracy: 1e-9)     // above, 60 steps: ignored
    }
    func testStepZeroOrNegativeGivesZero() {
        let h = SpeedHistory()
        for t in [Int64(0), 620, 1240, 1860, 2480] {
            XCTAssertEqual(h.note(instance: 1, clipTime: t, clipTimeStep: 0), 0)
            XCTAssertEqual(h.note(instance: 1, clipTime: t, clipTimeStep: -1000), 0)
        }
    }
    func testHostileValuesDoNotTrap() {
        let h = SpeedHistory()
        let big = Int64.max, small = Int64.min
        XCTAssertEqual(h.note(instance: 1, clipTime: small, clipTimeStep: -1), 0)
        XCTAssertEqual(h.note(instance: 1, clipTime: small, clipTimeStep: big), 0)
        XCTAssertEqual(h.note(instance: 1, clipTime: big, clipTimeStep: big), 0)
        for i in 0..<10 { _ = h.note(instance: 2, clipTime: i % 2 == 0 ? big : small, clipTimeStep: 1) }
        for i in 0..<10 { _ = h.note(instance: 3, clipTime: big - Int64(i) * 7, clipTimeStep: 1_000_000_007) }
        for i in 0..<10 { _ = h.note(instance: 4, clipTime: small + Int64(i) * 3, clipTimeStep: big) }
    }
    func testAtMost32TimesAnd64InstancesAreKept() {
        let h = SpeedHistory()
        for i in 0..<200 { _ = h.note(instance: UInt64(i), clipTime: 300, clipTimeStep: step) }
        XCTAssertLessThanOrEqual(h.trackedInstances, 64)
        let a = feed(h, (0..<6).map { 300 + Int64($0) * 620 }, inst: 7)
        let b = feed(h, (0..<6).map { 300 + Int64($0) * 2000 }, inst: 8)
        XCTAssertEqual(a.last!, 0.62, accuracy: 1e-9); XCTAssertEqual(b.last!, 2.0, accuracy: 1e-9)
        // A time more than 32 notes back is forgotten: after 40 new times, the early ones no longer help.
        let h2 = SpeedHistory()
        _ = feed(h2, (0..<40).map { 300 + Int64($0) * 620 })
        XCTAssertEqual(h2.note(instance: 1, clipTime: 300 + 200 * 620, clipTimeStep: step), 0)   // far from all stored
    }
    func testBridgeEntryPointUsesTheSharedHistory() {
        var last = 0.0
        for i in 0..<6 { last = fmbNoteTime(9_000_001, 50_300 + Int64(i) * 620, 1000) }
        XCTAssertEqual(last, 0.62, accuracy: 1e-9)
        XCTAssertEqual(fmbNoteTime(9_000_002, 5_000, 1000), 0)
        XCTAssertEqual(fmbBridgeVersion(), 6)
    }
}

// MARK: - Step timing (fmb_last_timing)

final class TimingTests: XCTestCase {
    override func setUp() { Bridge.registry.shutdown() }
    override func tearDown() { Bridge.registry = Bridge.makeRegistry() }

    private func lastTiming() -> fmb_timing {
        var t = fmb_timing()
        fmbLastTiming(&t)
        return t
    }

    func testBridgeVersionIs6() {
        XCTAssertEqual(fmbBridgeVersion(), 6)
    }

    func testLastTimingIsPerThread() {
        let probe = Probe()
        Bridge.registry = Registry { w, h in FakeEngine(width: w, height: h, mode: .sleep(0.05), probe: probe) }
        let cur = HostBuf(width: 64, height: 48, format: F8); cur.fillPan(frame: 1)
        let out = HostBuf(width: 64, height: 48, format: F8)
        let seen = ResultList()
        let group = DispatchGroup()
        for _ in 0..<2 {
            group.enter()
            Thread.detachNewThread {
                let status = call(cur, prev: nil, next: nil, out: out)
                var t = fmb_timing()
                fmbLastTiming(&t)
                seen.add(status, t.totalMs)
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(seen.all.count, 2)
        for (status, totalMs) in seen.all {
            XCTAssertEqual(status, FMB_OK.rawValue)
            XCTAssertGreaterThanOrEqual(totalMs, 50)
        }
        // A thread that made no call sees all zeros.
        let silent = Flag()
        let g2 = DispatchGroup(); g2.enter()
        Thread.detachNewThread {
            silent.set(self.allZero(self.lastTiming()))
            g2.leave()
        }
        g2.wait()
        XCTAssertTrue(silent.value, "a thread that made no call must read all zeros")
    }

    private func allZero(_ t: fmb_timing) -> Bool {
        t.admitWaitMs == 0 && t.lockWaitMs == 0 && t.lockHeldMs == 0 && t.convertInMs == 0
            && t.flowPrevMs == 0 && t.flowNextMs == 0 && t.smearMs == 0 && t.convertOutMs == 0
            && t.totalMs == 0 && t.flowsComputed == 0 && t.flowsReused == 0
    }

    func testLastTimingFlowsWithAbsentNeighbour() {
        Bridge.registry = Bridge.makeRegistry()
        let f = (0..<3).map { i -> HostBuf in
            let b = HostBuf(width: 640, height: 360, format: F8, pad: 32, negative: true); b.fillPan(frame: i); return b
        }
        let out = HostBuf(width: 640, height: 360, format: F8, pad: 32, negative: true)
        var status = FMB_PASS_THROUGH.rawValue
        for _ in 0..<40 where status != FMB_OK.rawValue {
            status = call(f[1], prev: f[0], next: f[2], out: out)
            if status != FMB_OK.rawValue { Thread.sleep(forTimeInterval: 0.25) }
        }
        XCTAssertEqual(status, FMB_OK.rawValue)
        var t = lastTiming()
        XCTAssertEqual(t.flowsComputed, 2)
        XCTAssertEqual(t.flowsReused, 0)
        XCTAssertGreaterThan(t.flowPrevMs, 0)
        XCTAssertGreaterThan(t.flowNextMs, 0)
        XCTAssertGreaterThan(t.smearMs, 0)
        XCTAssertGreaterThan(t.convertInMs, 0)
        XCTAssertGreaterThan(t.convertOutMs, 0)
        XCTAssertGreaterThan(t.lockHeldMs, 0)
        XCTAssertGreaterThanOrEqual(t.totalMs, t.lockHeldMs)
        // The counts are real now (a pair seen before is reused), so the next calls use new pictures.
        let g = (10..<13).map { i -> HostBuf in
            let b = HostBuf(width: 640, height: 360, format: F8, pad: 32, negative: true); b.fillPan(frame: i); return b
        }
        XCTAssertEqual(call(g[1], prev: g[0], next: nil, out: out), FMB_OK.rawValue)
        t = lastTiming()
        XCTAssertEqual(t.flowsComputed, 1)
        XCTAssertGreaterThan(t.flowPrevMs, 0)
        XCTAssertEqual(t.flowNextMs, 0)
        XCTAssertEqual(call(g[1], prev: nil, next: g[2], out: out), FMB_OK.rawValue)
        t = lastTiming()
        XCTAssertEqual(t.flowsComputed, 1)
        XCTAssertEqual(t.flowPrevMs, 0)
    }
}

// MARK: - Small helpers

final class ResultList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(Int32, Double)] = []
    func add(_ s: Int32, _ t: Double) { lock.lock(); items.append((s, t)); lock.unlock() }
    var all: [(Int32, Double)] { lock.lock(); defer { lock.unlock() }; return items }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

final class ThreadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var _ok = 0, _growth: Int64 = 0
    func set(_ ok: Int, _ growth: Int64) { lock.lock(); _ok = ok; _growth = growth; lock.unlock() }
    var ok: Int { lock.lock(); defer { lock.unlock() }; return _ok }
    var growth: Int64 { lock.lock(); defer { lock.unlock() }; return _growth }
}

func physFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}
