import Accelerate
import CFMB
import CoreVideo
import Foundation

/// A host picture that passed validation: non-nil data, positive size, a known format and a row pitch
/// that holds a whole row. Reading or writing row y at `data + y * rowBytes` stays inside the host's buffer.
struct HostImage: @unchecked Sendable {
    let data: UnsafeMutableRawPointer
    let width: Int
    let height: Int
    let rowBytes: Int          // may be negative
    let format: Int32          // FMB_FORMAT_BGRA8 or FMB_FORMAT_BGRA32F

    /// The largest side the bridge accepts at all.
    static let maxSide = 65_535

    var bytesPerPixel: Int { format == Int32(FMB_FORMAT_BGRA8.rawValue) ? 4 : 16 }
    var is8Bit: Bool { format == Int32(FMB_FORMAT_BGRA8.rawValue) }

    func row(_ y: Int) -> UnsafeMutableRawPointer { data + y * rowBytes }

    /// nil when the description is not usable (null pointers, sizes, unknown format, short pitch).
    static func make(_ p: UnsafePointer<fmb_image>?) -> HostImage? {
        guard let p else { return nil }
        let img = p.pointee
        guard let data = img.data else { return nil }
        let w = Int(img.width), h = Int(img.height)
        guard w >= 1, h >= 1, w <= maxSide, h <= maxSide else { return nil }
        guard img.format == Int32(FMB_FORMAT_BGRA8.rawValue) || img.format == Int32(FMB_FORMAT_BGRA32F.rawValue) else { return nil }
        let bpp = img.format == Int32(FMB_FORMAT_BGRA8.rawValue) ? 4 : 16
        let pitch = Int(img.rowBytes)
        guard pitch != 0, abs(pitch) >= w * bpp else { return nil }
        return HostImage(data: data, width: w, height: h, rowBytes: pitch, format: img.format)
    }

    func sameShape(as other: HostImage) -> Bool {
        width == other.width && height == other.height && format == other.format
    }
}

/// Host pixels to and from the engine's format (64RGBAHalf, R G B A), row by row.
///
/// Meaning is unchanged: 8-bit n becomes n/255, float is taken as is (not clamped above 1, negatives and
/// NaN become 0; values beyond what a half can hold are held at 65504). Rows are addressed the way the
/// host describes them (`data + y * rowBytes`), so the order of the rows is the host's on the way in and on
/// the way out, whatever the sign of `rowBytes`, for every picture.
enum FrameConvert {
    private struct RowBody: @unchecked Sendable { let run: (Int) -> Void }

