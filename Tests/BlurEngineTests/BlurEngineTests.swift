import XCTest
import CoreVideo
@testable import BlurEngine

final class BlurEngineTests: XCTestCase {
    private let w = 2560, h = 1440
    private let size = 200, step = 40, y0 = 600

    private func frame(_ index: Int) throws -> CVPixelBuffer {
        try SyntheticFrames.square(width: w, height: h, squareX: 1000 + index * step, squareY: y0,
                                   size: size, textured: true)
    }

    private func settings(_ mode: BlurMode) -> BlurSettings {
        var s = BlurSettings()
        s.mode = mode
        return s
    }

    /// Mean red value of column `x` over the square's rows (minus a margin): averaging removes most of
    /// the texture noise, as in the Apple-mode test.
    private func columnMean(_ b: CVPixelBuffer, _ x: Int) -> Float {
        var sum: Float = 0, n: Float = 0
        for y in (y0 + 20)..<(y0 + size - 20) { sum += PixelBuffers.read(b, x: x, y: y).x; n += 1 }
        return sum / n
    }

    /// Row extent of the blurred square at `threshold` above the background mean (0.25), measured on
    /// the square-row mean profile by walking outward from the square's centre (`centreX`) until the
    /// first column at or below the cut-off on each side. Only the square's own soft edges are measured,
    /// so background texture noise elsewhere in the row cannot widen the result.
    private func extent(_ b: CVPixelBuffer, centreX: Int, threshold: Float) -> Int {
        let cut = 0.25 + threshold
        var lo = centreX, hi = centreX
        while lo > centreX - 300, columnMean(b, lo - 1) > cut { lo -= 1 }
        while hi < centreX + 300, columnMean(b, hi + 1) > cut { hi += 1 }
        return hi - lo + 1
    }

    func testSmearModeEndToEndWidening() async throws {
        let engine = try BlurEngine(width: w, height: h, settings: settings(.smear))
        let out = try await engine.process(previous: try frame(0), current: try frame(1), next: try frame(2),
                                           sequential: false)
        // Sanity: the same metric must read about the square's own width on the unblurred frame.
        XCTAssertEqual(Double(extent(try frame(1), centreX: 1140, threshold: 0.05)), 200, accuracy: 4)
        XCTAssertEqual(Double(extent(out, centreX: 1140, threshold: 0.05)), 260, accuracy: 16)
    }

    func testAppleModeEndToEnd() async throws {
        let engine = try BlurEngine(width: w, height: h, settings: settings(.apple))
        let out = try await engine.process(previous: try frame(0), current: try frame(1), next: try frame(2),
                                           sequential: false)
        XCTAssertEqual(Double(extent(try frame(1), centreX: 1140, threshold: 0.05)), 200, accuracy: 4)
        XCTAssertGreaterThan(extent(out, centreX: 1140, threshold: 0.05), 208)
    }

    func testFirstAndLastFrame() async throws {
        for mode in [BlurMode.apple, .smear] {
            let engine = try BlurEngine(width: w, height: h, settings: settings(mode))
            let a = try frame(0), b = try frame(1)
            let first = try await engine.process(previous: nil, current: a, next: b, sequential: false)
            let last = try await engine.process(previous: a, current: b, next: nil, sequential: false)
            for out in [first, last] {
                XCTAssertEqual(CVPixelBufferGetWidth(out), w)
                XCTAssertEqual(CVPixelBufferGetHeight(out), h)
            }
        }
    }

    func testHardCutStaysFiniteAndInRange() async throws {
        let black = try SyntheticFrames.flat(width: w, height: h, color: SIMD4(0, 0, 0, 1))
        let noise = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 1, contrast: 1)
        let white = try SyntheticFrames.flat(width: w, height: h, color: SIMD4(1, 1, 1, 1))
        for mode in [BlurMode.apple, .smear] {
            let engine = try BlurEngine(width: w, height: h, settings: settings(mode))
            let out = try await engine.process(previous: black, current: noise, next: white, sequential: false)
            CVPixelBufferLockBaseAddress(out, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
            let base = CVPixelBufferGetBaseAddress(out)!
            let bytesPerRow = CVPixelBufferGetBytesPerRow(out)
            var bad = 0
            var firstBad: String?
            for y in 0..<h {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
                for i in 0..<(w * 4) {
                    let c = Float(row[i])
                    if !(c.isFinite && c >= -0.01 && c <= 1.01) {
                        bad += 1
                        if firstBad == nil { firstBad = "(\(i / 4),\(y)) channel \(i % 4) = \(c)" }
                    }
                }
            }
            XCTAssertEqual(bad, 0, "\(mode): \(bad) bad values, first at \(firstBad ?? "-")")
        }
    }

    func testFlatColourUnchangedBothModes() async throws {
        let colour = SIMD4<Float>(0.2, 0.5, 0.8, 1)
        let f = try SyntheticFrames.flat(width: w, height: h, color: colour)
        for mode in [BlurMode.apple, .smear] {
            let engine = try BlurEngine(width: w, height: h, settings: settings(mode))
            let out = try await engine.process(previous: f, current: f, next: f, sequential: false)
            var worst: Float = 0
            for y in stride(from: 0, to: h, by: 5) {
                for x in stride(from: 0, to: w, by: 5) {
                    let p = PixelBuffers.read(out, x: x, y: y)
                    worst = max(worst, abs(p.x - colour.x), abs(p.y - colour.y), abs(p.z - colour.z), abs(p.w - colour.w))
                }
            }
            XCTAssertLessThan(worst, 0.01, "\(mode)")
        }
    }

