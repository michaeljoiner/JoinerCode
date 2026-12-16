import Foundation
import Network
import Synchronization

// Local OTLP/HTTP JSON receiver for `gen_ai.*` spans (and log records carrying the same token attributes).
// Loopback only, started on demand, no timers: NWListener and the connections are event driven. Spans are
// never kept in memory: each one is reduced to a single JSON line appended to a size-capped segment file
// (see `Retention.sweepTelemetry`), and only per-session counters stay resident (capped at `maxSessions`).

/// One reduced model call.
struct TelemetrySample: Codable, Equatable, Sendable {
    var session: String
    var harness: String
    var model: String?
    var input: Int
    var output: Int
    var cacheRead: Int
    var cacheCreation: Int
    /// System prompt plus tool schema tokens, when the harness reports them.
    var overhead: Int
    var costUSD: Double
    var latencyMs: Double
    var at: Double
}

/// Running totals for one session or one harness.
public struct TelemetryTotals: Codable, Equatable, Sendable {
    public var calls = 0
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var cacheCreation = 0
    public var overhead = 0
    public var costUSD = 0.0
    public var latencyMs = 0.0

    /// Cache reads over all prompt tokens (fresh input, cache reads and cache writes). Nil with no input.
    public var cacheHitRate: Double? {
        let total = input + cacheRead + cacheCreation
        return total > 0 ? Double(cacheRead) / Double(total) : nil
    }
    /// Share of prompt tokens spent on system prompt and tool schemas. Nil when never reported.
    public var harnessTax: Double? {
        let total = input + cacheRead + cacheCreation
        return overhead > 0 && total > 0 ? Double(overhead) / Double(total) : nil
    }
    public var meanLatencyMs: Double? { calls > 0 ? latencyMs / Double(calls) : nil }

    mutating func add(_ s: TelemetrySample) {
        calls += 1; input += s.input; output += s.output; cacheRead += s.cacheRead
        cacheCreation += s.cacheCreation; overhead += s.overhead; costUSD += s.costUSD; latencyMs += s.latencyMs
    }
}

public struct TelemetryReport: Codable, Equatable, Sendable {
    public var byHarness: [String: TelemetryTotals]
    public var bySession: [String: TelemetryTotals]
}

enum OTLPParser {
    /// Pulls every call that carries token usage out of an OTLP/JSON traces or logs body.
    static func samples(from body: Data, now: Double = Date().timeIntervalSince1970) -> [TelemetrySample] {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return [] }
        var out: [TelemetrySample] = []
        func collect(resourceKey: String, scopeKey: String, itemsKey: String) {
            for rs in root[resourceKey] as? [[String: Any]] ?? [] {
                let res = stringAttributes((rs["resource"] as? [String: Any])?["attributes"])
                for ss in rs[scopeKey] as? [[String: Any]] ?? [] {
                    for item in ss[itemsKey] as? [[String: Any]] ?? [] {
                        let a = attributes(item["attributes"])
                        guard let s = sample(a, resource: res, item: item, now: now) else { continue }
                        out.append(s)
                    }
                }
            }
        }
        collect(resourceKey: "resourceSpans", scopeKey: "scopeSpans", itemsKey: "spans")
        collect(resourceKey: "resourceLogs", scopeKey: "scopeLogs", itemsKey: "logRecords")
        return out
    }

    private static func sample(_ a: [String: Double], resource: [String: String], item: [String: Any], now: Double) -> TelemetrySample? {
        // Attribute lookups: numbers only above; strings are read from the raw item below.
        let strings = stringAttributes(item["attributes"]).merging(resource) { mine, _ in mine }
        func num(_ keys: String...) -> Int? { for k in keys { if let v = a[k] { return Int(v) } }; return nil }
        let input = num("gen_ai.usage.input_tokens", "input_tokens")
        let output = num("gen_ai.usage.output_tokens", "output_tokens")
        let cacheRead = num("gen_ai.usage.cache_read_input_tokens", "gen_ai.usage.cache_read.input_tokens", "cache_read_tokens")
        let cacheCreation = num("gen_ai.usage.cache_creation_input_tokens", "gen_ai.usage.cache_creation.input_tokens", "cache_creation_tokens")
        guard input != nil || output != nil || cacheRead != nil else { return nil }
        let overhead = num("gen_ai.usage.system_tokens", "gen_ai.usage.tool_schema_tokens", "joiner.overhead_tokens") ?? 0
        var latency = a["duration_ms"] ?? 0
        if latency == 0, let s = (item["startTimeUnixNano"] as? String).flatMap(Double.init) ?? (item["startTimeUnixNano"] as? NSNumber)?.doubleValue,
           let e = (item["endTimeUnixNano"] as? String).flatMap(Double.init) ?? (item["endTimeUnixNano"] as? NSNumber)?.doubleValue, e >= s {
            latency = (e - s) / 1_000_000
        }
        return TelemetrySample(
            session: strings["session.id"] ?? strings["gen_ai.conversation.id"] ?? "unknown",
            harness: strings["gen_ai.system"] ?? strings["service.name"] ?? "unknown",
            model: strings["gen_ai.request.model"] ?? strings["model"],
            input: input ?? 0, output: output ?? 0, cacheRead: cacheRead ?? 0, cacheCreation: cacheCreation ?? 0,
            overhead: overhead, costUSD: a["gen_ai.usage.cost_usd"] ?? a["cost_usd"] ?? 0, latencyMs: latency, at: now)
    }

    /// OTLP attribute lists are `[{"key": k, "value": {"intValue": "5"}}]`. Numbers only.
    private static func attributes(_ raw: Any?) -> [String: Double] {
        var out: [String: Double] = [:]
        for kv in raw as? [[String: Any]] ?? [] {
            guard let k = kv["key"] as? String, let v = kv["value"] as? [String: Any] else { continue }
            if let i = v["intValue"] { out[k] = (i as? String).flatMap(Double.init) ?? (i as? NSNumber)?.doubleValue }
            else if let d = v["doubleValue"] as? NSNumber { out[k] = d.doubleValue }
            else if let s = v["stringValue"] as? String, let d = Double(s) { out[k] = d }
        }
        return out
    }

    private static func stringAttributes(_ raw: Any?) -> [String: String] {
        var out: [String: String] = [:]
        for kv in raw as? [[String: Any]] ?? [] {
            if let k = kv["key"] as? String, let s = (kv["value"] as? [String: Any])?["stringValue"] as? String { out[k] = s }
        }
        return out
    }
}

