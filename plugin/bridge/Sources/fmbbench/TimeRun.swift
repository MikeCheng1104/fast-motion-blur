import CFMB
import FMBBridge
import Foundation

// fmbbench time: speed of fmb_blur outside Premiere, with the step times of fmb_last_timing.

func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let s = values.sorted()
    let m = s.count / 2
    return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
}

struct TimeSummary {
    let msPerFrame: Double
    let flowsPerFrame: Double
    let steps: [(String, Double)]
    let loadMs: Double
    let peakMB: Double
    let baselineMB: Double

    func line(prefix: String, threads: Int, frames: Int) -> String {
        var parts = ["threads=\(threads)", "frames=\(frames)", String(format: "ms_per_frame=%.1f", msPerFrame),
                     String(format: "flows_per_frame=%.2f", flowsPerFrame)]
        for (name, v) in steps { parts.append(String(format: "%@=%.1f", name, v)) }
        parts.append(String(format: "bridge_peak_mb=%.0f", peakMB))
        parts.append(String(format: "baseline_mb=%.0f", baselineMB))
        parts.append(String(format: "bench_load_ms=%.1f", loadMs))
        return prefix + parts.joined(separator: " ")
    }
}

func summarize(_ records: [fmb_timing], loadMs: [Double], seconds: Double, frames: Int, peakMB: Double,
               baselineMB: Double) -> TimeSummary {
    func med(_ f: (fmb_timing) -> Double) -> Double { median(records.map(f)) }
    let flows = records.reduce(0) { $0 + Int($1.flowsComputed) }
    return TimeSummary(
        msPerFrame: seconds * 1000 / Double(max(frames, 1)),
        flowsPerFrame: Double(flows) / Double(max(frames, 1)),
        steps: [("admit", med { $0.admitWaitMs }), ("lock", med { $0.lockWaitMs }), ("held", med { $0.lockHeldMs }), ("in", med { $0.convertInMs }),
                ("flowP", med { $0.flowPrevMs }), ("flowN", med { $0.flowNextMs }), ("smear", med { $0.smearMs }),
                ("out", med { $0.convertOutMs }), ("total", med { $0.totalMs })],
        loadMs: median(loadMs), peakMB: peakMB, baselineMB: baselineMB)
}

/// `rounds` runs of the whole clip with `threads` threads (1 = in order on one thread), one line each, then the
/// median line. Returns false if a run failed.
func runTiming(frames: DecodedFrames, threads: Int, rounds: Int, amount: Float) -> Bool {
    let spec = RunSpec(name: "time", order: threads <= 1 ? .inOrder : .shared(threads: threads), inputs: .f32,
                       onMainThread: false, distance: 1, nilEnds: false)
    GateWatch.shared.reset()
    var summaries: [TimeSummary] = []
    var allRecords: [fmb_timing] = []
    var allLoad: [Double] = []
    for round in 1...rounds {
        let collector = TimingCollector()
        switch performRun(spec, frames: frames, amount: amount, hash: false, timings: collector) {
        case .failure(.msg(let m)):
            say("time: round \(round) failed: \(m)"); return false
        case .success(let r):
            let s = summarize(collector.records, loadMs: collector.loadMs, seconds: r.seconds, frames: frames.count,
                              peakMB: r.bridgePeakMB, baselineMB: r.baselineMB)
            say(s.line(prefix: "round \(round): ", threads: threads, frames: frames.count))
            summaries.append(s)
            allRecords += collector.records
            allLoad += collector.loadMs
        }
    }
    let wall = median(summaries.map { $0.msPerFrame })
    let all = summarize(allRecords, loadMs: allLoad, seconds: wall * Double(frames.count) / 1000, frames: frames.count,
                        peakMB: summaries.map { $0.peakMB }.max() ?? 0, baselineMB: median(summaries.map { $0.baselineMB }))
    // flows_per_frame over all rounds, not summed over rounds
    let flows = Double(allRecords.reduce(0) { $0 + Int($1.flowsComputed) }) / Double(max(frames.count * rounds, 1))
    let final = TimeSummary(msPerFrame: wall, flowsPerFrame: flows, steps: all.steps, loadMs: all.loadMs,
                            peakMB: all.peakMB, baselineMB: all.baselineMB)
    say(final.line(prefix: "time: ", threads: threads, frames: frames.count))
    say("gate: largest_number_inside=\(GateWatch.shared.largest)")
    let cache = fmbFlowCacheStats(width: frames.width, height: frames.height)
    say("cache: pairs=\(cache.pairs) bytes=\(cache.bytes) bytes_per_pair=\(cache.pairs > 0 ? cache.bytes / cache.pairs : 0)")
    return true
}
