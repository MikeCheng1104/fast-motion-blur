import XCTest
import CoreVideo
@testable import BlurEngine

final class AppleMotionBlurTests: XCTestCase {
    private let w = 2560, h = 1440
    private let size = 200, step = 40, y0 = 600

    private func frame(_ index: Int) throws -> CVPixelBuffer {
        try SyntheticFrames.square(width: w, height: h, squareX: 1000 + index * step, squareY: y0,
                                   size: size, textured: true)
    }

    private func maxAbsDiff(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float {
        var m: Float = 0
        for y in stride(from: 0, to: h, by: 7) {
            for x in stride(from: 0, to: w, by: 7) {
                let p = PixelBuffers.read(a, x: x, y: y), q = PixelBuffers.read(b, x: x, y: y)
                m = max(m, abs(p.x - q.x), abs(p.y - q.y), abs(p.z - q.z))
            }
        }
        return m
    }

    /// Row extent of the blurred square, in pixels: the square's width plus the width of the soft
    /// right edge. The textured frame has grey 0.5-1.0 inside the square and 0-0.5 outside (means
    /// 0.75 and 0.25), so the profile is averaged over the square's rows (this removes most of the
    /// texture noise) and the edge ramp is the span between the last x at or above 0.65 and the
    /// first x below 0.35.
    private func extent(_ out: CVPixelBuffer, squareX: Int) -> Int {
        let edge = squareX + size
        func mean(_ x: Int) -> Float {
            var sum: Float = 0, n: Float = 0
            for y in (y0 + 20)..<(y0 + size - 20) { sum += PixelBuffers.read(out, x: x, y: y).x; n += 1 }
            return sum / n
        }
        var high = edge - 150
        for x in (edge - 150)..<(edge + 150) {
            let m = mean(x)
            if m >= 0.65 { high = x }
            if m < 0.35 { return size + (x - high) }
        }
        return size
    }

    func testStaticSceneNearlyUnchanged() async throws {
        let f = try frame(0)
        let blur = try AppleMotionBlur(width: w, height: h, quality: .normal)
        let out = try await blur.render(previous: f, current: f, next: f, strength: 100, sequential: false)
        XCTAssertLessThan(maxAbsDiff(out, f), 0.02)
    }

    func testMovingSquareGetsWider() async throws {
        let cur = try frame(1)
        let blur = try AppleMotionBlur(width: w, height: h, quality: .normal)
        let out = try await blur.render(previous: try frame(0), current: cur, next: try frame(2),
                                        strength: 100, sequential: false)
        let width = extent(out, squareX: 1000 + step)
        XCTAssertGreaterThan(width, size + 8)
    }

    func testStrongerMeansWider() async throws {
        let cur = try frame(1)
        let blur = try AppleMotionBlur(width: w, height: h, quality: .normal)
        let strong = try await blur.render(previous: try frame(0), current: cur, next: try frame(2),
                                           strength: 100, sequential: false)
        let weak = try await blur.render(previous: try frame(0), current: cur, next: try frame(2),
                                         strength: 20, sequential: false)
        let (ws, ww) = (extent(strong, squareX: 1000 + step), extent(weak, squareX: 1000 + step))
        XCTAssertGreaterThan(ws, ww)
    }

    func testNilNeighboursDoNotThrow() async throws {
        let blur = try AppleMotionBlur(width: w, height: h, quality: .normal)
        let a = try frame(0), b = try frame(1), c = try frame(2)
        _ = try await blur.render(previous: nil, current: b, next: c, strength: 50, sequential: false)
        _ = try await blur.render(previous: a, current: b, next: nil, strength: 50, sequential: false)
        _ = try await blur.render(previous: nil, current: b, next: nil, strength: 50, sequential: false)
    }

    func testStrengthIsClamped() async throws {
        let blur = try AppleMotionBlur(width: w, height: h, quality: .normal)
        let a = try frame(0), b = try frame(1), c = try frame(2)
        _ = try await blur.render(previous: a, current: b, next: c, strength: 0, sequential: false)
        _ = try await blur.render(previous: a, current: b, next: c, strength: 500, sequential: false)
    }
}
