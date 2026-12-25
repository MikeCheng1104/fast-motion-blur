import CFMB
import Foundation

// One `fmb_timing` record per thread: the record of that thread's last `fmb_blur` call. A pthread key holds a
// heap block that the key's destructor frees when the thread ends, so nothing is shared between threads and
// nothing needs a lock. For log=1 and the bench only.
//
// The admission wait comes before the blur call: `fmb_admit` leaves it in `pendingAdmitMs` (always, 0 when no slot
// was taken), and the next `reset` moves it into the new record and clears it, so a call that was not preceded
// by an admission reports 0, never the wait of an earlier call.

enum StepTiming {
    private struct Record {
        var timing: fmb_timing
        var pendingAdmitMs: Double
    }

    // nil if pthread_key_create failed: an unset key reads as key 0, which on Darwin is the thread's own pthread_t.
    private static let key: pthread_key_t? = {
        var k = pthread_key_t()
        let status = pthread_key_create(&k) { block in
            block.assumingMemoryBound(to: Record.self).deallocate()
        }
        return status == 0 ? k : nil
    }()

    private static func zero() -> fmb_timing {
        fmb_timing(admitWaitMs: 0, lockWaitMs: 0, lockHeldMs: 0, convertInMs: 0, flowPrevMs: 0, flowNextMs: 0,
                   smearMs: 0, convertOutMs: 0, totalMs: 0, flowsComputed: 0, flowsReused: 0, samePicture: 0)
    }

    /// This thread's record, made on first use. nil only if the system refuses memory or a key slot.
    private static func block(create: Bool) -> UnsafeMutablePointer<Record>? {
        guard let key else { return nil }
        if let raw = pthread_getspecific(key) { return raw.assumingMemoryBound(to: Record.self) }
        guard create else { return nil }
        let p = UnsafeMutablePointer<Record>.allocate(capacity: 1)
        p.initialize(to: Record(timing: zero(), pendingAdmitMs: 0))
        guard pthread_setspecific(key, p) == 0 else { p.deallocate(); return nil }
        return p
    }

    /// Starts a new record for this thread's call. It takes over the admission wait noted by `fmb_admit` since the
    /// last call (and clears it).
    static func reset() {
        guard let p = block(create: true) else { return }
        var fresh = zero()
        fresh.admitWaitMs = p.pointee.pendingAdmitMs
        p.pointee = Record(timing: fresh, pendingAdmitMs: 0)
    }

    /// Notes how long this thread waited for its admission slot (0 when it took none); set by every `fmb_admit`.
    static func noteAdmitWait(_ ms: Double) {
        guard let p = block(create: true) else { return }
        p.pointee.pendingAdmitMs = ms
    }

    static func update(_ change: (inout fmb_timing) -> Void) {
        guard let p = block(create: true) else { return }
        change(&p.pointee.timing)
    }

    /// The record of this thread's last call; all zero if it made none.
    static func current() -> fmb_timing {
        block(create: false)?.pointee.timing ?? zero()
    }
}

/// Milliseconds between two `DispatchTime.now().uptimeNanoseconds` readings.
@inline(__always)
func elapsedMs(from start: UInt64, to end: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double {
    end >= start ? Double(end - start) / 1_000_000 : 0
}
