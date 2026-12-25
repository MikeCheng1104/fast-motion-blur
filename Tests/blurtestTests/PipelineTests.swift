import AVFoundation
import CoreVideo
import XCTest
import BlurEngine
@testable import blurtest

final class PipelineTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        // Space and Chinese characters on purpose: paths with both must work.
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("测试 clip")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    private let rec709 = ColourTags(primaries: AVVideoColorPrimaries_ITU_R_709_2,
                                    transfer: AVVideoTransferFunction_ITU_R_709_2,
                                    matrix: AVVideoYCbCrMatrix_ITU_R_709_2)

    /// Writes a clip of flat-colour frames at the given timestamps (in 1/timescale seconds).
    private func makeClip(named name: String, width: Int, height: Int, timescale: CMTimeScale,
                          ticks: [Int64], colour: SIMD4<Float>, tags: ColourTags? = nil) async throws -> URL {
        let url = dir.appendingPathComponent(name)
        let writer = try MovieWriter(url: url, width: width, height: height, timeScale: timescale, colourTags: tags)
        for t in ticks {
            let frame = try PixelBuffers.make(width: width, height: height)
            PixelBuffers.fill(frame, colour)
            try await writer.append(frame, pts: CMTime(value: t, timescale: timescale))
        }
        try await writer.finish()
        return url
    }

    private func readAll(_ url: URL) async throws -> (frames: [(buffer: CVPixelBuffer, pts: CMTime)], reader: MovieReader) {
        let reader = try await MovieReader(url: url)
        var frames: [(buffer: CVPixelBuffer, pts: CMTime)] = []
        while let f = try reader.next() { frames.append(f) }
        return (frames, reader)
    }

    func testFrameCountSizeAndTimestampsPreserved() async throws {
        let ticks = (0..<12).map { Int64($0) }
        let input = try await makeClip(named: "in.mov", width: 2560, height: 1440, timescale: 120,
                                       ticks: ticks, colour: SIMD4(0.3, 0.3, 0.3, 1))
        let output = dir.appendingPathComponent("out.mov")
        var settings = BlurSettings()
        settings.mode = .smear
        let result = try await runPipeline(input: input, output: output, settings: settings)
        XCTAssertEqual(result.frames, 12)
        let (frames, _) = try await readAll(output)
        XCTAssertEqual(frames.count, 12)
        XCTAssertEqual(CVPixelBufferGetWidth(frames[0].buffer), 2560)
        XCTAssertEqual(CVPixelBufferGetHeight(frames[0].buffer), 1440)
        XCTAssertEqual(frames.map { $0.pts.seconds }, ticks.map { Double($0) / 120 })
    }

    func testVariableFrameRateTimestampsPreserved() async throws {
        let ticks: [Int64] = [0, 2, 4, 7, 9, 12]
        let input = try await makeClip(named: "vfr.mov", width: 2560, height: 1440, timescale: 240,
                                       ticks: ticks, colour: SIMD4(0.3, 0.3, 0.3, 1))
        let output = dir.appendingPathComponent("vfr-out.mov")
        _ = try await runPipeline(input: input, output: output, settings: BlurSettings())
        let (frames, _) = try await readAll(output)
        XCTAssertEqual(frames.map { $0.pts.seconds }, ticks.map { Double($0) / 240 })
    }

    func testSingleFrameClip() async throws {
        let input = try await makeClip(named: "one.mov", width: 2560, height: 1440, timescale: 120,
                                       ticks: [0], colour: SIMD4(0.3, 0.3, 0.3, 1))
        let output = dir.appendingPathComponent("one-out.mov")
        let result = try await runPipeline(input: input, output: output, settings: BlurSettings())
        XCTAssertEqual(result.frames, 1)
        let (frames, _) = try await readAll(output)
        XCTAssertEqual(frames.count, 1)
    }

    func testColourTagsCopied() async throws {
        let input = try await makeClip(named: "tagged.mov", width: 2560, height: 1440, timescale: 120,
                                       ticks: [0, 1, 2], colour: SIMD4(0.3, 0.3, 0.3, 1), tags: rec709)
        let output = dir.appendingPathComponent("tagged-out.mov")
        _ = try await runPipeline(input: input, output: output, settings: BlurSettings())
        let asset = AVURLAsset(url: output)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let desc = try await track.load(.formatDescriptions)[0]
        let ext = CMFormatDescriptionGetExtensions(desc) as? [String: Any] ?? [:]
        XCTAssertEqual(ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String, rec709.primaries)
        XCTAssertEqual(ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String, rec709.transfer)
        XCTAssertEqual(ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String, rec709.matrix)
    }

    func testFlatColourSurvivesRoundTrip() async throws {
        let colour = SIMD4<Float>(0.2, 0.5, 0.8, 1)
        let input = try await makeClip(named: "flat.mov", width: 2560, height: 1440, timescale: 120,
                                       ticks: [0, 1, 2, 3], colour: colour, tags: rec709)
        let output = dir.appendingPathComponent("flat-out.mov")
        var settings = BlurSettings()
        settings.mode = .smear
        _ = try await runPipeline(input: input, output: output, settings: settings)
        let (frames, _) = try await readAll(output)
        let p = PixelBuffers.read(frames[1].buffer, x: 1280, y: 720)
        XCTAssertEqual(p.x, colour.x, accuracy: 0.02)
        XCTAssertEqual(p.y, colour.y, accuracy: 0.02)
        XCTAssertEqual(p.z, colour.z, accuracy: 0.02)
    }

    func testRefusesToWriteIntoFootage() async throws {
        let input = try await makeClip(named: "src.mov", width: 2560, height: 1440, timescale: 120,
                                       ticks: [0, 1], colour: SIMD4(0.3, 0.3, 0.3, 1))
        let footage = dir.appendingPathComponent("footage")
        try FileManager.default.createDirectory(at: footage, withIntermediateDirectories: true)
        let output = footage.appendingPathComponent("x.mov")
        do {
            _ = try await runPipeline(input: input, output: output, settings: BlurSettings())
            XCTFail("expected a throw")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testMissingInputFails() async throws {
        let output = dir.appendingPathComponent("never.mov")
        do {
            _ = try await runPipeline(input: dir.appendingPathComponent("nope.mov"), output: output,
                                      settings: BlurSettings())
            XCTFail("expected a throw")
        } catch {}
    }

    /// A textured pan with uneven steps (20, 20, 60, 60, 20 px) written to a clip and run through the
    /// whole pipeline (3-frame window, sequential after the first frame). Flat-colour clips cannot
    /// tell a wrong neighbour or a wrong flow pairing from a right one; this can: every output frame
    /// must match what the engine gives for that frame with independent (random-mode) calls.
    func testMovingClipMatchesIndependentEngineCalls() async throws {
        let w = 2560, h = 1440
        let shifts = [0, 20, 40, 100, 160, 180]
        func pan(_ shift: Int) throws -> CVPixelBuffer {
            let b = try PixelBuffers.make(width: w, height: h)
            CVPixelBufferLockBaseAddress(b, [])
            defer { CVPixelBufferUnlockBaseAddress(b, []) }
            let base = CVPixelBufferGetBaseAddress(b)!
            for y in 0..<h {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to: Float16.self)
                let cy = y / 8
                for x in 0..<w {
                    let cx = (x - shift + 8000) / 8 - 1000
                    var hash = UInt32(truncatingIfNeeded: cx) &* 374_761_393 &+ UInt32(truncatingIfNeeded: cy) &* 668_265_263
                    hash = (hash ^ (hash >> 13)) &* 1_274_126_177
                    hash ^= hash >> 16
                    let v = Float16(0.2 + 0.6 * Float(hash % 1000) / 1000)
                    let p = row + x * 4
                    p[0] = v; p[1] = v; p[2] = v; p[3] = 1
                }
            }
            return b
        }
        let url = dir.appendingPathComponent("pan.mov")
        let writer = try MovieWriter(url: url, width: w, height: h, timeScale: 120, colourTags: nil)
        for (i, shift) in shifts.enumerated() {
            try await writer.append(try pan(shift), pts: CMTime(value: Int64(i), timescale: 120))
        }
        try await writer.finish()
        let output = dir.appendingPathComponent("pan-out.mov")
        var settings = BlurSettings()
        settings.mode = .smear
        _ = try await runPipeline(input: url, output: output, settings: settings)

        let (input, _) = try await readAll(url)
        let (blurred, _) = try await readAll(output)
        XCTAssertEqual(blurred.count, shifts.count)
        for i in 0..<shifts.count {
            let reference = try await BlurEngine(width: w, height: h, settings: settings).process(
                previous: i > 0 ? input[i - 1].buffer : nil, current: input[i].buffer,
                next: i + 1 < shifts.count ? input[i + 1].buffer : nil, sequential: false)
            var sum: Float = 0, n: Float = 0
            for y in stride(from: 0, to: h, by: 5) {
                for x in stride(from: 0, to: w, by: 5) {
                    sum += abs(PixelBuffers.read(blurred[i].buffer, x: x, y: y).x - PixelBuffers.read(reference, x: x, y: y).x)
                    n += 1
                }
            }
            XCTAssertLessThan(sum / n, 0.02, "frame \(i)")
        }
    }
}
