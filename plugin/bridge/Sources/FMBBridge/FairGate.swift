import Foundation

/// A counting gate that lets in at most `slots` threads at a time and hands the slots over in the order the
/// threads asked (first come, first served), like `FairLock` does for one holder. A thread that waits gives up
/// at its deadline and is then out of the queue.
final class FairGate: @unchecked Sendable {
    private final class Waiter { var granted = false }

    private let condition = NSCondition()
    private let slots: Int
    private var held = 0
    private var queue: [Waiter] = []

    init(slots: Int) { self.slots = max(slots, 1) }

    /// Takes a slot, waiting until `deadline` at most. false: no slot was taken and the thread is out of the queue.
    func enter(before deadline: Date) -> Bool {
        condition.lock(); defer { condition.unlock() }
        if held < slots && queue.isEmpty { held += 1; return true }
        let me = Waiter()
        queue.append(me)
        while !me.granted {
            if !condition.wait(until: deadline) {
                // Granted between the wake-up and now: the slot is ours.
                if me.granted { return true }
                queue.removeAll { $0 === me }
                return false
            }
        }
        return true
    }

    /// Gives a slot back: to the thread that has waited longest, or to nobody (then the gate has room again).
    /// Does nothing when no slot is held.
    func leave() {
        condition.lock(); defer { condition.unlock() }
        if !queue.isEmpty {
            queue.removeFirst().granted = true   // the slot stays held, now by that thread
            condition.broadcast()
        } else if held > 0 {
            held -= 1
        }
    }

    var holders: Int { condition.lock(); defer { condition.unlock() }; return held }
    var waiting: Int { condition.lock(); defer { condition.unlock() }; return queue.count }
}
