import Foundation

public struct TraceSummary: Sendable, Equatable {
    public var longTasks: [Double]      // durations in ms, longest first
    public var totalBlockingMS: Double
    public var lcpMS: Double?
    public var lcpSize: Int?
    public var cls: Double
    public var eventCount: Int

    public var text: String {
        var out = ["Trace summary (\(eventCount) events)"]
        out.append(lcpMS.map { String(format: "LCP: %.0f ms", $0) + (lcpSize.map { " (element size \($0))" } ?? "") } ?? "LCP: not recorded (no navigation during the trace)")
        out.append(String(format: "CLS: %.3f", cls))
        out.append("Long tasks (over 50 ms): \(longTasks.count), total blocking time \(Int(totalBlockingMS)) ms")
        if !longTasks.isEmpty { out.append("Longest: " + longTasks.prefix(5).map { String(format: "%.0f ms", $0) }.joined(separator: ", ")) }
        return out.joined(separator: "\n")
    }

    /// Reads Chrome trace events (`{"ph","name","ts","dur","args"}`; times in microseconds).
    public static func summarize(events: [JSONObject]) -> TraceSummary {
        var acc = Accumulator()
        for e in events { acc.add(e) }
        return acc.summary
    }

    /// Builds a summary one event at a time, keeping only the numbers it needs.
    public struct Accumulator: Sendable {
        var long: [Double] = []
        var cls = 0.0
        var lcp: (ts: Double, size: Int)?
        var navStart: Double?
        var firstTS: Double?
        public var count = 0

        public init() {}

        /// Counts an event without reading it (one the scanner skipped).
        public mutating func skip(ts: Double?) {
            count += 1
            if let ts, ts > 0, firstTS.map({ ts < $0 }) ?? true { firstTS = ts }
        }

        public mutating func add(_ e: JSONObject) {
            let ts = e.double("ts") ?? 0
            skip(ts: ts)
            switch e.string("name") ?? "" {
            case "RunTask":
                if let d = e.double("dur"), d >= 50_000 { long.append(d / 1000) }
            case "navigationStart":
                if navStart.map({ ts > $0 }) ?? true { navStart = ts }
            case "largestContentfulPaint::Candidate":
                if lcp.map({ ts > $0.ts }) ?? true {
                    lcp = (ts, e.object("args")?.object("data")?.int("size") ?? 0)
                }
            case "LayoutShift":
                let data = e.object("args")?.object("data")
                if data?.bool("had_recent_input") != true, let s = data?.double("score") { cls += s }
            default: break
            }
        }

        public var summary: TraceSummary {
            let sorted = long.sorted(by: >)
            let base = navStart ?? firstTS ?? 0
            return TraceSummary(longTasks: sorted, totalBlockingMS: sorted.reduce(0) { $0 + ($1 - 50) },
                                lcpMS: lcp.map { max(0, ($0.ts - base) / 1000) }, lcpSize: lcp?.size, cls: cls, eventCount: count)
        }
    }
}

/// Summarizes a Chrome trace as it streams in, without holding it: it splits the JSON into event
/// objects by tracking brackets and strings, and parses only the few events the summary reads
/// (found by name in the raw bytes first). Memory stays at one event, whatever the trace size.
/// Accepts both `[ {event}, ... ]` and `{"traceEvents": [ {event}, ... ], ...}`.
public struct TraceScanner: Sendable {
    private var acc = TraceSummary.Accumulator()
    /// Open containers: `{` or `[`.
    private var stack: [UInt8] = []
    private var inString = false
    private var escaped = false
    /// Bytes of the event being read, while it is short enough to be worth keeping.
    private var event: [UInt8] = []
    private var inEvent = false
    private var eventTooBig = false
    public var truncated = false

    static let maxEventBytes = 64 * 1024
    static let needles: [[UInt8]] = ["\"RunTask\"", "\"navigationStart\"", "\"largestContentfulPaint::Candidate\"", "\"LayoutShift\""].map { Array($0.utf8) }

    public init() {}

    public var summary: TraceSummary { acc.summary }

    public mutating func feed<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for b in bytes { step(b) }
    }

    private mutating func step(_ b: UInt8) {
        if inEvent, !eventTooBig {
            event.append(b)
            if event.count > Self.maxEventBytes { eventTooBig = true; event.removeAll(keepingCapacity: false) }
        }
        if inString {
            if escaped { escaped = false } else if b == UInt8(ascii: "\\") { escaped = true } else if b == UInt8(ascii: "\"") { inString = false }
            return
        }
        switch b {
        case UInt8(ascii: "\""):
            inString = true
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            if b == UInt8(ascii: "{"), !inEvent, isEventStart {
                inEvent = true
                eventTooBig = false
                event = [b]
            }
            stack.append(b)
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
            guard !stack.isEmpty else { return }
            stack.removeLast()
            if inEvent, b == UInt8(ascii: "}"), isEventDepth {
                inEvent = false
                finishEvent()
            }
        default: break
        }
    }

    /// An event opens directly inside the top-level array, or inside the array one level under the
    /// top-level object (`traceEvents`).
    private var isEventStart: Bool {
        stack == [UInt8(ascii: "[")] || stack == [UInt8(ascii: "{"), UInt8(ascii: "[")]
    }
    private var isEventDepth: Bool { isEventStart }

    private mutating func finishEvent() {
        defer { event.removeAll(keepingCapacity: true) }
        guard !eventTooBig, Self.needles.contains(where: { contains(event, $0) }),
              let obj = (try? JSONSerialization.jsonObject(with: Data(event))) as? [String: Any] else {
            acc.skip(ts: Self.timestamp(in: event))
            return
        }
        acc.add(JSONObject(obj))
    }

    private func contains(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
        guard hay.count >= needle.count, let first = needle.first else { return false }
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == first {
                var j = 1
                while j < needle.count, hay[i + j] == needle[j] { j += 1 }
                if j == needle.count { return true }
            }
            i += 1
        }
        return false
    }

    /// The `"ts":` number of a skipped event, read without parsing it (the summary's time base).
    static func timestamp(in e: [UInt8]) -> Double? {
        let key = Array("\"ts\":".utf8)
        guard e.count > key.count else { return nil }
        var i = 0
        while i + key.count <= e.count {
            if e[i] == key[0], Array(e[i..<(i + key.count)]) == key {
                var j = i + key.count
                while j < e.count, e[j] == UInt8(ascii: " ") { j += 1 }
                var k = j
                while k < e.count, (e[k] >= UInt8(ascii: "0") && e[k] <= UInt8(ascii: "9")) || e[k] == UInt8(ascii: ".") || e[k] == UInt8(ascii: "-") || e[k] == UInt8(ascii: "e") || e[k] == UInt8(ascii: "E") || e[k] == UInt8(ascii: "+") { k += 1 }
                return Double(String(decoding: e[j..<k], as: UTF8.self))
            }
            i += 1
        }
        return nil
    }
}
