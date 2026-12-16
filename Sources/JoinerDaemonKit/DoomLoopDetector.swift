import Foundation
import Synchronization
import JoinerProtocol

/// Thread-safe per-session registry of `DoomLoopDetector` instances used live by `Daemon`.
final class DoomLoopRegistry: Sendable {
    private let detectors = Mutex<[SessionID: DoomLoopDetector]>([:])

    func record(sessionID: SessionID?, tool: String, arguments: String, ok: Bool) -> DoomLoopAlert? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return detectors.withLock { map in
            var d = map[sessionID] ?? DoomLoopDetector()
            let alert = d.record(tool: tool, arguments: arguments, ok: ok)
            map[sessionID] = d
            return alert
        }
    }

    func remove(sessionID: SessionID) {
        detectors.withLock { $0[sessionID] = nil }
    }

    /// Appends a compact loop-breaker warning text block into an MCP `contentJSON` array.
    static func appendWarning(to contentJSON: String, alert: DoomLoopAlert) -> String {
        let note: [String: Any] = [
            "type": "text",
            "text": "[JoinerCode loop detector] \(alert.guidance)",
        ]
        if let data = contentJSON.data(using: .utf8),
           var arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            arr.append(note)
            if let encoded = try? JSONSerialization.data(withJSONObject: arr) {
                return String(decoding: encoded, as: UTF8.self)
            }
        }
        return contentJSON
    }
}

/// A detected stuck or runaway tool-call loop for a single agent session.
public struct DoomLoopAlert: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Identical `(tool, args)` repeated consecutively.
        case exactRepeat(tool: String, count: Int, failing: Bool)
        /// Same tool failing repeatedly even with changed arguments.
        case failingToolThrash(tool: String, count: Int)
        /// Alternating 2-step cycle (`A -> B -> A -> B`) repeating without progress.
        case oscillation(tools: [String], cycles: Int)
    }

    public var kind: Kind
    /// Short, plain hint suitable for injecting back to the agent or showing in the attention bar.
    public var guidance: String

    public init(kind: Kind, guidance: String) {
        self.kind = kind
        self.guidance = guidance
    }
}

/// Cross-harness O(1) sliding-window doom-loop detector (inspired by OpenCode, OpenHands and Gemini CLI).
/// Stores compact FNV-1a 64-bit signatures for the last `windowSize` tool calls per session (~384 B).
public struct DoomLoopDetector: Sendable {
    private struct Step: Equatable, Sendable {
        var tool: String
        var argsHash: UInt64
        var ok: Bool
    }

    public let windowSize: Int
    public let exactRepeatFailingThreshold: Int
    public let exactRepeatSuccessThreshold: Int
    public let failingToolThreshold: Int
    public let oscillationCycleThreshold: Int

    private var steps: [Step] = []
    private var lastAlertSignature: UInt64?

    public init(
        windowSize: Int = 16,
        exactRepeatFailingThreshold: Int = 3,
        exactRepeatSuccessThreshold: Int = 4,
        failingToolThreshold: Int = 4,
        oscillationCycleThreshold: Int = 2
    ) {
        self.windowSize = max(6, windowSize)
        self.exactRepeatFailingThreshold = max(2, exactRepeatFailingThreshold)
        self.exactRepeatSuccessThreshold = max(3, exactRepeatSuccessThreshold)
        self.failingToolThreshold = max(3, failingToolThreshold)
        self.oscillationCycleThreshold = max(2, oscillationCycleThreshold)
    }

    /// Records one completed tool invocation and returns a `DoomLoopAlert` if a loop pattern just crossed threshold.
    public mutating func record(tool: String, arguments: String, ok: Bool) -> DoomLoopAlert? {
        let sig = Step(tool: tool, argsHash: Self.fnv1a(arguments), ok: ok)
        steps.append(sig)
        if steps.count > windowSize { steps.removeFirst(steps.count - windowSize) }

        if let alert = evaluate() {
            let alertSig = Self.signature(of: alert.kind)
            if alertSig == lastAlertSignature { return nil }
            lastAlertSignature = alertSig
            return alert
        }
        lastAlertSignature = nil
        return nil
    }

    public mutating func reset() {
        steps.removeAll(keepingCapacity: true)
        lastAlertSignature = nil
    }

    private func evaluate() -> DoomLoopAlert? {
        guard let last = steps.last else { return nil }

        // 1. Exact repeat of identical (tool, args).
        var exactCount = 1
        var anyFailed = !last.ok
        var i = steps.count - 2
        while i >= 0 && steps[i].tool == last.tool && steps[i].argsHash == last.argsHash {
            exactCount += 1
            if !steps[i].ok { anyFailed = true }
            i -= 1
        }
        let exactLimit = anyFailed ? exactRepeatFailingThreshold : exactRepeatSuccessThreshold
        if exactCount >= exactLimit {
            let note = anyFailed
                ? "Repeated failing call to \(last.tool) \(exactCount) times with identical arguments. Stop and change strategy or inspect the root error."
                : "Repeated identical call to \(last.tool) \(exactCount) times. Avoid polling in a loop and move to the next step."
            return DoomLoopAlert(kind: .exactRepeat(tool: last.tool, count: exactCount, failing: anyFailed), guidance: note)
        }

        // 2. Failing tool thrash (same tool failing N times in a row even with tweaked args).
        if !last.ok {
            var failRun = 1
            var j = steps.count - 2
            while j >= 0 && steps[j].tool == last.tool && !steps[j].ok {
                failRun += 1
                j -= 1
            }
            if failRun >= failingToolThreshold {
                return DoomLoopAlert(
                    kind: .failingToolThrash(tool: last.tool, count: failRun),
                    guidance: "\(last.tool) failed \(failRun) times in a row. Check tool parameters with joiner_help or step back and verify assumptions."
                )
            }
        }

        // 3. Alternating 2-step oscillation: A -> B -> A -> B (must differ in A vs B, and either repeat exact args or keep failing).
        let needed = oscillationCycleThreshold * 2
        if steps.count >= needed {
            let b = steps[steps.count - 1]
            let a = steps[steps.count - 2]
            if a.tool != b.tool || a.argsHash != b.argsHash {
                var cycles = 1
                var hasFailureOrExactArgs = (!a.ok || !b.ok)
                var pos = steps.count - 4
                while pos >= 0 {
                    let prevA = steps[pos]
                    let prevB = steps[pos + 1]
                    guard prevA.tool == a.tool && prevA.argsHash == a.argsHash
                            && prevB.tool == b.tool && prevB.argsHash == b.argsHash else { break }
                    cycles += 1
                    hasFailureOrExactArgs = true
                    pos -= 2
                }
                if cycles >= oscillationCycleThreshold && hasFailureOrExactArgs {
                    let pair = [a.tool, b.tool]
                    return DoomLoopAlert(
                        kind: .oscillation(tools: pair, cycles: cycles),
                        guidance: "Oscillating loop detected between \(a.tool) and \(b.tool) (\(cycles) cycles). Break the cycle before continuing."
                    )
                }
            }
        }

        return nil
    }

    @inline(__always)
    private static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return h
    }

    private static func signature(of kind: DoomLoopAlert.Kind) -> UInt64 {
        switch kind {
        case .exactRepeat(let tool, _, let failing): return fnv1a("r:\(tool):\(failing)")
        case .failingToolThrash(let tool, _): return fnv1a("f:\(tool)")
        case .oscillation(let tools, _): return fnv1a("o:\(tools.joined(separator: ","))")
        }
    }
}