public final class OTLPReceiver: @unchecked Sendable {
    /// The daemon's receiver. Nothing listens until `startOnDemand()`.
    public static let shared = OTLPReceiver(directory: defaultDirectory())

    static let maxBody = 4 << 20
    static let maxSessions = 512
    /// Segment size and count: at most `segmentBytes * maxSegments` on disk.
    static let segmentBytes = 4 << 20
    static let maxSegments = 4

    private let directory: URL
    private let queue = DispatchQueue(label: "joinerd.otlp", qos: .utility)
    private let listenerQueue = DispatchQueue(label: "joinerd.otlp.listener", qos: .utility)
    // Confined to `queue`.
    private var listener: NWListener?
    private var port: UInt16?
    private var byHarness: [String: TelemetryTotals] = [:]
    private var bySession: [String: TelemetryTotals] = [:]
    private var sessionOrder: [String] = []
    private var handle: FileHandle?
    private var segmentSize = 0

    public init(directory: URL) { self.directory = directory }

    static func defaultDirectory() -> URL {
        Daemon.Configuration.defaultStateURL().deletingLastPathComponent().appending(path: "otlp")
    }

    /// The variables a harness needs to send its telemetry here.
    public static func environment(port: UInt16) -> [String: String] {
        ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://127.0.0.1:\(port)", "OTEL_EXPORTER_OTLP_PROTOCOL": "http/json",
         "CLAUDE_CODE_ENABLE_TELEMETRY": "1", "OTEL_TRACES_EXPORTER": "otlp", "OTEL_LOGS_EXPORTER": "otlp"]
    }

    // MARK: Lifecycle

    /// Binds a loopback port if not bound yet and returns it. Blocks the caller for the bind only.
    @discardableResult
    public func startOnDemand() -> UInt16? {
        queue.sync { startLocked() }
    }

    private func startLocked() -> UInt16? {
        if let port { return port }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.acceptLocalOnly = true
        guard let l = try? NWListener(using: params) else { return nil }
        // The listener has its own queue: this method runs inside `queue.sync`, so state callbacks
        // on `queue` could not run until it returned.
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: listenerQueue)
        _ = ready.wait(timeout: .now() + 2)
        guard let p = l.port?.rawValue else { l.cancel(); return nil }
        listener = l; port = p
        return p
    }

    public func stop() {
        queue.sync {
            listener?.cancel(); listener = nil; port = nil
            try? handle?.close(); handle = nil
        }
    }

    // MARK: Connections

    /// One connection's read loop. Runs only on the receiver's queue.
    private final class Reader: @unchecked Sendable {
        let conn: NWConnection
        unowned let owner: OTLPReceiver
        var buffer = Data()
        init(_ conn: NWConnection, _ owner: OTLPReceiver) { self.conn = conn; self.owner = owner }

        func read() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [self] data, _, done, err in
                if let data { buffer.append(data) }
                if buffer.count > OTLPReceiver.maxBody + 8192 { owner.respond(conn, 413); return }
                switch OTLPReceiver.parseRequest(buffer) {
                case .incomplete:
                    if done || err != nil { conn.cancel() } else { read() }
                case .bad: owner.respond(conn, 400)
                case .request(let path, let body):
                    if path.hasSuffix("/v1/traces") || path.hasSuffix("/v1/logs") { owner.ingestLocked(body) }
                    owner.respond(conn, 200)
                }
            }
        }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        Reader(conn, self).read()
    }

    private func respond(_ conn: NWConnection, _ status: Int) {
        let body = status == 200 ? "{}" : ""
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    enum Parsed { case incomplete, bad, request(path: String, body: Data) }

    static func parseRequest(_ data: Data) -> Parsed {
        let sep = Data("\r\n\r\n".utf8)
        guard let r = data.range(of: sep) else { return data.count > 16 << 10 ? .bad : .incomplete }
        let head = String(decoding: data[..<r.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2, first[0] == "POST" else { return .bad }
        var length = 0
        for l in lines.dropFirst() where l.lowercased().hasPrefix("content-length:") {
            length = Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? -1
        }
        guard length >= 0, length <= maxBody else { return .bad }
        let body = data[r.upperBound...]
        guard body.count >= length else { return .incomplete }
        return .request(path: String(first[1]), body: Data(body.prefix(length)))
    }

    // MARK: Ingest

    /// Test and direct entry: an OTLP/JSON body.
    public func ingest(_ body: Data) { queue.sync { ingestLocked(body) } }

    /// A chat session's usage, recorded without going through HTTP.
    func record(_ s: TelemetrySample) { queue.sync { apply(s) } }

    fileprivate func ingestLocked(_ body: Data) {
        for s in OTLPParser.samples(from: body) { apply(s) }
    }

    private func apply(_ s: TelemetrySample) {
        byHarness[s.harness, default: TelemetryTotals()].add(s)
        if bySession[s.session] == nil {
            sessionOrder.append(s.session)
            if sessionOrder.count > Self.maxSessions { bySession[sessionOrder.removeFirst()] = nil }
        }
        bySession[s.session, default: TelemetryTotals()].add(s)
        append(s)
    }

    private func append(_ s: TelemetrySample) {
        guard var line = try? JSONEncoder().encode(s) else { return }
        line.append(10)
        do {
            if handle == nil { try openSegment() }
            if segmentSize + line.count > Self.segmentBytes { try rotate() }
            try handle?.write(contentsOf: line)
            segmentSize += line.count
        } catch { handle = nil }
    }

    private var currentURL: URL { directory.appending(path: "spans-0.jsonl") }

    private func openSegment() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: currentURL.path) { FileManager.default.createFile(atPath: currentURL.path, contents: nil) }
        let h = try FileHandle(forWritingTo: currentURL)
        segmentSize = Int(try h.seekToEnd())
        handle = h
    }

    /// spans-0 becomes spans-1, and so on; the oldest goes.
    private func rotate() throws {
        try? handle?.close(); handle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: directory.appending(path: "spans-\(Self.maxSegments - 1).jsonl"))
        for i in stride(from: Self.maxSegments - 2, through: 0, by: -1) {
            try? fm.moveItem(at: directory.appending(path: "spans-\(i).jsonl"), to: directory.appending(path: "spans-\(i + 1).jsonl"))
        }
        try openSegment()
    }

    // MARK: Reports

    public func report() -> TelemetryReport {
        queue.sync { TelemetryReport(byHarness: byHarness, bySession: bySession) }
    }

    /// Rebuilds the totals from the segment files, streaming a line at a time. For a fresh daemon.
    public func reload() {
        queue.sync {
            byHarness = [:]; bySession = [:]; sessionOrder = []
            for i in stride(from: Self.maxSegments - 1, through: 0, by: -1) {
                guard let h = try? FileHandle(forReadingFrom: directory.appending(path: "spans-\(i).jsonl")) else { continue }
                defer { try? h.close() }
                var carry = Data()
                while let chunk = try? h.read(upToCount: 256 << 10), !chunk.isEmpty {
                    carry.append(chunk)
                    while let nl = carry.firstIndex(of: 10) {
                        if let s = try? JSONDecoder().decode(TelemetrySample.self, from: carry[..<nl]) { applyTotalsOnly(s) }
                        carry.removeSubrange(...nl)
                    }
                }
            }
        }
    }

    private func applyTotalsOnly(_ s: TelemetrySample) {
        byHarness[s.harness, default: TelemetryTotals()].add(s)
        if bySession[s.session] == nil {
            sessionOrder.append(s.session)
            if sessionOrder.count > Self.maxSessions { bySession[sessionOrder.removeFirst()] = nil }
        }
        bySession[s.session, default: TelemetryTotals()].add(s)
    }
}

extension Retention {
    /// Telemetry segments are already capped by the receiver; this removes ones untouched for `maxAge`
    /// and keeps the directory under `maxBytes` (a leftover from an older, larger cap).
    @discardableResult
    static func sweepTelemetry(_ directory: URL, now: Date = .now, maxAge: TimeInterval = 14 * 24 * 3600,
                               maxBytes: Int = OTLPReceiver.segmentBytes * OTLPReceiver.maxSegments) -> (removed: Int, bytes: Int) {
        sweepTraces(directory, now: now, maxAge: maxAge, maxBytes: maxBytes)
    }
}
