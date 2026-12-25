import CoreVideo
import IOSurface

public enum PixelBuffersError: Error {
    case creationFailed(CVReturn)
}

/// Helpers for the engine's one pixel format: 64RGBAHalf, IOSurface-backed, Metal-compatible.
public enum PixelBuffers {
    public static func make(width: Int, height: Int) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var out: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &out)
        guard status == kCVReturnSuccess, let buffer = out else {
            throw PixelBuffersError.creationFailed(status)
        }
        return buffer
    }

    /// Reads one pixel as (r, g, b, a) floats.
    public static func read(_ b: CVPixelBuffer, x: Int, y: Int) -> SIMD4<Float> {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(b)!
        let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(b))
            .assumingMemoryBound(to: Float16.self)
        let p = row + x * 4
        return SIMD4(Float(p[0]), Float(p[1]), Float(p[2]), Float(p[3]))
    }

    public static func fill(_ b: CVPixelBuffer, _ color: SIMD4<Float>) {
        fillRect(b, x: 0, y: 0, w: CVPixelBufferGetWidth(b), h: CVPixelBufferGetHeight(b), color)
    }

    /// Fills a rectangle, clipped to the buffer bounds.
    public static func fillRect(_ b: CVPixelBuffer, x: Int, y: Int, w: Int, h: Int, _ color: SIMD4<Float>) {
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = CVPixelBufferGetBaseAddress(b)!
        let bytesPerRow = CVPixelBufferGetBytesPerRow(b)
        let x0 = max(0, x), x1 = min(CVPixelBufferGetWidth(b), x + w)
        let y0 = max(0, y), y1 = min(CVPixelBufferGetHeight(b), y + h)
        guard x0 < x1, y0 < y1 else { return }
        let c = (Float16(color.x), Float16(color.y), Float16(color.z), Float16(color.w))
        for yy in y0..<y1 {
            let row = base.advanced(by: yy * bytesPerRow).assumingMemoryBound(to: Float16.self)
            for xx in x0..<x1 {
                let p = row + xx * 4
                p[0] = c.0; p[1] = c.1; p[2] = c.2; p[3] = c.3
            }
        }
    }
}