    func testWrongFrameSizeThrows() async throws {
        for mode in [BlurMode.apple, .smear] {
            let engine = try BlurEngine(width: w, height: h, settings: settings(mode))
            let small = try SyntheticFrames.flat(width: 1920, height: 1080, color: SIMD4(0, 0, 0, 1))
            do {
                _ = try await engine.process(previous: nil, current: small, next: nil, sequential: false)
                XCTFail("expected BlurEngineError for \(mode)")
            } catch is BlurEngineError {
            }
        }
    }

    func testWrongNeighbourSizeThrows() async throws {
        for mode in [BlurMode.apple, .smear] {
            let engine = try BlurEngine(width: w, height: h, settings: settings(mode))
            let good = try SyntheticFrames.flat(width: w, height: h, color: SIMD4(0, 0, 0, 1))
            let small = try SyntheticFrames.flat(width: 1920, height: 1080, color: SIMD4(0, 0, 0, 1))
            for (p, n) in [(small, nil), (nil, small)] as [(CVPixelBuffer?, CVPixelBuffer?)] {
                do {
                    _ = try await engine.process(previous: p, current: good, next: n, sequential: false)
                    XCTFail("expected BlurEngineError for \(mode)")
                } catch is BlurEngineError {
                }
            }
        }
    }

    // MARK: - Sequential stream (the real pipeline call pattern)

    /// Textured pans with uneven steps (20, 20, 60, 60, 20 px), so that wrongly paired frames
    /// (2-3 frame gaps, swapped neighbours) give clearly different vectors from the right ones.
    private func panFrames() throws -> [CVPixelBuffer] {
        let shifts = [0, 20, 40, 100, 160, 180]
        return try shifts.map { try SyntheticFrames.pan(width: w, height: h, shiftX: $0, shiftY: 0, cell: 8, contrast: 1) }
    }

    private func meanAbsDiff(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float {
        var sum: Float = 0, n: Float = 0
        for y in stride(from: 0, to: h, by: 3) {
            for x in stride(from: 0, to: w, by: 3) {
                let p = PixelBuffers.read(a, x: x, y: y), q = PixelBuffers.read(b, x: x, y: y)
                sum += abs(p.x - q.x); n += 1
            }
        }
        return sum / n
    }

    /// Frame-by-frame, a stream with `sequential: i > 0` (what runPipeline does) must give what
    /// independent random-mode calls give. A shared estimator fed alternating pairs does not.
    func testSequentialStreamMatchesIndependentCalls() async throws {
        let frames = try panFrames()
        let stream = try BlurEngine(width: w, height: h, settings: settings(.smear))
        for i in 0..<frames.count {
            let prev: CVPixelBuffer? = i > 0 ? frames[i - 1] : nil
            let next: CVPixelBuffer? = i + 1 < frames.count ? frames[i + 1] : nil
            let streamed = try await stream.process(previous: prev, current: frames[i], next: next, sequential: i > 0)
            let reference = try await BlurEngine(width: w, height: h, settings: settings(.smear))
                .process(previous: prev, current: frames[i], next: next, sequential: false)
            XCTAssertLessThan(meanAbsDiff(streamed, reference), 0.004, "frame \(i)")
        }
    }

    /// A seek (the next call's frames are not the successors of the last call) must not reuse stale state.
    func testSequentialStreamAfterSeekMatchesIndependentCalls() async throws {
        let frames = try panFrames()
        let engine = try BlurEngine(width: w, height: h, settings: settings(.smear))
        _ = try await engine.process(previous: nil, current: frames[0], next: frames[1], sequential: false)
        _ = try await engine.process(previous: frames[0], current: frames[1], next: frames[2], sequential: true)
        // Jump: frame 4 with neighbours 3 and 5, sequential claimed.
        let jumped = try await engine.process(previous: frames[3], current: frames[4], next: frames[5], sequential: true)
        let reference = try await BlurEngine(width: w, height: h, settings: settings(.smear))
            .process(previous: frames[3], current: frames[4], next: frames[5], sequential: false)
        XCTAssertLessThan(meanAbsDiff(jumped, reference), 0.004)
    }

    /// Each side of the smear follows its own neighbour: the previous frame is 20 px behind and the
    /// next 60 px ahead, so the smear must reach about 45 px past the square's right edge and only
    /// about 15 px past its left edge. Swapped or shifted neighbours would reverse this.
    func testSmearExtentFollowsEachNeighbourSeparately() async throws {
        func f(_ x: Int) throws -> CVPixelBuffer {
            try SyntheticFrames.square(width: w, height: h, squareX: x, squareY: y0, size: size, textured: true)
        }
        let engine = try BlurEngine(width: w, height: h, settings: settings(.smear))
        let out = try await engine.process(previous: try f(1000), current: try f(1020), next: try f(1080),
                                           sequential: false)
        let cut: Float = 0.25 + 0.05
        var lo = 1120, hi = 1120
        while lo > 820, columnMean(out, lo - 1) > cut { lo -= 1 }
        while hi < 1420, columnMean(out, hi + 1) > cut { hi += 1 }
        let leftReach = 1020 - lo, rightReach = hi - 1219
        XCTAssertEqual(Double(rightReach), 45, accuracy: 14, "right reach")
        XCTAssertEqual(Double(leftReach), 15, accuracy: 14, "left reach")
        XCTAssertGreaterThan(rightReach, leftReach + 12)
    }
}
