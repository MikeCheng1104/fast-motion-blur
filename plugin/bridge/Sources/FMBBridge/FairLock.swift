import Foundation

/// A mutual-exclusion lock that hands over in the order the threads asked (NSLock does not: a thread that
/// just let go can take it again at once, and with 40 render threads queueing for one engine a thread can
/// then wait many times longer than its turn, past the lock limit, and its frame goes out unblurred).
///
/// - `lock(before:)` waits until `deadline` at most (false: not obtained, and the thread is out of the queue).
/// - `tryLock()` never waits and never jumps the queue.
/// - `unlock()` gives the lock to the thread that has waited longest.
final class FairLock: @unchecked Sendable {
    private final class Waiter { var granted = false }

    private let condition = NSCondition()
    private var held = false
    private var queue: [Waiter] = []

    func lock() { _ = lock(before: .distantFuture) }

    func tryLock() -> Bool {
        condition.lock(); defer { condition.unlock() }
        if !held && queue.isEmpty { held = true; return true }
        return false
    }

    func lock(before deadline: Date) -> Bool {
        condition.lock(); defer { condition.unlock() }
        if !held && queue.isEmpty { held = true; return true }
        let me = Waiter()
        queue.append(me)
        while !me.granted {
            if !condition.wait(until: deadline) {
                // Granted between the wake-up and now: it is ours.
                if me.granted { return true }
                queue.removeAll { $0 === me }
                return false
            }
        }
        return true
    }

    /// Hands the lock to the first waiter (it stays held) or frees it.
    func unlock() {
        condition.lock(); defer { condition.unlock() }
        if queue.isEmpty {
            held = false
        } else {
            queue.removeFirst().granted = true
            condition.broadcast()
        }
    }

    var waiting: Int { condition.lock(); defer { condition.unlock() }; return queue.count }
}
