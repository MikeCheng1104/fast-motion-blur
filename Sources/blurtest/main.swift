import BlurEngine
import Foundation

let usage = """
usage: blurtest <input> <output.mov> [--mode apple|smear] [--amount 1.5] [--samples 16] \
[--apple-strength 100] [--quality normal|quality]
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func parseArguments(_ args: [String]) -> (input: URL, output: URL, settings: BlurSettings) {
    var positional: [String] = []
    var settings = BlurSettings()
    var i = 0
    func value(for flag: String) -> String {
        i += 1
        guard i < args.count else { fail("missing value for \(flag)\n\(usage)") }
        return args[i]
    }
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--mode":
            let v = value(for: arg)
            guard let mode = BlurMode(rawValue: v) else { fail("--mode must be apple or smear") }
            settings.mode = mode
        case "--amount":
            guard let v = Double(value(for: arg)) else { fail("--amount must be a number") }
            settings.blurAmount = v
        case "--samples":
            guard let v = Int(value(for: arg)) else { fail("--samples must be an integer") }
            settings.samples = v
        case "--apple-strength":
            guard let v = Int(value(for: arg)) else { fail("--apple-strength must be an integer") }
            settings.appleStrength = v
        case "--quality":
            switch value(for: arg) {
            case "normal": settings.quality = .normal
            case "quality": settings.quality = .quality
            default: fail("--quality must be normal or quality")
            }
        default:
            if arg.hasPrefix("--") { fail("unknown option \(arg)\n\(usage)") }
            positional.append(arg)
        }
        i += 1
    }
    guard positional.count == 2 else { fail(usage) }
    return (URL(fileURLWithPath: positional[0]), URL(fileURLWithPath: positional[1]), settings)
}

let options = parseArguments(Array(CommandLine.arguments.dropFirst()))
do {
    let result = try await runPipeline(input: options.input, output: options.output, settings: options.settings)
    let totalSeconds = result.avgMs * Double(result.frames) / 1000
    print(String(format: "frames=%d avg_ms_per_frame=%.1f total_s=%.1f", result.frames, result.avgMs, totalSeconds))
} catch {
    fail("blurtest: \(error)")
}
