import ApplicationServices
import Foundation

/// Waits on an app's accessibility notifications instead of polling: the condition is checked once up
/// front and then again only after the app reports a change (coalesced over `settle`), until it holds or
/// the timeout passes. Runs on a thread of its own with its own run loop, which AXObserver needs.
final class CUWatcher: @unchecked Sendable {
    static let notifications: [String] = [
        kAXValueChangedNotification, kAXTitleChangedNotification, kAXUIElementDestroyedNotification,
        kAXCreatedNotification, kAXFocusedUIElementChangedNotification, kAXWindowCreatedNotification,
        kAXFocusedWindowChangedNotification, kAXSelectedTextChangedNotification, kAXSelectedChildrenChangedNotification,
        kAXMenuOpenedNotification, kAXSheetCreatedNotification, kAXLayoutChangedNotification,
    ]

    private let lock = NSLock()
    private var dirty = false
    private var runLoop: CFRunLoop?

    /// Called from the observer callback on the watcher's own thread.
    fileprivate func changed() {
        lock.lock(); dirty = true; let rl = runLoop; lock.unlock()
        if let rl { CFRunLoopStop(rl) }
    }

    private func takeDirty() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let d = dirty; dirty = false; return d
    }

    /// Runs `check` (on the watcher thread) until it returns true or `timeout` passes. `onlyAfterChange`
    /// skips the first check and returns at the first change: the settle wait after an action.
    static func wait(pid: pid_t, timeout: TimeInterval, settle: TimeInterval = 0.15, onlyAfterChange: Bool = false,
                     check: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let watcher = CUWatcher()
            let thread = Thread {
                cont.resume(returning: watcher.run(pid: pid, timeout: timeout, settle: settle, onlyAfterChange: onlyAfterChange, check: check))
            }
            thread.name = "joinerd.cu-watch"
            thread.start()
        }
    }

    private func run(pid: pid_t, timeout: TimeInterval, settle: TimeInterval, onlyAfterChange: Bool,
                     check: () -> Bool) -> Bool {
        if !onlyAfterChange, check() { return true }
        let deadline = Date().addingTimeInterval(timeout)
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<CUWatcher>.fromOpaque(refcon).takeUnretainedValue().changed()
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else {
            return onlyAfterChange ? false : check()
        }
        let app = CUAX.app(pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in Self.notifications { AXObserverAddNotification(observer, app, n as CFString, me) }
        let rl = CFRunLoopGetCurrent()
        lock.lock(); runLoop = rl; lock.unlock()
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(rl, source, .defaultMode)
        defer {
            CFRunLoopRemoveSource(rl, source, .defaultMode)
            for n in Self.notifications { AXObserverRemoveNotification(observer, app, n as CFString) }
        }
        while true {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return false }
            CFRunLoopRunInMode(.defaultMode, left, false)
            guard takeDirty() else { continue }
            // Let a burst of changes finish before looking.
            CFRunLoopRunInMode(.defaultMode, min(settle, max(0, deadline.timeIntervalSinceNow)), false)
            _ = takeDirty()
            if onlyAfterChange || check() { return true }
        }
    }
}
