import BlurEngine
import CFMB
import Foundation

// C entry points of the bridge (see include/fmb_bridge.h). Nothing here may trap, throw or wait beyond the
// limits of the registry; the body of every function runs inside an autorelease pool.

enum Bridge {
    static func makeRegistry(config: Registry.Config = Registry.Config()) -> Registry {
        Registry(config: config) { width, height in try SharedBlurEngine(width: width, height: height) }
    }
    /// Replaced only by tests, before any thread uses it (a slow debug build or a loaded machine needs a
    /// longer lock limit than the real one).
    nonisolated(unsafe) static var registry = makeRegistry()
    static let speed = SpeedHistory()
}

@_cdecl("fmb_bridge_version")
public func fmbBridgeVersion() -> Int32 { 6 }

@_cdecl("fmb_blur")
public func fmbBlur(_ current: UnsafePointer<fmb_image>?, _ prev: UnsafePointer<fmb_image>?,
                    _ next: UnsafePointer<fmb_image>?, _ amount: Float, _ out: UnsafePointer<fmb_image>?,
                    _ onMainThread: Int32) -> Int32 {
    autoreleasepool {
        let started = DispatchTime.now().uptimeNanoseconds
        StepTiming.reset()
        let status = fmbBlurBody(current, prev, next, amount, out, onMainThread)
        StepTiming.update { $0.totalMs = elapsedMs(from: started) }
        return status
    }
}

private func fmbBlurBody(_ current: UnsafePointer<fmb_image>?, _ prev: UnsafePointer<fmb_image>?,
                         _ next: UnsafePointer<fmb_image>?, _ amount: Float, _ out: UnsafePointer<fmb_image>?,
                         _ onMainThread: Int32) -> Int32 {
    guard let cur = HostImage.make(current), let dst = HostImage.make(out) else {
        Bridge.registry.noteArgsError()
        return FMB_ERR_ARGS.rawValue
    }
    var p: HostImage?, n: HostImage?
    if prev != nil { p = HostImage.make(prev); if p == nil { Bridge.registry.noteArgsError(); return FMB_ERR_ARGS.rawValue } }
    if next != nil { n = HostImage.make(next); if n == nil { Bridge.registry.noteArgsError(); return FMB_ERR_ARGS.rawValue } }
    // A neighbour larger than the engine side limit would be resized through a huge scratch buffer: absent.
    if let q = p, q.width > Registry.maxEngineSide || q.height > Registry.maxEngineSide { p = nil }
    if let q = n, q.width > Registry.maxEngineSide || q.height > Registry.maxEngineSide { n = nil }
    return Bridge.registry.blur(current: cur, prev: p, next: n, amount: amount, out: dst,
                                onMainThread: onMainThread != 0)
}

/// Flow pairs kept for the engine of one frame size, and their bytes (for the bench; not a C entry point).
public func fmbFlowCacheStats(width: Int, height: Int) -> (pairs: Int, bytes: Int) {
    Bridge.registry.flowCacheStats(width: width, height: height)
}

@_cdecl("fmb_admit")
public func fmbAdmit(_ width: Int32, _ height: Int32, _ onMainThread: Int32, _ ticket: UnsafeMutablePointer<UInt64>?) -> Int32 {
    autoreleasepool {
        guard let ticket else { return FMB_ERR_ARGS.rawValue }
        ticket.pointee = 0
        let r = Bridge.registry.admit(width: Int(width), height: Int(height), onMainThread: onMainThread != 0)
        ticket.pointee = r.ticket
        return r.status
    }
}

@_cdecl("fmb_leave")
public func fmbLeave(_ ticket: UInt64) {
    autoreleasepool { Bridge.registry.leave(ticket: ticket) }
}

@_cdecl("fmb_last_timing")
public func fmbLastTiming(_ out: UnsafeMutablePointer<fmb_timing>?) {
    autoreleasepool {
        guard let out else { return }
        out.pointee = StepTiming.current()
    }
}

@_cdecl("fmb_note_time")
public func fmbNoteTime(_ instance: UInt64, _ clipTime: Int64, _ clipTimeStep: Int64) -> Double {
    autoreleasepool {
        Bridge.speed.note(instance: instance, clipTime: clipTime, clipTimeStep: clipTimeStep)
    }
}

@_cdecl("fmb_passed_through")
public func fmbPassedThrough() -> UInt64 {
    autoreleasepool { Bridge.registry.passedThrough }
}

@_cdecl("fmb_admitted_without_slot")
public func fmbAdmittedWithoutSlot() -> UInt64 {
    autoreleasepool { Bridge.registry.admittedWithoutSlot }
}

@_cdecl("fmb_admission_slots")
public func fmbAdmissionSlots() -> Int32 {
    autoreleasepool { Int32(clamping: Bridge.registry.config.admissionSlots) }
}

@_cdecl("fmb_physical_memory_bytes")
public func fmbPhysicalMemoryBytes() -> UInt64 {
    autoreleasepool { ProcessInfo.processInfo.physicalMemory }
}

@_cdecl("fmb_same_picture_counts")
public func fmbSamePictureCounts(_ prev: UnsafeMutablePointer<UInt64>?, _ next: UnsafeMutablePointer<UInt64>?,
                                 _ both: UnsafeMutablePointer<UInt64>?) {
    autoreleasepool {
        let c = Bridge.registry.samePictureCounts
        prev?.pointee = c.prev
        next?.pointee = c.next
        both?.pointee = c.both
    }
}

@_cdecl("fmb_shutdown")
public func fmbShutdown() {
    autoreleasepool { Bridge.registry.shutdown() }
}
