import Foundation

// fmbbench: test tool. Golden hashes and speed runs of fmb_blur outside Premiere. Not part of the plugin.

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: fmbbench golden <clip.mov> <dir> [--frames 160] [--amount 1.5]
           fmbbench verify <clip.mov> <dir> [--frames 160] [--amount 1.5]
           fmbbench time <clip.mov> --threads <n> [--frames 160] [--rounds 3] [--amount 1.5]
           fmbbench swapcheck <clip.mov> [--frames 160] [--distance 0|1|2|3|8] [--sync]

    """.utf8))
    exit(64)
}

func say(_ s: String) { print(s); fflush(stdout) }

var args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2, ["golden", "verify", "time", "swapcheck"].contains(args[0]) else { usage() }
let command = args.removeFirst()
let clipPath = args.removeFirst()
var dir = ""
if command != "time" && command != "swapcheck" {
    guard !args.isEmpty else { usage() }
    dir = args.removeFirst()
}
var frameLimit = 160
var amount: Float = 1.5
var threadCount = 0
var rounds = 3
var distance = 1
var syncFlows = false
while !args.isEmpty {
    let a = args.removeFirst()
    if a == "--sync" && command == "swapcheck" { syncFlows = true; continue }
    guard !args.isEmpty else { usage() }
    let v = args.removeFirst()
    switch a {
    case "--frames": guard let x = Int(v), x >= 2 else { usage() }; frameLimit = x
    case "--amount": guard let x = Float(v) else { usage() }; amount = x
    case "--threads" where command == "time": guard let x = Int(v), (1...256).contains(x) else { usage() }; threadCount = x
    case "--distance" where command == "swapcheck": guard let x = Int(v), (0...16).contains(x) else { usage() }; distance = x
    case "--rounds" where command == "time": guard let x = Int(v), (1...20).contains(x) else { usage() }; rounds = x
    default: usage()
    }
}
if command == "time" && threadCount == 0 { usage() }

func fileText(_ hashes: [String]) -> String {
    hashes.enumerated().map { "\($0.offset) \($0.element)" }.joined(separator: "\n") + "\n"
}

let frames: DecodedFrames
do { frames = try await DecodedFrames.decode(path: clipPath, limit: frameLimit) }
catch { say("fmbbench: \(error)"); exit(1) }
say("decoded \(frames.count) frames \(frames.width)x\(frames.height)")

if command == "swapcheck" {
    exit(await runSwapcheck(frames: frames, distance: distance, sync: syncFlows) ? 0 : 1)
}
if command == "time" {
    exit(runTiming(frames: frames, threads: threadCount, rounds: rounds, amount: amount) ? 0 : 1)
}

let fm = FileManager.default
if command == "verify" {
    // all golden files must exist before the first (long) run
    for spec in allRuns where !fm.fileExists(atPath: "\(dir)/\(spec.name).txt") {
        say("golden file missing: \(dir)/\(spec.name).txt"); exit(1)
    }
} else {
    do { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    catch { say("fmbbench: cannot create \(dir)"); exit(1) }
}

var results: [String: [String]] = [:]
var differences = 0
for spec in allRuns {
    switch performRun(spec, frames: frames, amount: amount) {
    case .failure(.msg(let m)):
        say("\(spec.name): \(m)"); exit(1)
    case .success(let r):
        let fps = Double(frames.count) / r.seconds
        say(String(format: "run %@: %.1f s, %.2f frames/s, baseline_mb %.0f, bridge_peak_mb %.0f",
                   spec.name, r.seconds, fps, r.baselineMB, r.bridgePeakMB))
        results[spec.name] = r.hashes
        if command == "golden" {
            do { try fileText(r.hashes).write(toFile: "\(dir)/\(spec.name).txt", atomically: true, encoding: .utf8) }
            catch { say("fmbbench: cannot write \(spec.name).txt"); exit(1) }
        } else {
            guard let text = try? String(contentsOfFile: "\(dir)/\(spec.name).txt", encoding: .utf8) else {
                say("golden file missing: \(dir)/\(spec.name).txt"); exit(1)
            }
            let lines = text.split(separator: "\n").map(String.init)
            if lines.count != r.hashes.count { say("verify: FAIL \(spec.name) frame count \(lines.count) != \(r.hashes.count)"); differences += 1 }
            for (i, h) in r.hashes.enumerated() where i < lines.count && lines[i] != "\(i) \(h)" {
                say("verify: FAIL \(spec.name) frame \(i)")
                differences += 1
            }
        }
    }
}

if command == "golden" {
    let ref = results["inorder"]
    let agree = all32fNames.allSatisfy { results[$0] == ref }
    say("golden: \(frames.count) frames, 32f runs agree: \(agree ? "yes" : "no")")
    exit(agree ? 0 : 1)
} else {
    say(differences == 0 ? "verify: OK" : "verify: FAIL (\(differences) differences)")
    exit(differences == 0 ? 0 : 1)
}
