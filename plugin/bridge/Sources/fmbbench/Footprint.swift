import Darwin
import Foundation

/// Physical footprint of this process in bytes (what Activity Monitor calls "Memory").
func currentFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}

/// Samples `phys_footprint` every 10 ms on its own thread until `stop()`.
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var stopping = false
    private var peakBytes: UInt64 = 0
    private let done = DispatchSemaphore(value: 0)
    private(set) var baselineBytes: UInt64 = 0

    func start() {
        baselineBytes = currentFootprint()
        peakBytes = baselineBytes
        let t = Thread { [self] in
            while true {
                lock.lock()
                let s = stopping
                let f = currentFootprint()
                if f > peakBytes { peakBytes = f }
                lock.unlock()
                if s { break }
                usleep(10_000)
            }
            done.signal()
        }
        t.start()
    }

    /// Stops the sampler thread (waits until it has ended) and returns (baseline_mb, bridge_peak_mb).
    func stop() -> (baselineMB: Double, bridgePeakMB: Double) {
        lock.lock(); stopping = true; lock.unlock()
        done.wait()
        let mb = 1024.0 * 1024.0
        return (Double(baselineBytes) / mb, Double(peakBytes &- baselineBytes) / mb)
    }
}
