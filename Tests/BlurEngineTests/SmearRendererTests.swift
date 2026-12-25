import CoreVideo
import XCTest
@testable import BlurEngine

/// A flow pair whose forward flow is (dx, dy) everywhere and backward (-dx, -dy), scale 1 in
/// full-resolution pixels, stored at 1/4 resolution in the estimator's two-component half format.
func constantFlow(width: Int, height: Int, dx: Float, dy: Float) throws -> FlowPair {
        func make(_ vx: Float, _ vy: Float) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var out: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, width / 4, height / 4,
                                     kCVPixelFormatType_TwoComponent16Half, attrs as CFDictionary, &out)
        guard st == kCVReturnSuccess, let b = out else { throw PixelBuffersError.creationFailed(st) }
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        for y in 0..<CVPixelBufferGetHeight(b) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to: Float16.self)
            for x in 0..<CVPixelBufferGetWidth(b) {
                row[x * 2] = Float16(vx)
                row[x * 2 + 1] = Float16(vy)
            }
        }
        return b
    }
    return FlowPair(forward: try make(dx, dy), backward: try make(-dx, -dy), scaleX: 1, scaleY: 1)
}

/// Like `constantFlow`, but the forward vector is `field(x, y)` (full-resolution pixel position) and
/// the backward vector is `-field`; `backwardScale` lets a test make the two disagree.
func flowField(width: Int, height: Int, backwardScale: Float = 1,
               _ field: (Int, Int) -> SIMD2<Float>) throws -> FlowPair {
    func make(_ sign: Float) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var out: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, width / 4, height / 4,
                                     kCVPixelFormatType_TwoComponent16Half, attrs as CFDictionary, &out)
        guard st == kCVReturnSuccess, let b = out else { throw PixelBuffersError.creationFailed(st) }
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        for y in 0..<CVPixelBufferGetHeight(b) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to: Float16.self)
            for x in 0..<CVPixelBufferGetWidth(b) {
                let v = field(x * 4 + 2, y * 4 + 2) * sign
                row[x * 2] = Float16(v.x)
                row[x * 2 + 1] = Float16(v.y)
            }
        }
        return b
    }
    return FlowPair(forward: try make(1), backward: try make(-backwardScale), scaleX: 1, scaleY: 1)
}

/// A flow pair with independent forward and backward fields (full-resolution pixel positions).
func flowPairFields(width: Int, height: Int,
                    forward: (Int, Int) -> SIMD2<Float>,
                    backward: (Int, Int) -> SIMD2<Float>) throws -> FlowPair {
    func make(_ field: (Int, Int) -> SIMD2<Float>) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var out: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, width / 4, height / 4,
                                     kCVPixelFormatType_TwoComponent16Half, attrs as CFDictionary, &out)
        guard st == kCVReturnSuccess, let b = out else { throw PixelBuffersError.creationFailed(st) }
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        for y in 0..<CVPixelBufferGetHeight(b) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to: Float16.self)
            for x in 0..<CVPixelBufferGetWidth(b) {
                let v = field(x * 4 + 2, y * 4 + 2)
                row[x * 2] = Float16(v.x)
                row[x * 2 + 1] = Float16(v.y)
            }
        }
        return b
    }
    return FlowPair(forward: try make(forward), backward: try make(backward), scaleX: 1, scaleY: 1)
}

final class SmearRendererTests: XCTestCase {
    let w = 640, h = 360

    struct Scene {
        var previous: CVPixelBuffer, current: CVPixelBuffer, next: CVPixelBuffer
        var toPrevious: FlowPair, toNext: FlowPair
    }

    func scene() throws -> Scene {
        Scene(
            previous: try SyntheticFrames.square(width: w, height: h, squareX: 260, squareY: 150, size: 60),
            current: try SyntheticFrames.square(width: w, height: h, squareX: 300, squareY: 150, size: 60),
            next: try SyntheticFrames.square(width: w, height: h, squareX: 340, squareY: 150, size: 60),
            toPrevious: try constantFlow(width: w, height: h, dx: -40, dy: 0),
            toNext: try constantFlow(width: w, height: h, dx: 40, dy: 0))
    }

