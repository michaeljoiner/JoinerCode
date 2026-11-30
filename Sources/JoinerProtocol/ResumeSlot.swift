import Foundation

/// One value handed from whoever produces it to one waiter, safe from any executor. An actor makes
/// the slot and files it (in a queue, a table) before it suspends, then awaits `wait()`.
///
/// The pattern it replaces, storing the continuation in actor state from inside
/// `withCheckedContinuation`'s body, aborted joinerd under Swift 6.2: that body can run off the
/// actor's executor, and the runtime's isolation check kills the whole process.
public final class ResumeSlot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Value, Never>?
    private var result: Value?
    private var resolved = false

    public init() {}

    /// Hands over the value. The first call wins; later ones do nothing.
    public func resolve(_ value: Value) {
        lock.lock()
        guard !resolved else { lock.unlock(); return }
        resolved = true
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: value)
        } else {
            result = value
            lock.unlock()
        }
    }

    /// Waits for `resolve` (returns at once when it already happened).
    public func wait() async -> Value {
        await withCheckedContinuation { (c: CheckedContinuation<Value, Never>) in
            lock.lock()
            if resolved, let r = result {
                result = nil
                lock.unlock()
                c.resume(returning: r)
                return
            }
            waiter = c
            lock.unlock()
        }
    }
}