    /// Runs `body(y)` for every row, spread over the CPU cores in chunks of rows. Returns when all rows are done.
    private static func forEachRow(_ rows: Int, _ body: (Int) -> Void) {
        let chunk = 64
        let chunks = (rows + chunk - 1) / chunk
        if chunks <= 1 {
            for y in 0..<rows { body(y) }
            return
        }
        withoutActuallyEscaping(body) { escapable in
            let box = RowBody(run: escapable)
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                let start = c * chunk
                let end = min(rows, start + chunk)
                for y in start..<end { box.run(y) }
            }
        }
    }

    private static let permuteRB: [UInt8] = [2, 1, 0, 3]

    /// Converts `src` into `dst` (same width and height) as RGBA half.
    static func toHalf(_ src: HostImage, into dst: CVPixelBuffer) throws {
        guard CVPixelBufferGetWidth(dst) == src.width, CVPixelBufferGetHeight(dst) == src.height,
              CVPixelBufferGetPixelFormatType(dst) == kCVPixelFormatType_64RGBAHalf else { throw ConvertError.shape }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { throw ConvertError.lock }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let base = CVPixelBufferGetBaseAddress(dst) else { throw ConvertError.lock }
        try toHalf(src, base: base, pitch: CVPixelBufferGetBytesPerRow(dst))
    }

    /// Converts `src` into the memory at `base` (rows `pitch` bytes apart, width*8 bytes used per row).
    static func toHalf(_ src: HostImage, base: UnsafeMutableRawPointer, pitch: Int) throws {
        guard pitch >= src.width * 8 else { throw ConvertError.shape }
        let w = src.width
        if src.is8Bit {
            forEachRow(src.height) { y in
                let s = src.row(y), d = base + y * pitch
                var sBuf = vImage_Buffer(data: s, height: 1, width: vImagePixelCount(w * 4), rowBytes: w * 4)
                var dBuf = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(w * 4), rowBytes: w * 8)
                _ = vImageConvert_Planar8toPlanar16F(&sBuf, &dBuf, vImage_Flags(kvImageDoNotTile))
                var d4 = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(w), rowBytes: w * 8)
                _ = vImagePermuteChannels_ARGB16U(&d4, &d4, permuteRB, vImage_Flags(kvImageDoNotTile))
            }
        } else {
            forEachRow(src.height) { y in
                let s = UnsafeRawPointer(src.row(y)), d = base + y * pitch
                for x in 0..<w {
                    let o = x * 16
                    // BGRA in, RGBA out.
                    let b = s.loadUnaligned(fromByteOffset: o, as: Float.self)
                    let g = s.loadUnaligned(fromByteOffset: o + 4, as: Float.self)
                    let r = s.loadUnaligned(fromByteOffset: o + 8, as: Float.self)
                    let a = s.loadUnaligned(fromByteOffset: o + 12, as: Float.self)
                    let q = d + x * 8
                    q.storeBytes(of: clean(r), toByteOffset: 0, as: Float16.self)
                    q.storeBytes(of: clean(g), toByteOffset: 2, as: Float16.self)
                    q.storeBytes(of: clean(b), toByteOffset: 4, as: Float16.self)
                    q.storeBytes(of: clean(a), toByteOffset: 6, as: Float16.self)
                }
            }
        }
    }

    @inline(__always)
    private static func clean(_ x: Float) -> Float16 {
        // NaN fails both comparisons of the first test and becomes 0, like negatives.
        x > 0 ? (x < 65504 ? Float16(x) : Float16(65504)) : 0
    }

    /// Converts RGBA half `src` into the host picture `dst` (same width and height).
    static func fromHalf(_ src: CVPixelBuffer, into dst: HostImage) throws {
        guard CVPixelBufferGetWidth(src) == dst.width, CVPixelBufferGetHeight(src) == dst.height,
              CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_64RGBAHalf else { throw ConvertError.shape }
        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { throw ConvertError.lock }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(src) else { throw ConvertError.lock }
        let pitch = CVPixelBufferGetBytesPerRow(src)
        let w = dst.width
        guard pitch >= w * 8 else { throw ConvertError.shape }
        if dst.is8Bit {
            forEachRow(dst.height) { y in
                let s = base + y * pitch, d = dst.row(y)
                var sBuf = vImage_Buffer(data: s, height: 1, width: vImagePixelCount(w * 4), rowBytes: w * 8)
                var dBuf = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(w * 4), rowBytes: w * 4)
                _ = vImageConvert_Planar16FtoPlanar8(&sBuf, &dBuf, vImage_Flags(kvImageDoNotTile))
                var d4 = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(w), rowBytes: w * 4)
                _ = vImagePermuteChannels_ARGB8888(&d4, &d4, permuteRB, vImage_Flags(kvImageDoNotTile))
            }
        } else {
            forEachRow(dst.height) { y in
                let s = UnsafeRawPointer(base + y * pitch), d = dst.row(y)
                for x in 0..<w {
                    let p = s + x * 8
                    let r = p.load(fromByteOffset: 0, as: Float16.self)
                    let g = p.load(fromByteOffset: 2, as: Float16.self)
                    let b = p.load(fromByteOffset: 4, as: Float16.self)
                    let a = p.load(fromByteOffset: 6, as: Float16.self)
                    let o = x * 16
                    d.storeBytes(of: Float(b), toByteOffset: o, as: Float.self)
                    d.storeBytes(of: Float(g), toByteOffset: o + 4, as: Float.self)
                    d.storeBytes(of: Float(r), toByteOffset: o + 8, as: Float.self)
                    d.storeBytes(of: Float(a), toByteOffset: o + 12, as: Float.self)
                }
            }
        }
    }

    /// Converts `src` (any size) into `dst` at the size of `dst`: the same size is a plain conversion,
    /// another size is converted at its own size first and then scaled.
    static func toHalfResized(_ src: HostImage, into dst: CVPixelBuffer) throws {
        let dw = CVPixelBufferGetWidth(dst), dh = CVPixelBufferGetHeight(dst)
        if src.width == dw && src.height == dh {
            try toHalf(src, into: dst)
            return
        }
        // Scaled neighbours are rare (a quarter-resolution scrub next to a full one); the temporary
        // picture is not pooled.
        let pitch = src.width * 8
        let (bytes, overflow) = pitch.multipliedReportingOverflow(by: src.height)
        guard !overflow, let temp = malloc(bytes) else { throw ConvertError.memory }
        defer { free(temp) }
        try toHalf(src, base: temp, pitch: pitch)
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { throw ConvertError.lock }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let base = CVPixelBufferGetBaseAddress(dst) else { throw ConvertError.lock }
        var sBuf = vImage_Buffer(data: temp, height: vImagePixelCount(src.height), width: vImagePixelCount(src.width), rowBytes: pitch)
        var dBuf = vImage_Buffer(data: base, height: vImagePixelCount(dh), width: vImagePixelCount(dw),
                                 rowBytes: CVPixelBufferGetBytesPerRow(dst))
        guard vImageScale_ARGB16F(&sBuf, &dBuf, nil, vImage_Flags(kvImageEdgeExtend)) == kvImageNoError else {
            throw ConvertError.scale
        }
    }

    // MARK: - Fingerprint

    private static func splitmix64(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A 128-bit hash of the converted picture: the first width * 8 bytes of every row (row padding is
    /// ignored). Each row is hashed on its own (rows in parallel) and the row hashes are combined in row order.
    static func fingerprint(_ buffer: CVPixelBuffer) throws -> FrameFingerprint {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBAHalf else { throw ConvertError.shape }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw ConvertError.lock }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw ConvertError.lock }
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard pitch >= width * 8 else { throw ConvertError.shape }
        let words = width   // one 8-byte word per pixel
        let rowA = UnsafeMutablePointer<UInt64>.allocate(capacity: height)
        let rowB = UnsafeMutablePointer<UInt64>.allocate(capacity: height)
        defer { rowA.deallocate(); rowB.deallocate() }
        forEachRow(height) { y in
            var h1: UInt64 = 0, h2: UInt64 = 0
            fmb_hash_row(base + y * pitch, UInt64(words), UInt64(truncatingIfNeeded: y), &h1, &h2)
            rowA[y] = h1
            rowB[y] = h2
        }
        var a: UInt64 = 0, b: UInt64 = 0
        for y in 0..<height {
            a = splitmix64(a ^ rowA[y])
            b = splitmix64(b ^ rowB[y])
        }
        return FrameFingerprint(a: a, b: b)
    }

    enum ConvertError: Error { case shape, lock, memory, scale }
}

/// Names the content of one converted frame (see `FrameConvert.fingerprint`).
struct FrameFingerprint: Hashable, Sendable {
    let a: UInt64
    let b: UInt64
}
