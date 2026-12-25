import XCTest
import CoreVideo
@testable import BlurEngine

final class FlowEstimatorTests: XCTestCase {
    private let w = 2560, h = 1440

    func testMovingSquareFlow() async throws {
        let a = try SyntheticFrames.square(width: w, height: h, squareX: 1000, squareY: 600, size: 200, textured: true)
        let b = try SyntheticFrames.square(width: w, height: h, squareX: 1040, squareY: 600, size: 200, textured: true)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let pair = try await est.flow(from: a, to: b, sequential: false)
        let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1100, y: 700)
        XCTAssertEqual(f.x, 40, accuracy: 6); XCTAssertEqual(f.y, 0, accuracy: 6)
        let r = FlowEstimator.readFlow(pair, forward: false, atFullResX: 1140, y: 700)
        XCTAssertEqual(r.x, -40, accuracy: 6); XCTAssertEqual(r.y, 0, accuracy: 6)
    }

    func testStaticSceneHasNoFlow() async throws {
        let a = try SyntheticFrames.square(width: w, height: h, squareX: 1000, squareY: 600, size: 200, textured: true)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let pair = try await est.flow(from: a, to: a, sequential: false)
        let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1100, y: 700)
        XCTAssertLessThan(abs(f.x) + abs(f.y), 1)
    }

    func testVerticalMotionSign() async throws {
        let a = try SyntheticFrames.square(width: w, height: h, squareX: 1000, squareY: 600, size: 200, textured: true)
        let b = try SyntheticFrames.square(width: w, height: h, squareX: 1000, squareY: 630, size: 200, textured: true)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let pair = try await est.flow(from: a, to: b, sequential: false)
        let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1100, y: 700)
        XCTAssertEqual(f.y, 30, accuracy: 6); XCTAssertEqual(f.x, 0, accuracy: 6)
    }

    /// The raw flow unit and the flow grid are measured per estimator; check both at several frame
    /// sizes by reading a uniform pan at the centre and far from it. At 2560x1440 the flow buffer is
    /// 480x270 but only its top-left 320x180 holds flow, and at 2048x1152 the buffer (276x276) does
    /// not even have the frame's aspect ratio, so positions near the right/bottom edge catch a wrong
    /// mapping from frame pixels to flow pixels.
    func testFlowIsInFullResPixelsAtSeveralFrameSizes() async throws {
        for (fw, fh) in [(1280, 720), (1920, 1080), (2048, 1152), (2560, 1080), (2560, 1440)] {
            let a = try SyntheticFrames.pan(width: fw, height: fh, shiftX: 0, shiftY: 0, cell: 8, contrast: 1)
            let b = try SyntheticFrames.pan(width: fw, height: fh, shiftX: 40, shiftY: 30, cell: 8, contrast: 1)
            let est = try FlowEstimator(width: fw, height: fh, quality: .normal)
            let pair = try await est.flow(from: a, to: b, sequential: false)
            for (x, y) in [(fw / 2, fh / 2), (200, 200), (fw - 300, fh - 300), (fw - 300, 200), (200, fh - 300)] {
                let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: x, y: y)
                XCTAssertEqual(f.x, 40, accuracy: 6, "\(fw)x\(fh) forward x at \(x),\(y)")
                XCTAssertEqual(f.y, 30, accuracy: 6, "\(fw)x\(fh) forward y at \(x),\(y)")
                let r = FlowEstimator.readFlow(pair, forward: false, atFullResX: x + 40, y: y + 30)
                XCTAssertEqual(r.x, -40, accuracy: 6, "\(fw)x\(fh) backward x at \(x),\(y)")
                XCTAssertEqual(r.y, -30, accuracy: 6, "\(fw)x\(fh) backward y at \(x),\(y)")
            }
        }
    }

    /// Low-contrast, coarse texture: the raw unit must not depend on the content.
    func testLowContrastCoarseTextureFlow() async throws {
        let a = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 32, contrast: 0.1)
        let b = try SyntheticFrames.pan(width: w, height: h, shiftX: 40, shiftY: 0, cell: 32, contrast: 0.1)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        for sequential in [false, true] {
            let pair = try await est.flow(from: a, to: b, sequential: sequential)
            let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1280, y: 720)
            XCTAssertEqual(f.x, 40, accuracy: 6, "sequential \(sequential)"); XCTAssertEqual(f.y, 0, accuracy: 6)
        }
    }

    /// `.quality` is accepted and behaves like `.normal` (see `FlowQuality`).
    func testQualityModeIsAccepted() async throws {
        let a = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 8, contrast: 1)
        let b = try SyntheticFrames.pan(width: w, height: h, shiftX: 40, shiftY: 0, cell: 8, contrast: 1)
        let est = try FlowEstimator(width: w, height: h, quality: .quality)
        let pair = try await est.flow(from: a, to: b, sequential: false)
        let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1280, y: 720)
        XCTAssertEqual(f.x, 40, accuracy: 6); XCTAssertEqual(f.y, 0, accuracy: 6)
    }

    /// The flow buffers are unpadded: they cover the whole frame, so normalised sampling is valid.
    func testFlowBuffersAreUnpadded() async throws {
        let a = try SyntheticFrames.pan(width: w, height: h, shiftX: 0, shiftY: 0, cell: 8, contrast: 1)
        let b = try SyntheticFrames.pan(width: w, height: h, shiftX: 40, shiftY: 0, cell: 8, contrast: 1)
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        let pair = try await est.flow(from: a, to: b, sequential: false)
        let bw = CVPixelBufferGetWidth(pair.forward), bh = CVPixelBufferGetHeight(pair.forward)
        XCTAssertEqual(Float(bw) * pair.scaleX, Float(w), accuracy: pair.scaleX)
        XCTAssertEqual(Float(bh) * pair.scaleY, Float(h), accuracy: pair.scaleY)
        XCTAssertEqual(CVPixelBufferGetWidth(pair.backward), bw)
        // Last flow pixel (bottom-right) is real flow, not padding.
        let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: w - 200, y: h - 200)
        XCTAssertEqual(f.x, 40, accuracy: 6)
    }

    func testUnsupportedSizeThrows() {
        XCTAssertThrowsError(try FlowEstimator(width: 20000, height: 20000, quality: .normal))
    }

    /// Sequential mode is only valid for a true chain: each call's source is the previous call's
    /// next frame. Uneven pan steps make any mis-pairing (2-3 frame gaps) show clearly.
    func testSequentialChainGivesTrueStepFlow() async throws {
        let shifts = [0, 20, 40, 100, 160, 180]
        let frames = try shifts.map { try SyntheticFrames.pan(width: w, height: h, shiftX: $0, shiftY: 0, cell: 8, contrast: 1) }
        let est = try FlowEstimator(width: w, height: h, quality: .normal)
        for i in 0..<(frames.count - 1) {
            let pair = try await est.flow(from: frames[i], to: frames[i + 1], sequential: i > 0)
            let truth = Float(shifts[i + 1] - shifts[i])
            let f = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1200, y: 700)
            let b = FlowEstimator.readFlow(pair, forward: false, atFullResX: 1200, y: 700)
            XCTAssertEqual(f.x, truth, accuracy: 4, "forward, pair \(i)")
            XCTAssertEqual(b.x, -truth, accuracy: 4, "backward, pair \(i)")
        }
    }

    /// Characterisation of the object-over-static-background risk (an early experiment
    /// measured about 0 px there). The other flow tests use a whole-frame pan, which only proves units
    /// and sign. With THIS fixture (a textured square with its own random 8 px pattern over a static
    /// textured background) the object does get its true flow, so that zero result depends on
    /// content that this fixture does not reproduce. Whether real footage behaves (an enemy or viewmodel
    /// over a still scene) is still to be checked on a real clip.
    func testObjectOverStaticBackgroundGetsItsOwnFlow() async throws {
        for contrast: Float in [1, 0.3] {
            let a = try SyntheticFrames.objectOverStatic(width: w, height: h, squareX: 1000, squareY: 600, size: 200, backgroundContrast: contrast)
            let b = try SyntheticFrames.objectOverStatic(width: w, height: h, squareX: 1040, squareY: 600, size: 200, backgroundContrast: contrast)
            let est = try FlowEstimator(width: w, height: h, quality: .normal)
            let pair = try await est.flow(from: a, to: b, sequential: false)
            let inside = FlowEstimator.readFlow(pair, forward: true, atFullResX: 1100, y: 700)
            let background = FlowEstimator.readFlow(pair, forward: true, atFullResX: 300, y: 300)
            XCTAssertEqual(inside.x, 40, accuracy: 8, "object, background contrast \(contrast)")
            XCTAssertLessThan(abs(background.x) + abs(background.y), 3, "background, contrast \(contrast)")
        }
    }
}
