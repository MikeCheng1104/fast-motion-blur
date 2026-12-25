import BlurEngine
import CoreVideo
import Foundation

/// Names one motion analysis by the content of the two converted frames it was made from (and their size),
/// never by an instance id, a clip time, a host pointer or a buffer address: a changed picture is always a miss.
struct FlowKey: Hashable, Sendable {
    let earlier: FrameFingerprint
    let later: FrameFingerprint
    let width: Int
    let height: Int
}

/// A small least-recently-used store of flow pairs. Not thread-safe: used only under `EngineEntry.lock`.
/// The pairs are computed from the earlier frame to the later one (see `Registry`); the flow towards the
/// previous frame is the swapped pair.
final class FlowCache {
    static let capacity = 64

    private let limit: Int
    private var pairs: [FlowKey: FlowPair] = [:]
    private var order: [FlowKey] = []        // least recently used first
    private var storedBytes = 0

    init(capacity: Int = FlowCache.capacity) { limit = max(capacity, 0) }

    var count: Int { pairs.count }

    /// Sum of CVPixelBufferGetDataSize of both buffers of each pair.
    var bytes: Int { storedBytes }

    /// A hit moves the key to most recently used.
    func get(_ key: FlowKey) -> FlowPair? {
        guard let pair = pairs[key] else { return nil }
        if let i = order.lastIndex(of: key) { order.remove(at: i) }
        order.append(key)
        return pair
    }

    /// Evicts the least recently used pairs beyond the capacity.
    func put(_ key: FlowKey, _ pair: FlowPair) {
        guard limit > 0 else { return }
        if let old = pairs[key] {
            storedBytes -= Self.size(of: old)
            if let i = order.lastIndex(of: key) { order.remove(at: i) }
        }
        pairs[key] = pair
        order.append(key)
        storedBytes += Self.size(of: pair)
        while order.count > limit {
            let victim = order.removeFirst()
            if let gone = pairs.removeValue(forKey: victim) { storedBytes -= Self.size(of: gone) }
        }
    }

    func removeAll() {
        pairs.removeAll()
        order.removeAll()
        storedBytes = 0
    }

    private static func size(of pair: FlowPair) -> Int {
        CVPixelBufferGetDataSize(pair.forward) + CVPixelBufferGetDataSize(pair.backward)
    }
}

/// A switch that one thread sets and others read. Once on, it never goes off again.
final class OneWaySwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func turnOn() { lock.lock(); on = true; lock.unlock() }
}
