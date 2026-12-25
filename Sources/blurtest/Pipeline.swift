import AVFoundation
import BlurEngine
import CoreVideo

/// Reads `input`, blurs every frame with a 3-frame window, writes `output`.
/// The returned average covers engine processing only, not decode or encode.
func runPipeline(input: URL, output: URL, settings: BlurSettings) async throws -> (frames: Int, avgMs: Double) {
    let parent = output.standardizedFileURL.deletingLastPathComponent()
    if parent.pathComponents.contains("footage") || parent.resolvingSymlinksInPath().pathComponents.contains("footage") {
        throw MovieError.outputInFootage(output)
    }
    if FileManager.default.fileExists(atPath: output.path) { throw MovieError.outputExists(output) }

    let reader = try await MovieReader(url: input)
    guard var current = try reader.next() else { throw MovieError.emptyClip }
    var next = try reader.next()
    var previous: CVPixelBuffer?

    let engine = try BlurEngine(width: reader.width, height: reader.height, settings: settings)
    let writer = try MovieWriter(url: output, width: reader.width, height: reader.height,
                                 timeScale: reader.timeScale, colourTags: reader.colourTags)
    var frames = 0
    var engineSeconds = 0.0
    let clock = ContinuousClock()
    while true {
        let start = clock.now
        let blurred = try await engine.process(previous: previous, current: current.buffer,
                                               next: next?.buffer, sequential: frames > 0)
        engineSeconds += (clock.now - start).seconds
        try await writer.append(blurred, pts: current.pts)
        frames += 1
        previous = current.buffer
        guard let following = next else { break }
        current = following
        next = try reader.next()
    }
    try await writer.finish()
    return (frames, engineSeconds * 1000 / Double(frames))
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
