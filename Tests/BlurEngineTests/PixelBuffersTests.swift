import XCTest
import CoreVideo
@testable import BlurEngine

final class PixelBuffersTests: XCTestCase {
    func testMakeGivesHalfFloatMetalCompatibleBuffer() throws {
        let b = try PixelBuffers.make(width: 2560, height: 1440)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_64RGBAHalf)
        XCTAssertEqual(CVPixelBufferGetWidth(b), 2560)
        XCTAssertEqual(CVPixelBufferGetHeight(b), 1440)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(b))
    }

    func testFillRectAndRead() throws {
        let b = try PixelBuffers.make(width: 64, height: 64)
        PixelBuffers.fill(b, SIMD4(0, 0, 0, 1))
        PixelBuffers.fillRect(b, x: 10, y: 20, w: 5, h: 5, SIMD4(1, 0.5, 0.25, 1))
        XCTAssertEqual(PixelBuffers.read(b, x: 12, y: 22).y, 0.5, accuracy: 0.001)
        XCTAssertEqual(PixelBuffers.read(b, x: 9, y: 22).x, 0, accuracy: 0.001)
    }

    func testBrightExtentOfSquare() throws {
        let b = try SyntheticFrames.square(width: 640, height: 360, squareX: 100, squareY: 150, size: 60)
        let e = SyntheticFrames.brightExtent(b, row: 180, threshold: 0.5)
        XCTAssertEqual(e?.minX, 100); XCTAssertEqual(e?.maxX, 159)
    }
}
