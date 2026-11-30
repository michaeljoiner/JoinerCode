import Foundation

/// Time source for polling logic. Tests inject a fake that advances on `sleep`.
public protocol UIClock: Sendable {
    func now() -> Double
    func sleep(seconds: Double) async throws
}

public struct SystemUIClock: UIClock {
    public init() {}
    public func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    public func sleep(seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9)) }
}

public struct WaitOutcome: Sendable, Equatable {
    public var satisfied: Bool
    public var elapsed: Double
    public var polls: Int
    public var last: UISnapshot
}

public enum UIWaiter {
    /// 250 ms growing by 1.5x up to 1 s, so a screen that changes quickly is noticed quickly and a slow one is not hammered.
    public static func delay(afterPoll n: Int) -> Double { min(1.0, 0.25 * pow(1.5, Double(n))) }

    /// Polls `fetch` until the query is visible (or gone when `gone`), or `timeout` seconds pass.
    /// Always polls at least once and once more at the deadline. Fetch errors count as an empty screen
    /// unless the last poll also failed, in which case the error is thrown.
    public static func wait(query: UIQuery, gone: Bool, timeout: Double, clock: any UIClock,
                            fetch: @Sendable () async throws -> UISnapshot) async throws -> WaitOutcome {
        let start = clock.now()
        var polls = 0
        var last = UISnapshot.empty
        var lastError: Error?
        while true {
            try Task.checkCancellation()
            polls += 1
            do { last = try await fetch(); lastError = nil } catch is CancellationError { throw CancellationError() } catch { lastError = error }
            let elapsed = clock.now() - start
            let present = lastError == nil && last.isVisible(query)
            // A failed fetch proves nothing about absence, so it never satisfies `gone`.
            let ok = gone ? (lastError == nil && !present) : present
            if ok { return WaitOutcome(satisfied: true, elapsed: elapsed, polls: polls, last: last) }
            let remaining = timeout - elapsed
            if remaining <= 0 {
                if let e = lastError { throw e }
                return WaitOutcome(satisfied: false, elapsed: elapsed, polls: polls, last: last)
            }
            try await clock.sleep(seconds: min(delay(afterPoll: polls - 1), remaining))
        }
    }
}

/// Reads and drives the accessibility tree on either platform.
public struct UIDriver: Sendable {
    public let runner: any CommandRunner
    public let clock: any UIClock

    public init(runner: any CommandRunner = ProcessRunner(), clock: any UIClock = SystemUIClock()) {
        self.runner = runner; self.clock = clock
    }

    func fetchOnce(_ platform: DevicePlatform, device: String, interactiveOnly: Bool) async throws -> UISnapshot {
        switch platform {
        case .ios:
            let nodes = try await SimulatorUI(runner: runner).describeUI(device)
            return UITreeBuilder.build(ios: nodes, device: device, interactiveOnly: interactiveOnly)
        case .android:
            let nodes = try await Adb(runner: runner).dumpUI(device)
            return UITreeBuilder.build(android: nodes, device: device, interactiveOnly: interactiveOnly)
        }
    }

    /// One snapshot. An empty tree (or an unreadable one, which uiautomator returns mid-transition) is retried once after 300 ms.
    public func snapshot(_ platform: DevicePlatform, device: String, interactiveOnly: Bool = true) async throws -> UISnapshot {
        var firstError: Error?
        do {
            let s = try await fetchOnce(platform, device: device, interactiveOnly: interactiveOnly)
            if !s.elements.isEmpty { return s }
        } catch AppDevError.toolMissing(let t, let h) { throw AppDevError.toolMissing(tool: t, installHint: h) }
        catch is CancellationError { throw CancellationError() }
        catch { firstError = error }
        try await clock.sleep(seconds: 0.3)
        do { return try await fetchOnce(platform, device: device, interactiveOnly: interactiveOnly) }
        catch { throw firstError ?? error }
    }

    public func waitFor(_ q: UIQuery, gone: Bool, timeout: Double, platform: DevicePlatform, device: String) async throws -> WaitOutcome {
        try await UIWaiter.wait(query: q, gone: gone, timeout: timeout, clock: clock) {
            try await snapshot(platform, device: device, interactiveOnly: false)
        }
    }

    public func tap(_ e: UIElement, platform: DevicePlatform, device: String) async throws {
        let c = e.center
        switch platform {
        case .ios: try await SimulatorUI(runner: runner).tap(device, x: c.x, y: c.y)
        case .android: try await Adb(runner: runner).tap(device, x: Int(c.x), y: Int(c.y))
        }
    }

    public func type(_ text: String, platform: DevicePlatform, device: String) async throws {
        switch platform {
        case .ios: try await SimulatorUI(runner: runner).type(device, text: text)
        case .android: try await Adb(runner: runner).text(device, text)
        }
    }
}
