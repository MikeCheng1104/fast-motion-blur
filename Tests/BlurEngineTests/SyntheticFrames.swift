import CoreVideo
@testable import BlurEngine

/// Deterministic test frames and measurement helpers.
enum SyntheticFrames {
    /// White square on opaque black. The square covers x in [squareX, squareX+size), y likewise.
    ///
    /// With `textured`, the whole frame carries a seeded pseudo-random grey pattern (8x8 pixel cells,
    /// anchored to the square's corner, so it translates rigidly with the square) and the square is
    /// brighter: grey 0.5-1.0 inside, 0-0.5 outside. Apple's optical flow needs texture everywhere:
    /// on a flat black background it under-reports the square's motion by 30-50%, and a static
    /// textured background pins the flow of the square to zero. Moving the pattern with the square
    /// makes the true flow the same everywhere (a camera pan following the square).
    static func square(width: Int, height: Int, squareX: Int, squareY: Int, size: Int,
                       textured: Bool = false) throws -> CVPixelBuffer {
        let b = try PixelBuffers.make(width: width, height: height)
        guard textured else {
            PixelBuffers.fill(b, SIMD4(0, 0, 0, 1))
            PixelBuffers.fillRect(b, x: squareX, y: squareY, w: size, h: size, SIMD4(1, 1, 1, 1))
            return b
        }
        let cell = 8
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        let bytesPerRow = CVPixelBufferGetBytesPerRow(b)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
            let cy = floorDiv(y - squareY, cell)
            let insideY = y >= squareY && y < squareY + size
            for x in 0..<width {
                let c = cellValue(floorDiv(x - squareX, cell), cy)
                let inside = insideY && x >= squareX && x < squareX + size
                let v = Float16(inside ? 0.5 + 0.5 * c : 0.5 * c)
                let p = row + x * 4
                p[0] = v; p[1] = v; p[2] = v; p[3] = 1
            }
        }
        return b
    }

    /// A textured square (its own pattern, moving with it) over a STATIC textured background.
    /// Unlike `square(textured:)`, only the object moves. Used to document a known limit of Apple's flow.
    static func objectOverStatic(width: Int, height: Int, squareX: Int, squareY: Int, size: Int,
                              backgroundContrast: Float = 1) throws -> CVPixelBuffer {
        let b = try pan(width: width, height: height, shiftX: 0, shiftY: 0, cell: 8, contrast: backgroundContrast)
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        let bytesPerRow = CVPixelBufferGetBytesPerRow(b)
        for y in squareY..<(squareY + size) {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
            for x in squareX..<(squareX + size) {
                let v = Float16(cellValue(floorDiv(x - squareX, 8) + 5000, floorDiv(y - squareY, 8) + 5000))
                let p = row + x * 4
                p[0] = v; p[1] = v; p[2] = v; p[3] = 1
            }
        }
        return b
    }

    /// Whole-frame seeded grey texture translated by (shiftX, shiftY): a rigid pan.
    /// `cell` is the texture cell size in pixels, `contrast` scales the grey range around 0.5.
    static func pan(width: Int, height: Int, shiftX: Int, shiftY: Int, cell: Int, contrast: Float) throws -> CVPixelBuffer {
        let b = try PixelBuffers.make(width: width, height: height)
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        let bytesPerRow = CVPixelBufferGetBytesPerRow(b)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
            let cy = floorDiv(y - shiftY, cell)
            for x in 0..<width {
                let v = Float16(0.5 + contrast * (cellValue(floorDiv(x - shiftX, cell), cy) - 0.5))
                let p = row + x * 4
                p[0] = v; p[1] = v; p[2] = v; p[3] = 1
            }
        }
        return b
    }

    private static func floorDiv(_ a: Int, _ b: Int) -> Int {
        a >= 0 ? a / b : -((-a + b - 1) / b)
    }

    /// Deterministic pseudo-random value in [0, 1) for a texture cell (integer hash, fixed seed).
    private static func cellValue(_ x: Int, _ y: Int) -> Float {
        var h = UInt32(truncatingIfNeeded: x) &* 374_761_393 &+ UInt32(truncatingIfNeeded: y) &* 668_265_263 &+ 2_463_534_242
        h = (h ^ (h >> 13)) &* 1_274_126_177
        h ^= h >> 16
        return Float(h % 1000) / 1000
    }

    static func flat(width: Int, height: Int, color: SIMD4<Float>) throws -> CVPixelBuffer {
        let b = try PixelBuffers.make(width: width, height: height)
        PixelBuffers.fill(b, color)
        return b
    }

    /// First and last x on `row` whose red channel exceeds `threshold`; nil if none.
    static func brightExtent(_ b: CVPixelBuffer, row: Int, threshold: Float) -> (minX: Int, maxX: Int)? {
        var lo: Int?, hi: Int?
        for x in 0..<CVPixelBufferGetWidth(b) where PixelBuffers.read(b, x: x, y: row).x > threshold {
            if lo == nil { lo = x }
            hi = x
        }
        guard let lo, let hi else { return nil }
        return (lo, hi)
    }

    /// First and last y on `column` whose red channel exceeds `threshold`; nil if none.
    static func brightExtent(_ b: CVPixelBuffer, column: Int, threshold: Float) -> (minY: Int, maxY: Int)? {
        var lo: Int?, hi: Int?
        for y in 0..<CVPixelBufferGetHeight(b) where PixelBuffers.read(b, x: column, y: y).x > threshold {
            if lo == nil { lo = y }
            hi = y
        }
        guard let lo, let hi else { return nil }
        return (lo, hi)
    }
}
