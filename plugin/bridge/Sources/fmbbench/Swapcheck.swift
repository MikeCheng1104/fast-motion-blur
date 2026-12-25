import Accelerate
import BlurEngine
import CoreVideo
import Foundation

// fmbbench swapcheck: is swap(flow(a to b)) byte-equal to flow(b to a) on real frames?
// (The test that decides whether neighbouring frames may share one flow pair.)

/// The bench's 8-bit frame as an engine picture (64RGBAHalf), converted the way the bridge converts 8-bit input.
func halfPicture(_ frames: DecodedFrames, _ index: Int) throws -> CVPixelBuffer {
    let w = frames.width, h = frames.height
    let buf = try PixelBuffers.make(width: w, height: h)
    CVPixelBufferLockBaseAddress(buf, [])
    defer { CVPixelBufferUnlockBaseAddress(buf, []) }
    guard let base = CVPixelBufferGetBaseAddress(buf) else { throw BenchError.msg("picture not mapped") }
    let pitch = CVPixelBufferGetBytesPerRow(buf)
    let src = frames.storageBase(index)
    let perm: [UInt8] = [2, 1, 0, 3]
    for y in 0..<h {
        let s = src + (h - 1 - y) * w * 4   // picture row y
        let d = base + y * pitch
        var sBuf = vImage_Buffer(data: s, height: 1, width: vImagePixelCount(w * 4), rowBytes: w * 4)
        var dBuf = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(w * 4), rowBytes: w * 8)
        _ = vImageConvert_Planar8toPlanar16F(&sBuf, &dBuf, vImage_Flags(kvImageDoNotTile))
        var d4 = vImage_Buffer(data: d, height: 1, width: vImagePixelCount(w), rowBytes: w * 8)
        _ = vImagePermuteChannels_ARGB16U(&d4, &d4, perm, vImage_Flags(kvImageDoNotTile))
    }
    return buf
}

/// True when the used part of both flow buffers is byte-equal: width * 4 bytes of each of the rows (padding ignored).
func flowBytesEqual(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
    let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
    guard w == CVPixelBufferGetWidth(b), h == CVPixelBufferGetHeight(b) else { return false }
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(b, .readOnly); CVPixelBufferUnlockBaseAddress(a, .readOnly) }
    guard let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b) else { return false }
    let sa = CVPixelBufferGetBytesPerRow(a), sb = CVPixelBufferGetBytesPerRow(b)
    for y in 0..<h where memcmp(pa + y * sa, pb + y * sb, w * 4) != 0 { return false }
    return true
}

func pairBytesEqual(_ x: FlowPair, _ y: FlowPair) -> Bool {
    x.scaleX == y.scaleX && x.scaleY == y.scaleY && flowBytesEqual(x.forward, y.forward) && flowBytesEqual(x.backward, y.backward)
}

/// distance 0: flow(i to i) forward == backward. Otherwise p = flow(i to i+d), q = flow(i+d to i):
/// q.forward == p.backward and q.backward == p.forward. Control: p computed twice.
/// With `sync` the flows come from `SharedBlurEngine.flowSync` (the call the bridge makes) instead of the async estimator.
func runSwapcheck(frames: DecodedFrames, distance d: Int, sync: Bool = false) async -> Bool {
    do {
        let estimator = try FlowEstimator(width: frames.width, height: frames.height, quality: .normal)
        let engine = sync ? try SharedBlurEngine(width: frames.width, height: frames.height) : nil
        func flow(_ a: CVPixelBuffer, _ b: CVPixelBuffer) async throws -> FlowPair {
            if let engine { return try engine.flowSync(from: a, to: b, timeout: 30) }
            return try await estimator.flow(from: a, to: b, sequential: false)
        }
        var pairs = 0, identical = 0, control = 0, negDiffers = 0
        var firstBad: Int?
        let n = frames.count
        for i in 0..<n where i + d < n {
            let a = try halfPicture(frames, i)
            let b = d == 0 ? a : try halfPicture(frames, i + d)
            let p = try await flow(a, b)
            let p2 = try await flow(a, b)
            pairs += 1
            if pairBytesEqual(p, p2) { control += 1 }
            if !flowBytesEqual(p.forward, p.backward) { negDiffers += 1 }
            let same: Bool
            if d == 0 {
                same = p.scaleX == p.scaleX && flowBytesEqual(p.forward, p.backward)
            } else {
                let q = try await flow(b, a)
                same = q.scaleX == p.scaleX && q.scaleY == p.scaleY
                    && flowBytesEqual(q.forward, p.backward) && flowBytesEqual(q.backward, p.forward)
            }
            if same { identical += 1 } else if firstBad == nil { firstBad = i }
        }
        say("swapcheck: \(sync ? "sync " : "")distance=\(d) pairs=\(pairs) identical=\(identical) control_identical=\(control) forward_vs_backward_differ=\(negDiffers)"
            + (firstBad.map { " first_different_frame=\($0)" } ?? ""))
        return identical == pairs && control == pairs
    } catch {
        say("swapcheck: error \(error)")
        return false
    }
}