    func render(_ s: Scene, amount: Double, samples: Int = 16) throws -> CVPixelBuffer {
        let r = try SmearRenderer(width: w, height: h)
        return try r.render(previous: s.previous, current: s.current, next: s.next,
                            flowToPrevious: s.toPrevious, flowToNext: s.toNext,
                            blurAmount: amount, samples: samples)
    }

    func maxDiff(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float {
        var m: Float = 0
        for y in 0..<h {
            for x in 0..<w {
                let p = PixelBuffers.read(a, x: x, y: y), q = PixelBuffers.read(b, x: x, y: y)
                m = max(m, abs(p.x - q.x), abs(p.y - q.y), abs(p.z - q.z), abs(p.w - q.w))
            }
        }
        return m
    }

    func testZeroBlurReturnsCurrentUnchanged() throws {
        let s = try scene()
        let out = try render(s, amount: 0)
        XCTAssertEqual(maxDiff(out, s.current), 0)
    }

    func testBlurWidensAlongMotionOnly() throws {
        let out = try render(try scene(), amount: 1.5, samples: 16)
        let row = try XCTUnwrap(SyntheticFrames.brightExtent(out, row: 180, threshold: 0.05))
        XCTAssertEqual(Double(row.maxX - row.minX + 1), 120, accuracy: 8)
        XCTAssertEqual(Double(row.minX + row.maxX) / 2, 330, accuracy: 4)
        let col = try XCTUnwrap(SyntheticFrames.brightExtent(out, column: 330, threshold: 0.5))
        XCTAssertEqual(Double(col.maxY - col.minY + 1), 60, accuracy: 2)
    }

    func testHalfAmountGivesHalfWidening() throws {
        let out = try render(try scene(), amount: 0.75, samples: 16)
        let row = try XCTUnwrap(SyntheticFrames.brightExtent(out, row: 180, threshold: 0.05))
        XCTAssertEqual(Double(row.maxX - row.minX + 1), 90, accuracy: 8)
    }

    func testMissingNextUsesCurrentForThoseSamples() throws {
        let cur = try SyntheticFrames.square(width: w, height: h, squareX: 300, squareY: 150, size: 60)
        let prev = try SyntheticFrames.square(width: w, height: h, squareX: 260, squareY: 150, size: 60)
        let toPrev = try constantFlow(width: w, height: h, dx: -40, dy: 0)
        let r = try SmearRenderer(width: w, height: h)
        let out = try r.render(previous: prev, current: cur, next: nil,
                               flowToPrevious: toPrev, flowToNext: nil, blurAmount: 1.5, samples: 16)
        let blurred = try XCTUnwrap(SyntheticFrames.brightExtent(out, row: 180, threshold: 0.05))
        XCTAssertEqual(Double(blurred.maxX), 359, accuracy: 2)
        XCTAssertLessThan(blurred.minX, 300)
    }

    func testBothNeighboursMissingEqualsCurrent() throws {
        let s = try scene()
        let r = try SmearRenderer(width: w, height: h)
        let out = try r.render(previous: nil, current: s.current, next: nil,
                               flowToPrevious: nil, flowToNext: nil, blurAmount: 1.5, samples: 16)
        XCTAssertLessThan(maxDiff(out, s.current), 0.001)
    }

    func testAmountAboveTwoIsClamped() throws {
        let s = try scene()
        XCTAssertLessThan(maxDiff(try render(s, amount: 5.0), try render(s, amount: 2.0)), 0.001)
    }

    func testFlatColourUnchanged() throws {
        let c = SIMD4<Float>(0.2, 0.5, 0.8, 1)
        let s = Scene(
            previous: try SyntheticFrames.flat(width: w, height: h, color: c),
            current: try SyntheticFrames.flat(width: w, height: h, color: c),
            next: try SyntheticFrames.flat(width: w, height: h, color: c),
            toPrevious: try constantFlow(width: w, height: h, dx: -37, dy: 11),
            toNext: try constantFlow(width: w, height: h, dx: 37, dy: -11))
        XCTAssertLessThan(maxDiff(try render(s, amount: 1.5), s.current), 0.01)
    }

    /// A static HUD box over a moving background: its pixels have zero motion, and the background
    /// around it must not pick the box up when it gathers samples along its own motion.
    func testStaticBoxIsNotDraggedIntoMovingBackground() throws {
        let boxX = 200, boxY = 100, boxSize = 24
        func frame(_ shift: Int) throws -> CVPixelBuffer {
            let b = try SyntheticFrames.pan(width: w, height: h, shiftX: shift, shiftY: 0, cell: 8, contrast: 0.2)
            PixelBuffers.fillRect(b, x: boxX, y: boxY, w: boxSize, h: boxSize, SIMD4(1, 1, 1, 1))
            return b
        }
        func inBox(_ x: Int, _ y: Int) -> Bool {
            x >= boxX - 4 && x < boxX + boxSize + 4 && y >= boxY - 4 && y < boxY + boxSize + 4
        }
        let toNext = try flowField(width: w, height: h) { x, y in inBox(x, y) ? SIMD2(0, 0) : SIMD2(40, 0) }
        let toPrev = try flowField(width: w, height: h) { x, y in inBox(x, y) ? SIMD2(0, 0) : SIMD2(-40, 0) }
        let r = try SmearRenderer(width: w, height: h)
        let out = try r.render(previous: try frame(-40), current: try frame(0), next: try frame(40),
                               flowToPrevious: toPrev, flowToNext: toNext, blurAmount: 1.5, samples: 16)
        // Just to the right of the box the background must stay about its own grey (0.5), not brighten.
        var sum: Float = 0, n: Float = 0
        for y in (boxY + 4)..<(boxY + boxSize - 4) {
            for x in (boxX + boxSize + 8)..<(boxX + boxSize + 28) { sum += PixelBuffers.read(out, x: x, y: y).x; n += 1 }
        }
        print("hudBox: background next to box mean \(sum / n), box centre \(PixelBuffers.read(out, x: boxX + boxSize / 2, y: boxY + boxSize / 2).x)")
        XCTAssertLessThan(sum / n, 0.54)
        // The box itself stays crisp.
        XCTAssertGreaterThan(PixelBuffers.read(out, x: boxX + boxSize / 2, y: boxY + boxSize / 2).x, 0.98)
    }

    /// A static glyph in a moving background, flow cells exactly on the glyph (no
    /// zero-flow margin around it). Returns how much the glyph brightens the background within 12 px
    /// either side of it, measured against the same render without the glyph.
    /// `glyphBackward` is the backward-flow vector on the glyph's own cells (forward is always 0 there).
    func glyphBrightening(speed: Float, x0: Int = 200, gw: Int = 24, glyphBackward: Float = 0) throws -> Float {
        let y0 = 100, gh = 24
        func frame(_ shift: Int, glyph: Bool) throws -> CVPixelBuffer {
            let b = try SyntheticFrames.pan(width: w, height: h, shiftX: shift, shiftY: 0, cell: 8, contrast: 0.2)
            if glyph { PixelBuffers.fillRect(b, x: x0, y: y0, w: gw, h: gh, SIMD4(1, 1, 1, 1)) }
            return b
        }
        // Flow lives on 4x4 cells: the glyph's own cells (centres x0+2 ... x0+gw-2) carry the glyph's motion.
        func onGlyph(_ x: Int, _ y: Int) -> Bool { x >= x0 && x < x0 + gw && y >= y0 && y < y0 + gh }
        let sp = Int(speed)
        func render(glyph: Bool) throws -> CVPixelBuffer {
            let toNext = try flowPairFields(width: w, height: h,
                forward: { x, y in onGlyph(x, y) ? SIMD2(0, 0) : SIMD2(speed, 0) },
                backward: { x, y in onGlyph(x, y) ? SIMD2(-glyphBackward, 0) : SIMD2(-speed, 0) })
            let toPrev = try flowPairFields(width: w, height: h,
                forward: { x, y in onGlyph(x, y) ? SIMD2(0, 0) : SIMD2(-speed, 0) },
                backward: { x, y in onGlyph(x, y) ? SIMD2(glyphBackward, 0) : SIMD2(speed, 0) })
            let r = try SmearRenderer(width: w, height: h)
            return try r.render(previous: try frame(-sp, glyph: glyph), current: try frame(0, glyph: glyph),
                                next: try frame(sp, glyph: glyph),
                                flowToPrevious: toPrev, flowToNext: toNext, blurAmount: 1.5, samples: 16)
        }
        let with = try render(glyph: true), without = try render(glyph: false)
        var sum: Float = 0, n: Float = 0
        for y in (y0 + 4)..<(y0 + gh - 4) {
            for x in Array((x0 + gw)..<(x0 + gw + 12)) + Array((x0 - 12)..<x0) {
                sum += PixelBuffers.read(with, x: x, y: y).x - PixelBuffers.read(without, x: x, y: y).x
                n += 1
            }
        }
        return sum / n
    }

    /// Flow cells exactly on the glyph and nothing more: the 2 px edge ring must still be protected.
    func testStaticGlyphWithoutFlowMarginDoesNotLeakIntoBackground() throws {
        for speed: Float in [20, 40] {
            let b = try glyphBrightening(speed: speed)
            print("glyphNoMargin speed \(speed): brightening \(b)")
            XCTAssertLessThan(b, 0.012, "speed \(speed)")
        }
    }

    /// A thin (one flow cell wide) static stroke is protected as well.
    func testThinStaticStrokeDoesNotLeakIntoBackground() throws {
        let b = try glyphBrightening(speed: 20, gw: 4)
        print("thinStroke: brightening \(b)")
        XCTAssertLessThan(b, 0.012)
    }

    /// Static glyph whose forward flow is 0 but whose backward flow bled in from the background (so the
    /// forward-backward check fails and confidence is about 0): it is still static, still protected.
    func testStaticGlyphWithLowConfidenceFlowIsStillProtected() throws {
        for speed: Float in [20, 40] {
            let b = try glyphBrightening(speed: speed, glyphBackward: speed / 2)
            print("glyphLowConf speed \(speed): brightening \(b)")
            XCTAssertLessThan(b, 0.012, "speed \(speed)")
        }
    }

    /// Cause of the "stair-step blocks" at frame 79: where the forward flow is unreliable and the
    /// backward-derived vector is reliable the velocity pass used to switch to the backward vector per
    /// flow cell, so a ragged patch of such cells painted a cell-sized blotch. Fixture: a +40 px band
    /// (an object edge) whose uncovered side (x 440..480) takes the backward fallback for y 100..200
    /// only, with a thin bright vertical line inside it on black. The line's smear length follows the
    /// vector, so its brightness along the patch's top edge shows how fast the vector changes: it must
    /// change over several rows, not in one.
    func testFallbackPatchEdgeFadesOverSeveralFlowCells() throws {
        let sp: Float = 40
        let frame = try PixelBuffers.make(width: w, height: h)
        PixelBuffers.fill(frame, SIMD4(0, 0, 0, 1))
        PixelBuffers.fillRect(frame, x: 452, y: 0, w: 6, h: h, SIMD4(1, 1, 1, 1))
        let toNext = try flowPairFields(width: w, height: h,
            forward: { x, y in x >= 300 && x < 440 ? SIMD2(sp, 0) : SIMD2(0, 0) },
            backward: { x, y in x >= 440 && x < 480 && y >= 100 && y < 200 ? SIMD2(-sp, 0) : SIMD2(0, 0) })
        let r = try SmearRenderer(width: w, height: h)
        r.usesPinnedDetection = false   // the fixture is a static picture, which pinning would (rightly) leave alone
        let out = try r.render(previous: nil, current: frame, next: frame,
                               flowToPrevious: nil, flowToNext: toNext, blurAmount: 1.5, samples: 16)
        // How far the line is smeared on row y: the number of pixels brighter than 0.04 between x 380 and 540.
        // It grows in proportion to the vector length there.
        func extent(_ y: Int) -> Int {
            (380..<540).filter { PixelBuffers.read(out, x: $0, y: y).x > 0.04 }.count
        }
        let outside = extent(60), inside = extent(150)
        var biggestStep = 0
        for y in 61..<150 { biggestStep = max(biggestStep, abs(extent(y) - extent(y - 1))) }
        print("fallbackPatchEdge: extent outside \(outside), inside \(inside), biggest one-row step \(biggestStep); rows 90..112: " +
              (90..<112).map { String(extent($0)) }.joined(separator: " "))
        XCTAssertLessThanOrEqual(outside, 8)
        XCTAssertGreaterThan(inside, 40)
        // Before the fix the whole change (about 35 px) happened in a single row.
        XCTAssertLessThan(Double(biggestStep), 0.6 * Double(inside - outside), "the patch edge is a cell-sized step")
    }

    /// Geometrically exact piecewise flow for the 60 px square moving +40 px/frame (positions 260/300/340).
    func exactObjectScene() throws -> Scene {
        func inSquare(_ x: Int, _ y: Int, _ left: Int) -> Bool {
            x >= left && x < left + 60 && y >= 150 && y < 210
        }
        let toNext = try flowPairFields(width: w, height: h,
            forward: { x, y in inSquare(x, y, 300) ? SIMD2(40, 0) : SIMD2(0, 0) },
            backward: { x, y in inSquare(x, y, 340) ? SIMD2(-40, 0) : SIMD2(0, 0) })
        let toPrev = try flowPairFields(width: w, height: h,
            forward: { x, y in inSquare(x, y, 300) ? SIMD2(-40, 0) : SIMD2(0, 0) },
            backward: { x, y in inSquare(x, y, 260) ? SIMD2(40, 0) : SIMD2(0, 0) })
        var s = try scene()
        s.toNext = toNext
        s.toPrevious = toPrev
        return s
    }

    /// The pixel just ahead of a moving square has forward flow 0 (nothing was there) but the backward
    /// flow is geometrically consistent: the "-backward" fallback must give it a smear.
    func testPixelAheadOfMovingObjectUsesBackwardFallback() throws {
        let s = try exactObjectScene()
        let r = try SmearRenderer(width: w, height: h)
        let out = try r.render(previous: nil, current: s.current, next: s.next,
                               flowToPrevious: nil, flowToNext: s.toNext, blurAmount: 1.5, samples: 16)
        var sum: Float = 0
        for x in 366..<374 { sum += PixelBuffers.read(out, x: x, y: 180).x }
        XCTAssertGreaterThan(sum / 8, 0.05, "pixel ahead of the square received no smear")
    }

    /// A moving object over a still black background must blur at its edges even with perfect flow.
    func testMovingObjectOverStillBackgroundIsBlurred() throws {
        let s = try exactObjectScene()
        let out = try render(s, amount: 1.5, samples: 16)
        let row = try XCTUnwrap(SyntheticFrames.brightExtent(out, row: 180, threshold: 0.05))
        let width = Double(row.maxX - row.minX + 1)
        print("objectOverStill: extent \(width) (minX \(row.minX), maxX \(row.maxX)), trailing edge x=300: \(PixelBuffers.read(out, x: 300, y: 180).x), leading edge x=359: \(PixelBuffers.read(out, x: 359, y: 180).x)")
        XCTAssertGreaterThan(width, 100)
        XCTAssertLessThan(width, 130)
        let trailing = PixelBuffers.read(out, x: 300, y: 180).x
        XCTAssertGreaterThan(trailing, 0.3)
        XCTAssertLessThan(trailing, 0.8)
    }

    /// Where forward and backward flow disagree, the forward vector is used and the neighbour frame
    /// is not mixed in; the longer vector must not win just for being longer.
    func testInconsistentBackwardFlowDoesNotInflateTheSmear() throws {
        let s = try scene()
        let toNext = try flowField(width: w, height: h, backwardScale: 2) { _, _ in SIMD2(20, 0) }
        let toPrev = try flowField(width: w, height: h, backwardScale: 2) { _, _ in SIMD2(-20, 0) }
        let r = try SmearRenderer(width: w, height: h)
        let out = try r.render(previous: s.previous, current: s.current, next: s.next,
                               flowToPrevious: toPrev, flowToNext: toNext, blurAmount: 1.5, samples: 16)
        let row = try XCTUnwrap(SyntheticFrames.brightExtent(out, row: 180, threshold: 0.05))
        // 60 px square + 15 px each side (0.75 x 20), not +30 each side from the doubled backward vector.
        XCTAssertEqual(Double(row.maxX - row.minX + 1), 90, accuracy: 8)
    }

    /// A thin line moving 100 px per frame must smear into a continuous streak, not a row of copies,
    /// even with the default 16 samples: the sample count adapts to the smear length.
    func testLongSmearOfThinLineIsContinuous() throws {
        func frame(_ x: Int) throws -> CVPixelBuffer {
            let b = try PixelBuffers.make(width: w, height: h)
            PixelBuffers.fill(b, SIMD4(0, 0, 0, 1))
            PixelBuffers.fillRect(b, x: x, y: 100, w: 6, h: 160, SIMD4(1, 1, 1, 1))
            return b
        }
        let r = try SmearRenderer(width: w, height: h)
        let out = try r.render(previous: try frame(200), current: try frame(300), next: try frame(400),
                               flowToPrevious: try constantFlow(width: w, height: h, dx: -100, dy: 0),
                               flowToNext: try constantFlow(width: w, height: h, dx: 100, dy: 0),
                               blurAmount: 1.5, samples: 16)
        var lowest: Float = 1
        for x in 245..<355 { lowest = min(lowest, PixelBuffers.read(out, x: x, y: 180).x) }
        XCTAssertGreaterThan(lowest, 0.008, "gap in the streak")
    }

    // MARK: - Pinned pixels

    /// Static ring glyph (24 px, 5 px stroke) over a background panning at `speed` px per frame, where
    /// the flow cells on the glyph carry the BACKGROUND's full velocity (flow bled in from the moving
    /// content behind it). Returns the stroke's lowest brightness (1 = sharp) and how much the glyph
    /// brightens the background within 12 px of it, measured against the same render without the glyph.
    func bledGlyph(speed: Float, pinned: Bool) throws -> (strokeMin: Float, leak: Float) {
        let x0 = 200, y0 = 100, gs = 24, stroke = 5
        let sp = Int(speed)
        func frame(_ shift: Int, glyph: Bool) throws -> CVPixelBuffer {
            let b = try SyntheticFrames.pan(width: w, height: h, shiftX: shift, shiftY: 0, cell: 8, contrast: 0.2)
            if glyph {
                PixelBuffers.fillRect(b, x: x0, y: y0, w: gs, h: stroke, SIMD4(1, 1, 1, 1))
                PixelBuffers.fillRect(b, x: x0, y: y0 + gs - stroke, w: gs, h: stroke, SIMD4(1, 1, 1, 1))
                PixelBuffers.fillRect(b, x: x0, y: y0, w: stroke, h: gs, SIMD4(1, 1, 1, 1))
                PixelBuffers.fillRect(b, x: x0 + gs - stroke, y: y0, w: stroke, h: gs, SIMD4(1, 1, 1, 1))
            }
            return b
        }
        func render(glyph: Bool) throws -> CVPixelBuffer {
            let r = try SmearRenderer(width: w, height: h)
            r.usesPinnedDetection = pinned
            return try r.render(previous: try frame(-sp, glyph: glyph), current: try frame(0, glyph: glyph),
                                next: try frame(sp, glyph: glyph),
                                flowToPrevious: try constantFlow(width: w, height: h, dx: -speed, dy: 0),
                                flowToNext: try constantFlow(width: w, height: h, dx: speed, dy: 0),
                                blurAmount: 1.5, samples: 16)
        }
        let with = try render(glyph: true), without = try render(glyph: false)
        var strokeMin: Float = 1
        for y in y0..<(y0 + gs) { for x in (x0 + 1)..<(x0 + stroke - 1) {
            strokeMin = min(strokeMin, PixelBuffers.read(with, x: x, y: y).x)
        } }
        var sum: Float = 0, n: Float = 0
        for y in (y0 + 4)..<(y0 + gs - 4) {
            for x in Array((x0 + gs)..<(x0 + gs + 12)) + Array((x0 - 12)..<x0) {
                sum += PixelBuffers.read(with, x: x, y: y).x - PixelBuffers.read(without, x: x, y: y).x
                n += 1
            }
        }
        return (strokeMin, sum / n)
    }

    /// A static glyph whose own flow cells carry the background's full velocity is still static in
    /// all three frames: it must stay sharp and must not leak into the background.
    func testStaticGlyphWithBledFlowStaysSharp() throws {
        for speed: Float in [20, 40] {
            let r = try bledGlyph(speed: speed, pinned: true)
            let off = try bledGlyph(speed: speed, pinned: false)
            print("bledGlyph speed \(speed): pinned stroke \(r.strokeMin) leak \(r.leak); without pinning stroke \(off.strokeMin) leak \(off.leak)")
            XCTAssertGreaterThan(r.strokeMin, 0.97, "speed \(speed)")
            XCTAssertLessThan(r.leak, 0.012, "speed \(speed)")
        }
    }

    /// Known risk, measured not hidden: a thin bar moving 40 px per frame over a textured STILL
    /// background. The background is the same in all three frames except where the bar is in one of
    /// them, so it counts as pinned, and the part of the trail that falls between the three instants
    /// may be lost. A flow estimator cannot give an exact vector in the gap between the bar's
    /// positions, so the fixture models the usual outcome: the bar's vector spreads over the whole
    /// band the bar sweeps (rows 100..260), background included. Without pinning that band is smeared
    /// and the bar leaves a continuous trail (the best case); with pinning only pixels that differ in
    /// some frame can smear. Coverage = share of the 60 px the trail should span (x 270..336 without the bar's own 6 px) whose
    /// brightness, averaged over 60 rows, is raised by at least 0.01 over the bar-less render with
    /// the same flow; retained = pinned trail energy / unpinned trail energy.
    func testThinFastBarOverStillTexturedBackgroundTrailCoverage() throws {
        let barW = 6, travel = 40, x0 = 300
        func frame(_ barX: Int?) throws -> CVPixelBuffer {
            let b = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 8, contrast: 0.6)
            if let barX { PixelBuffers.fillRect(b, x: barX, y: 100, w: barW, h: 160, SIMD4(1, 1, 1, 1)) }
            return b
        }
        let v = Float(travel)
        func inBand(_ y: Int) -> Bool { y >= 100 && y < 260 }
        let toNext = try flowField(width: w, height: h) { _, y in inBand(y) ? SIMD2(v, 0) : SIMD2(0, 0) }
        let toPrev = try flowField(width: w, height: h) { _, y in inBand(y) ? SIMD2(-v, 0) : SIMD2(0, 0) }
        func coverage(pinned: Bool) throws -> (Double, Double) {
            let r = try SmearRenderer(width: w, height: h)
            r.usesPinnedDetection = pinned
            let withBar = try r.render(previous: try frame(x0 - travel), current: try frame(x0), next: try frame(x0 + travel),
                                       flowToPrevious: toPrev, flowToNext: toNext, blurAmount: 1.5, samples: 16)
            let r2 = try SmearRenderer(width: w, height: h)
            r2.usesPinnedDetection = pinned
            let noBar = try r2.render(previous: try frame(nil), current: try frame(nil), next: try frame(nil),
                                      flowToPrevious: toPrev, flowToNext: toNext, blurAmount: 1.5, samples: 16)
            var covered = 0.0, excess = 0.0
            let xs = ((x0 - 30)..<(x0 + barW + 30)).filter { $0 < x0 || $0 >= x0 + barW }   // the trail, not the bar itself
            for x in xs {
                var e: Float = 0
                for y in 150..<210 { e += PixelBuffers.read(withBar, x: x, y: y).x - PixelBuffers.read(noBar, x: x, y: y).x }
                e /= 60
                if e >= 0.01 { covered += 1 }
                excess += Double(e)
            }
            return (covered / Double(xs.count), excess / Double(xs.count))
        }
        let on = try coverage(pinned: true), off = try coverage(pinned: false)
        print("thinBarTrail: coverage without pinning \(off.0) (mean excess \(off.1)); with pinning \(on.0) (mean excess \(on.1)); retained \(on.1 / off.1)")
        XCTAssertGreaterThan(off.0, 0.9, "baseline: without pinning the trail is continuous")
    }
}
