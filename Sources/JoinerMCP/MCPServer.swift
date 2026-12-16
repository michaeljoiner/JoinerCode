import Foundation
import Synchronization

/// Splits a byte stream into newline-delimited messages. Safe against partial reads and huge lines:
/// a line longer than `maxLineBytes` is dropped (counted in `takeDropped`) instead of growing the buffer.
/// Uses an advancing head offset so draining many lines stays O(n) with zero per-line memmove.
public struct LineFramer: Sendable {
    private var buffer = Data()
    private var head = 0
    private var scanned = 0
    public let maxLineBytes: Int
    /// Inside an oversized line: bytes are thrown away up to its newline.
    private var discarding = false
    private var dropped = 0

    public init(maxLineBytes: Int = .max) { self.maxLineBytes = max(1, maxLineBytes) }

    /// Appends bytes and returns every complete, non-empty line (without the terminator).
    public mutating func append(_ chunk: Data) -> [Data] {
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
            head = 0
            scanned = 0
        }
        buffer.append(chunk)
        var lines: [Data] = []
        let base = buffer.startIndex
        var start = base + head
        var search = base + scanned
        let end = buffer.endIndex
        while search < end, let nl = buffer[search..<end].firstIndex(of: 0x0A) {
            if discarding {
                discarding = false
            } else {
                var lineEnd = nl
                if lineEnd > start && buffer[lineEnd - 1] == 0x0D { lineEnd -= 1 }
                let len = lineEnd - start
                if len > maxLineBytes { dropped += 1 }
                else if len > 0 { lines.append(Data(buffer[start..<lineEnd])) }
            }
            start = nl + 1
            search = start
        }
        head = start - base
        scanned = end - base
        let remaining = end - start
        if remaining == 0 {
            buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
            head = 0
            scanned = 0
        } else if head >= buffer.count / 2 && head >= 4096 {
            buffer = Data(buffer[start..<end])
            head = 0
            scanned = buffer.count
        }
        if remaining > maxLineBytes {
            buffer.removeAll(keepingCapacity: false)
            head = 0
            scanned = 0
            if !discarding { discarding = true; dropped += 1 }
        }
        return lines
    }

    /// Lines dropped for being too long since the last call.
    public mutating func takeDropped() -> Int { defer { dropped = 0 }; return dropped }

    /// Any trailing bytes with no newline (used at end of input).
    public mutating func finish() -> Data? {
        defer { buffer.removeAll(keepingCapacity: false); head = 0; scanned = 0; discarding = false }
        if discarding { return nil }
        let start = buffer.startIndex + head
        guard start < buffer.endIndex else { return nil }
        var end = buffer.endIndex
        if buffer[end - 1] == 0x0D { end -= 1 }
        return end > start ? Data(buffer[start..<end]) : nil
    }
}

public enum MCPError {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
}

/// JSON-RPC 2.0 MCP server over newline-delimited stdio.
///
/// Besides the catalog's tools it answers `joiner_help` and `joiner_call` itself, serves the skill
/// pack as resources (`joiner://skill/<name>`) and prompts, and in the core profile grows its tool
/// list on request, announcing it with `notifications/tools/list_changed`.
public final class MCPServer: Sendable {
    public static let supportedProtocolVersions = ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static var latestProtocolVersion: String { supportedProtocolVersions[0] }

    /// Longest stdin message accepted. Tool arguments are small; this only stops a runaway line
    /// from growing the buffer without bound.
    public static let maxMessageBytes = 16 * 1024 * 1024
    /// Text returned per tool result at most; the rest is cut with a note telling the agent to narrow it.
    public static let maxResultTextBytes = 100_000

    private struct State {
        var negotiatedVersion: String?
        var inFlight: [String: Task<Void, Never>] = [:]
        /// Running tool calls, removed as they finish (not kept for the process lifetime).
        var running: [UUID: Task<Void, Never>] = [:]
        var cancelled: Set<String> = []
        /// Groups added to the core profile's list with joiner_help {group, load: true}.
        var loadedGroups: Set<ToolGroup> = []
        var pendingNotifications: [Data] = []
    }

    private let backend: any ToolBackend
    /// Every tool this session may call (already filtered by project toggles, role and host).
    private let tools: [ToolDefinition]
    private let byName: [String: ToolDefinition]
    private let pageSize: Int
    private let serverVersion: String
    public let profile: ToolProfile
    private let host: HostCapabilities
    private let skills: [Skill]
    /// How long the joiner_help index waits for the device lists.
    private let deviceProbeSeconds: Double
    private let state = Mutex(State())

    public init(backend: any ToolBackend, tools: [ToolDefinition] = ToolCatalog.all, pageSize: Int = 50, serverVersion: String = "0.1.0",
                profile: ToolProfile = .full, host: HostCapabilities = .assumeAll, skills: [Skill]? = nil,
                deviceProbeSeconds: Double = 4) {
        self.backend = backend
        self.tools = tools
        let byName = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        self.byName = byName
        self.pageSize = max(1, pageSize)
        self.serverVersion = serverVersion
        self.profile = profile
        self.host = host
        self.skills = skills ?? SkillPack.relevant(to: tools)
        self.deviceProbeSeconds = deviceProbeSeconds
    }

    public var negotiatedProtocolVersion: String? { state.withLock { $0.negotiatedVersion } }

    /// What `tools/list` returns right now.
    public var listedTools: [ToolDefinition] {
        switch profile {
        case .full:
            return [ToolGuide.help] + tools
        case .core:
            let loaded = state.withLock { $0.loadedGroups }
            return [ToolGuide.help, ToolGuide.call, ToolGuide.batch]
                + tools.filter { ToolGuide.coreToolNames.contains($0.name) || loaded.contains($0.group) }
        case .nano:
            return [ToolGuide.help, ToolGuide.call, ToolGuide.batch]
        }
    }

    /// Notifications queued by the last calls (sent after their responses by `serve`).
    public func drainNotifications() -> [Data] {
        state.withLock { s in defer { s.pendingNotifications = [] }; return s.pendingNotifications }
    }

    // MARK: Serving

    /// Reads chunks of stdin bytes, answers each request through `output` (one JSON object per call, no newline).
    public func serve(input: AsyncStream<Data>, output: @escaping @Sendable (Data) -> Void) async {
        var framer = LineFramer(maxLineBytes: Self.maxMessageBytes)

        func dispatchToolCall(_ msg: JSONValue) {
            let id = msg["id"].map(Self.idKey)
            let token = UUID()
            // Registered under the lock the task needs to finish, so a fast call can't finish
            // before it is registered and leave a stale entry.
            state.withLock { s in
                let task = Task { [self] in
                    let response = await handle(json: msg)
                    let wasCancelled = state.withLock { s in
                        s.running.removeValue(forKey: token)
                        guard let id else { return false }
                        s.inFlight.removeValue(forKey: id)
                        return s.cancelled.remove(id) != nil
                    }
                    if let response, !wasCancelled { output(response) }
                    for n in drainNotifications() { output(n) }
                }
                s.running[token] = task
                if let id { s.inFlight[id] = task }
            }
        }

        for await chunk in input {
            for line in framer.append(chunk) {
                guard let msg = JSONValue.parse(line) else { output(Self.error(id: .null, code: MCPError.parseError, "Parse error")); continue }
                if msg["method"]?.stringValue == "tools/call" { dispatchToolCall(msg) }
                else if let r = await handle(json: msg) { output(r) }
            }
            for _ in 0..<framer.takeDropped() {
                output(Self.error(id: .null, code: MCPError.invalidRequest, "Message too large (over \(Self.maxMessageBytes / 1_048_576) MB); it was dropped."))
            }
        }
        if let rest = framer.finish() {
            if let r = await handle(rest) { output(r) }
        }
        let tasks = state.withLock { Array($0.running.values) }
        for t in tasks { t.cancel() }
        for t in tasks { await t.value }
    }

    /// Tool calls still running (for tests).
    var runningCallCount: Int { state.withLock { $0.running.count } }

    // MARK: Message handling

    /// Handles one JSON-RPC message. Returns the encoded response, or nil for notifications.
    public func handle(_ message: Data) async -> Data? {
        guard let msg = JSONValue.parse(message) else {
            return Self.error(id: .null, code: MCPError.parseError, "Parse error")
        }
        return await handle(json: msg)
    }

    /// Handles one parsed JSON-RPC message.
    func handle(json msg: JSONValue) async -> Data? {
        guard case .object = msg else {
            return Self.error(id: .null, code: MCPError.invalidRequest, "Batch and non-object messages are not supported")
        }
        let id = msg["id"]
        guard let method = msg["method"]?.stringValue else {
            // A response or junk from the client. We never send requests, so ignore responses.
            if msg["result"] != nil || msg["error"] != nil { return nil }
            return Self.error(id: id ?? .null, code: MCPError.invalidRequest, "Missing method")
        }
        let params = msg["params"] ?? .object([:])

        guard let id else {
            handleNotification(method, params)
            return nil
        }

        switch method {
        case "initialize": return initialize(id: id, params: params)
        case "server/discover": return discover(id: id)
        case "ping": return Self.result(id: id, .object([:]))
        case "tools/list": return listTools(id: id, params: params)
        case "tools/call": return await callTool(id: id, params: params)
        case "resources/list": return Self.result(id: id, .object(["resources": .array(skills.map(Self.resourceEntry))]))
        case "resources/templates/list": return Self.result(id: id, .object(["resourceTemplates": .array([])]))
        case "resources/read": return readResource(id: id, params: params)
        case "prompts/list": return Self.result(id: id, .object(["prompts": .array(skills.map(Self.promptEntry))]))
        case "prompts/get": return getPrompt(id: id, params: params)
        default: return Self.error(id: id, code: MCPError.methodNotFound, "Method not found: \(method)")
        }
    }

    private func handleNotification(_ method: String, _ params: JSONValue) {
        guard method == "notifications/cancelled", let rid = params["requestId"] else { return }
        let key = Self.idKey(rid)
        state.withLock { s in
            if let t = s.inFlight[key] { s.cancelled.insert(key); t.cancel() }
        }
    }

    private func initialize(id: JSONValue, params: JSONValue) -> Data {
        let requested = params["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil } ?? Self.latestProtocolVersion
        state.withLock { $0.negotiatedVersion = version }
        return Self.result(id: id, .object([
            "protocolVersion": .string(version),
            "capabilities": capabilitiesJSON,
            "serverInfo": serverInfoJSON,
            "instructions": .string(ToolGuide.instructions(profile: profile, tools: tools, skills: skills, host: host)),
        ]))
    }

    /// MCP 2026-07-28 stateless discovery: returns version, capabilities, instructions and catalog summary in one call.
    private func discover(id: JSONValue) -> Data {
        let groups = ToolGroup.allCases.filter { g in tools.contains { $0.group == g } }.map { JSONValue.string($0.helpName) }
        return Self.result(id: id, .object([
            "protocolVersion": .string(Self.latestProtocolVersion),
            "supportedProtocolVersions": .array(Self.supportedProtocolVersions.map(JSONValue.string)),
            "capabilities": capabilitiesJSON,
            "serverInfo": serverInfoJSON,
            "instructions": .string(ToolGuide.instructions(profile: profile, tools: tools, skills: skills, host: host)),
            "profile": .string(profile.rawValue),
            "listedToolCount": .int(listedTools.count),
            "totalToolCount": .int(tools.count),
            "groups": .array(groups),
            "skills": .array(skills.map { .string($0.name) }),
        ]))
    }

    private var capabilitiesJSON: JSONValue {
        .object([
            "tools": .object(["listChanged": .bool(profile == .core)]),
            "resources": .object(["listChanged": .bool(false)]),
            "prompts": .object(["listChanged": .bool(false)]),
        ])
    }

    private var serverInfoJSON: JSONValue {
        .object(["name": .string("joiner"), "title": .string("JoinerCode"), "version": .string(serverVersion)])
    }

    private func listTools(id: JSONValue, params: JSONValue) -> Data {
        let listed = listedTools
        var offset = 0
        if let cursor = params["cursor"] {
            guard let c = cursor.stringValue, let d = Data(base64Encoded: c), let s = String(data: d, encoding: .utf8),
                  s.hasPrefix("o:"), let n = Int(s.dropFirst(2)), n >= 0, n <= listed.count else {
                return Self.error(id: id, code: MCPError.invalidParams, "Invalid cursor")
            }
            offset = n
        }
        let end = min(listed.count, offset + pageSize)
        let page = listed[offset..<end].map { t -> JSONValue in
            guard ToolGuide.coreToolNames.contains(t.name) || t.name == ToolGuide.helpName || t.name == ToolGuide.callName || t.name == ToolGuide.batchName,
                  case .object(var o) = t.mcpJSON else { return t.mcpJSON }
            // Antigravity loads MCP tools on demand; this keeps the common ones loaded up front.
            // Claude Code defers every MCP tool behind tool search; only the guide and batch runner skip that.
            var meta = o["_meta"]?.objectValue ?? [:]
            meta["antigravity/alwaysLoad"] = .bool(true)
            if t.name == ToolGuide.helpName || t.name == ToolGuide.batchName { meta["anthropic/alwaysLoad"] = .bool(true) }
            o["_meta"] = .object(meta)
            return .object(o)
        }
        var result: [String: JSONValue] = ["tools": .array(page)]
        if end < listed.count { result["nextCursor"] = .string(Data("o:\(end)".utf8).base64EncodedString()) }
        return Self.result(id: id, .object(result))
    }

    private func callTool(id: JSONValue, params: JSONValue) async -> Data {
        guard let name = params["name"]?.stringValue else {
            return Self.error(id: id, code: MCPError.invalidParams, "Missing tool name")
        }
        let args = params["arguments"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
        switch name {
        case ToolGuide.helpName:
            return Self.result(id: id, Self.toolResult(await help(args)))
        case ToolGuide.callName:
            guard profile == .core || profile == .nano || byName[ToolGuide.callName] != nil else { break }
            if let problem = SchemaValidator.validate(args, against: ToolGuide.call.inputSchema) {
                return Self.result(id: id, Self.toolResult(.failure("Invalid arguments for joiner_call: \(problem). Example: {\"tool\": \"sim_list\", \"arguments\": {\"bootedOnly\": true}}")))
            }
            let inner = args["tool"]?.stringValue ?? ""
            guard inner != ToolGuide.callName && inner != ToolGuide.batchName else {
                return Self.result(id: id, Self.toolResult(.failure("joiner_call cannot call \(inner).")))
            }
            if inner == ToolGuide.helpName { return Self.result(id: id, Self.toolResult(await help(args["arguments"] ?? .object([:])))) }
            guard let def = byName[inner] else { return Self.result(id: id, Self.toolResult(.failure(unknownToolMessage(inner)))) }
            return Self.result(id: id, Self.toolResult(await run(def, args["arguments"] ?? .object([:]))))
        case ToolGuide.batchName:
            return Self.result(id: id, Self.toolResult(await runBatch(args)))
        default: break
        }
        guard let def = byName[name] else {
            return Self.error(id: id, code: MCPError.invalidParams, unknownToolMessage(name))
        }
        return Self.result(id: id, Self.toolResult(await run(def, args)))
    }

    /// Validates, then forwards to the backend. Validation errors carry the tool's signature so the
    /// agent can fix the call in one step.
    private func run(_ def: ToolDefinition, _ args: JSONValue) async -> ToolCallResult {
        let args = ToolArgumentAliases.apply(tool: def.name, to: Self.withoutPrivateArguments(args == .null ? .object([:]) : args))
        if let problem = SchemaValidator.validate(args, against: def.inputSchema) {
            return .failure("Invalid arguments for \(def.name): \(problem). Expected \(ToolGuide.signature(def)).")
        }
        return await backend.call(name: def.name, argumentsJSON: args.jsonString)
    }

    /// Drops arguments starting with `_`: those are for JoinerCode's own callers (the app's browser
    /// pane marks its calls `_viewer`), never for an agent.
    static func withoutPrivateArguments(_ args: JSONValue) -> JSONValue {
        guard case .object(let o) = args, o.keys.contains(where: { $0.hasPrefix("_") }) else { return args }
        return .object(o.filter { !$0.key.hasPrefix("_") })
    }

    /// Deterministic rule-based output elision (arXiv:2609.20804):
    /// 1) Strips ANSI terminal escape codes when present (zero cost on clean text).
    /// 2) Collapses long runs of identical consecutive lines (e.g. build/warning spam).
    /// 3) On oversized results past `limit`, preserves 30% head + 70% tail so command headers AND
    ///    final errors/stack traces survive intact, cutting on valid UTF-8 scalar boundaries.
    static func capped(_ r: ToolCallResult, limit: Int = maxResultTextBytes) -> ToolCallResult {
        var budget = limit
        var out = r
        out.content = r.content.map { block in
            guard case .text(let raw) = block else { return block }
            let cleaned = Self.elideNoise(raw)
            let n = cleaned.utf8.count
            if n <= budget {
                budget -= n
                return cleaned == raw ? block : .text(cleaned)
            }
            guard budget > 0 else {
                return .text("[Truncated: \(n) bytes omitted. Narrow the query or filter to see more.]")
            }
            // Reserve 30% for the head (context/header) and 70% for the tail (errors/summary).
            let headBudget = max(0, (budget * 3) / 10)
            let tailBudget = max(0, budget - headBudget)
            let head = Self.utf8Prefix(cleaned, maxBytes: headBudget)
            let tail = Self.utf8Suffix(cleaned, maxBytes: tailBudget)
            let omitted = max(0, n - head.utf8.count - tail.utf8.count)
            budget = 0
            let note = "\n[Truncated: omitted \(omitted) middle bytes of \(n) total (showing head + tail). Ask for a filter, fewer lines or smaller scope to inspect the middle.]\n"
            return .text(head + note + tail)
        }
        return out
    }

    /// Strips ANSI CSI/OSC escape sequences (skipped in O(1) when no ESC byte exists) and folds
    /// consecutive identical lines repeated 4+ times.
    static func elideNoise(_ s: String) -> String {
        let stripped: String
        if s.utf8.contains(0x1B) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(s.utf8.count)
            let raw = Array(s.utf8)
            var i = 0
            while i < raw.count {
                if raw[i] == 0x1B, i + 1 < raw.count {
                    let next = raw[i + 1]
                    if next == UInt8(ascii: "[") {
                        // CSI sequence: ESC [ ... final byte 0x40..0x7E
                        i += 2
                        while i < raw.count && !(raw[i] >= 0x40 && raw[i] <= 0x7E) { i += 1 }
                        if i < raw.count { i += 1 }
                        continue
                    } else if next == UInt8(ascii: "]") {
                        // OSC sequence: ESC ] ... BEL or ST (ESC \)
                        i += 2
                        while i < raw.count {
                            if raw[i] == 0x07 { i += 1; break }
                            if raw[i] == 0x1B && i + 1 < raw.count && raw[i + 1] == UInt8(ascii: "\\") { i += 2; break }
                            i += 1
                        }
                        continue
                    }
                }
                bytes.append(raw[i])
                i += 1
            }
            stripped = String(decoding: bytes, as: UTF8.self)
        } else {
            stripped = s
        }
        // Only run line-repeat folding on multi-line outputs of meaningful length.
        guard stripped.utf8.count >= 512, stripped.utf8.contains(0x0A) else { return stripped }
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 8 else { return stripped }
        var out: [Substring] = []
        out.reserveCapacity(lines.count)
        var i = 0
        var folded = false
        while i < lines.count {
            let line = lines[i]
            var run = 1
            while i + run < lines.count && lines[i + run] == line { run += 1 }
            if run >= 4 && !line.isEmpty {
                out.append(line)
                out.append("[... repeated \(run - 1) more times]"[...])
                folded = true
            } else {
                for j in i..<(i + run) { out.append(lines[j]) }
            }
            i += run
        }
        return folded ? out.joined(separator: "\n") : stripped
    }

    private static func utf8Prefix(_ s: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if s.utf8.count <= maxBytes { return s }
        var end = s.utf8.index(s.utf8.startIndex, offsetBy: maxBytes)
        while end > s.utf8.startIndex, end.samePosition(in: s.unicodeScalars) == nil {
            end = s.utf8.index(before: end)
        }
        return String(s.unicodeScalars[..<end])
    }

    private static func utf8Suffix(_ s: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let total = s.utf8.count
        if total <= maxBytes { return s }
        var start = s.utf8.index(s.utf8.startIndex, offsetBy: total - maxBytes)
        while start < s.utf8.endIndex, start.samePosition(in: s.unicodeScalars) == nil {
            start = s.utf8.index(after: start)
        }
        return String(s.unicodeScalars[start...])
    }

    func unknownToolMessage(_ name: String) -> String {
        if ToolCatalog.tool(named: name) != nil {
            let host = self.host.unavailableGroups.contains(ToolCatalog.tool(named: name)?.group ?? .system)
            return host
                ? "\(name) needs software this Mac does not have. \(self.host.summary)"
                : "\(name) is not enabled for this session. The project's tool settings in JoinerCode turn its group on."
        }
        let near = ToolGuide.suggestions(for: name, in: tools)
        return "Unknown tool: \(name)." + (near.isEmpty ? "" : " Did you mean \(near.joined(separator: ", "))?")
            + " Call joiner_help with a query to search."
    }

    // MARK: joiner_batch

    private struct BatchCapture: Sendable {
        var text: String
        var structured: JSONValue?
    }

    /// Runs an ordered list of tools in-process in a single MCP round-trip (sequentially with
    /// `$prev`/`$step.<alias>` + structured JSON path extraction, or concurrently with `parallel: true`).
    func runBatch(_ args: JSONValue) async -> ToolCallResult {
        if let problem = SchemaValidator.validate(args, against: ToolGuide.batch.inputSchema) {
            return .failure("Invalid arguments for joiner_batch: \(problem).")
        }
        guard let steps = args["steps"]?.arrayValue, !steps.isEmpty else {
            return .failure("joiner_batch requires a non-empty steps array.")
        }
        guard steps.count <= ToolGuide.maxBatchSteps else {
            return .failure("joiner_batch accepts at most \(ToolGuide.maxBatchSteps) steps (got \(steps.count)).")
        }
        let parallel = args["parallel"] == .bool(true)
        let stopOnError = args["stopOnError"] != .bool(false)
        let outputMode = args["output"]?.stringValue ?? (parallel ? "all" : "summary")

        if parallel {
            let results: [(index: Int, tool: String, result: ToolCallResult)] = await withTaskGroup(
                of: (Int, String, ToolCallResult).self
            ) { group in
                for (idx, step) in steps.enumerated() {
                    let stepNumber = idx + 1
                    let toolName = step["tool"]?.stringValue ?? ""
                    let rawArgs = step["arguments"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
                    group.addTask {
                        let res = await self.executeBatchStep(stepNumber: stepNumber, toolName: toolName, args: rawArgs)
                        return (stepNumber, toolName, res)
                    }
                }
                var collected: [(Int, String, ToolCallResult)] = []
                collected.reserveCapacity(steps.count)
                for await item in group { collected.append(item) }
                return collected.sorted { $0.0 < $1.0 }
            }
            let allOK = results.allSatisfy { $0.result.ok }
            return Self.formatBatchResult(results, totalRequested: steps.count, mode: outputMode, ok: allOK)
        }

        var prev = BatchCapture(text: "", structured: nil)
        var namedOutputs: [String: BatchCapture] = [:]
        var executed: [(index: Int, tool: String, result: ToolCallResult)] = []
        var anyFailed = false

        for (idx, step) in steps.enumerated() {
            let stepNumber = idx + 1
            let toolName = step["tool"]?.stringValue ?? ""
            let rawArgs = step["arguments"].flatMap { $0 == .null ? nil : $0 } ?? .object([:])
            let resolvedArgs = Self.substituteBatchRefs(rawArgs, prev: prev, steps: namedOutputs)
            let stepResult = await executeBatchStep(stepNumber: stepNumber, toolName: toolName, args: resolvedArgs)

            let capture = BatchCapture(text: Self.plainText(of: stepResult), structured: stepResult.structured)
            prev = capture
            namedOutputs[String(stepNumber)] = capture
            if let alias = step["as"]?.stringValue, !alias.isEmpty { namedOutputs[alias] = capture }
            executed.append((stepNumber, toolName, stepResult))

            if !stepResult.ok {
                anyFailed = true
                if stopOnError { break }
            }
        }

        return Self.formatBatchResult(executed, totalRequested: steps.count, mode: outputMode, ok: !anyFailed)
    }

    private func executeBatchStep(stepNumber: Int, toolName: String, args: JSONValue) async -> ToolCallResult {
        if toolName == ToolGuide.batchName || toolName == ToolGuide.callName {
            return .failure("Step \(stepNumber) (\(toolName)): nested \(toolName) is not allowed inside joiner_batch.")
        } else if toolName == ToolGuide.helpName {
            return await help(args)
        } else if let def = byName[toolName] {
            return await run(def, args)
        } else {
            return .failure("Step \(stepNumber): \(unknownToolMessage(toolName))")
        }
    }

    private static func plainText(of r: ToolCallResult) -> String {
        r.content.compactMap { block -> String? in
            if case .text(let s) = block { return s }
            return nil
        }.joined(separator: "\n")
    }

    /// Resolves a dotted/indexed JSON path like `simulators[0].udid` on a `JSONValue`.
    static func extractJSONPath(_ path: String, from root: JSONValue?) -> String? {
        guard var current = root, !path.isEmpty else { return nil }
        for rawSeg in path.split(separator: ".") {
            let seg = String(rawSeg)
            if let lb = seg.firstIndex(of: "["), let rb = seg.firstIndex(of: "]"), lb < rb {
                let key = String(seg[..<lb])
                if !key.isEmpty {
                    guard let next = current[key] else { return nil }
                    current = next
                }
                guard let idx = Int(seg[seg.index(after: lb)..<rb]),
                      let arr = current.arrayValue, idx >= 0, idx < arr.count else { return nil }
                current = arr[idx]
            } else {
                guard let next = current[seg] else { return nil }
                current = next
            }
        }
        switch current {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .null: return nil
        default: return current.jsonString
        }
    }

    /// Replaces `$prev.json.<path>`, `$step.<name>.json.<path>`, `$prev`, and `$step.<name>` inside string values.
    private static func substituteBatchRefs(_ value: JSONValue, prev: BatchCapture, steps: [String: BatchCapture]) -> JSONValue {
        switch value {
        case .string(let s):
            guard s.contains("$") else { return value }
            var out = s
            // First resolve structured JSON path tokens ($prev.json.<path> and $step.<key>.json.<path>).
            out = replaceJSONPathRefs(in: out, prefix: "$prev.json.", root: prev.structured)
            for (key, cap) in steps {
                out = replaceJSONPathRefs(in: out, prefix: "$step.\(key).json.", root: cap.structured)
            }
            // Then resolve whole-text tokens.
            if out.contains("$prev") { out = out.replacingOccurrences(of: "$prev", with: prev.text) }
            for (key, cap) in steps where out.contains("$step.\(key)") {
                out = out.replacingOccurrences(of: "$step.\(key)", with: cap.text)
            }
            return .string(out)
        case .array(let arr):
            return .array(arr.map { substituteBatchRefs($0, prev: prev, steps: steps) })
        case .object(let obj):
            return .object(obj.mapValues { substituteBatchRefs($0, prev: prev, steps: steps) })
        default:
            return value
        }
    }

    private static func replaceJSONPathRefs(in text: String, prefix: String, root: JSONValue?) -> String {
        guard root != nil, text.contains(prefix) else { return text }
        var out = ""
        var i = text.startIndex
        while let r = text[i...].range(of: prefix) {
            out += text[i..<r.lowerBound]
            var end = r.upperBound
            while end < text.endIndex {
                let c = text[end]
                if c.isLetter || c.isNumber || c == "_" || c == "." || c == "[" || c == "]" || c == "-" {
                    end = text.index(after: end)
                } else {
                    break
                }
            }
            let path = String(text[r.upperBound..<end])
            if let extracted = extractJSONPath(path, from: root) {
                out += extracted
            } else {
                out += text[r.lowerBound..<end]
            }
            i = end
        }
        out += text[i...]
        return out
    }

    private static func formatBatchResult(
        _ executed: [(index: Int, tool: String, result: ToolCallResult)],
        totalRequested: Int,
        mode: String,
        ok: Bool
    ) -> ToolCallResult {
        guard let last = executed.last else { return .failure("No steps executed.") }
        switch mode {
        case "last":
            return ToolCallResult(ok: ok, content: last.result.content)
        case "all":
            var blocks: [ContentBlock] = []
            for item in executed {
                let status = item.result.ok ? "ok" : "error"
                let text = plainText(of: item.result)
                blocks.append(.text("[\(item.index)/\(totalRequested)] \(item.tool) (\(status)):\n\(text)"))
                for b in item.result.content {
                    if case .image = b { blocks.append(b) }
                }
            }
            return ToolCallResult(ok: ok, content: blocks)
        default:
            // "summary": compact one-line status for earlier steps + full final step (text + images).
            var lines: [String] = []
            for item in executed.dropLast() {
                let text = plainText(of: item.result)
                let preview = ToolGuide.firstSentence(text.replacingOccurrences(of: "\n", with: " "), max: 120)
                let status = item.result.ok ? "ok" : "error"
                lines.append("[\(item.index)/\(totalRequested)] \(item.tool): \(status) (\(text.utf8.count) B)\(preview.isEmpty ? "" : " - \(preview)")")
            }
            let lastStatus = last.result.ok ? "ok" : "error"
            let lastText = plainText(of: last.result)
            lines.append("[\(last.index)/\(totalRequested)] \(last.tool) (\(lastStatus)):\n\(lastText)")
            var blocks: [ContentBlock] = [.text(lines.joined(separator: "\n"))]
            for b in last.result.content {
                if case .image = b { blocks.append(b) }
            }
            return ToolCallResult(ok: ok, content: blocks)
        }
    }

    // MARK: joiner_help

    func help(_ a: JSONValue) async -> ToolCallResult {
        if let name = a["skill"]?.stringValue {
            guard let s = SkillPack.skill(named: name) else {
                return .failure("No skill named \(name). Skills: \(skills.map(\.name).joined(separator: ", ")).")
            }
            return .text(s.markdown)
        }
        if let name = a["tool"]?.stringValue {
            switch name {
            case ToolGuide.helpName: return .text(ToolGuide.detail(ToolGuide.help))
            case ToolGuide.callName: return .text(ToolGuide.detail(ToolGuide.call))
            case ToolGuide.batchName: return .text(ToolGuide.detail(ToolGuide.batch))
            default: break
            }
            guard let t = byName[name] else { return .failure(unknownToolMessage(name)) }
            return .text(ToolGuide.detail(t))
        }
        if let gname = a["group"]?.stringValue {
            guard let g = ToolGroup.named(gname) else {
                return .failure("No group named \(gname). Groups: \(ToolGroup.allCases.map(\.helpName).joined(separator: ", ")).")
            }
            let ts = tools.filter { $0.group == g }
            guard !ts.isEmpty else {
                return .failure(host.unavailableGroups.contains(g) ? "The \(g.helpName) tools need software this Mac does not have. \(host.summary)"
                                                                 : "No \(g.helpName) tools are enabled for this session.")
            }
            var text = "[\(g.helpName)] \(g.blurb)\n" + ts.map { "- \($0.name): \(ToolGuide.firstSentence($0.description))" }.joined(separator: "\n")
            if a["load"] == .bool(true), profile == .core {
                let added = state.withLock { s -> Bool in
                    guard !s.loadedGroups.contains(g) else { return false }
                    s.loadedGroups.insert(g)
                    s.pendingNotifications.append(JSONValue.object(["jsonrpc": .string("2.0"), "method": .string("notifications/tools/list_changed")]).encoded())
                    return true
                }
                text += added ? "\nLoaded into your tool list. If your client does not refresh tools, use joiner_call." : "\nAlready loaded."
            }
            return .text(text)
        }
        if let q = a["query"]?.stringValue, !q.trimmingCharacters(in: .whitespaces).isEmpty {
            let hits = ToolGuide.search(q, in: tools)
            let skillHits = skills.filter { s in
                q.lowercased().split(separator: " ").contains { w in w.count > 2 && (s.name + " " + s.description).lowercased().contains(w) }
            }
            guard !hits.isEmpty || !skillHits.isEmpty else { return .text("No tool matches \"\(q)\". Call joiner_help with no arguments for the full index.") }
            var lines = hits.map { ToolGuide.signature($0) + "\n  " + ToolGuide.firstSentence($0.description, max: 200) }
            if !skillHits.isEmpty { lines.append("Skills: " + skillHits.prefix(3).map(\.name).joined(separator: ", ")) }
            return .text(lines.joined(separator: "\n"))
        }
        let listed = Set(listedTools.map(\.name))
        var text = ToolGuide.index(tools: tools, listed: listed, skills: skills, host: host)
        if let devices = await liveDevices() { text += "\n" + devices }
        return .text(text)
    }

    /// Booted simulators and running emulators right now, from `sim_list` and `emu_list` (structured
    /// results), so the agent sees what exists without another call. Nil when neither tool is enabled
    /// or the daemon does not answer within `deviceProbeSeconds`.
    func liveDevices() async -> String? {
        let probes = [("sim_list", #"{"bootedOnly":true}"#), ("emu_list", "{}")].filter { byName[$0.0] != nil }
        guard !probes.isEmpty else { return nil }
        let backend = self.backend, timeout = deviceProbeSeconds
        // Each probe reports its index so the list reads in probe order (simulators, then emulators)
        // whichever answers first.
        let found: [String]? = await withTaskGroup(of: (Int, [String])?.self) { group in
            for (i, (name, args)) in probes.enumerated() {
                group.addTask {
                    let r = await backend.call(name: name, argumentsJSON: args)
                    guard r.ok, let s = r.structured else { return (i, []) }
                    if name == "sim_list" {
                        return (i, (s["simulators"]?.arrayValue ?? []).compactMap { d in
                            guard let u = d["udid"]?.stringValue else { return nil }
                            return "\(d["name"]?.stringValue ?? "Simulator") \(u) (ios)"
                        })
                    }
                    return (i, (s["running"]?.arrayValue ?? []).compactMap { d in
                        guard d["emulator"] != .bool(false), d["state"]?.stringValue == "device", let serial = d["serial"]?.stringValue else { return nil }
                        return "\(serial) (android)"
                    })
                }
            }
            group.addTask { try? await Task.sleep(for: .seconds(timeout)); return nil }
            var byProbe = [[String]](repeating: [], count: probes.count)
            var pending = probes.count
            for await r in group {
                guard let (i, devices) = r else { group.cancelAll(); return nil }
                byProbe[i] = devices
                pending -= 1
                if pending == 0 { group.cancelAll(); break }
            }
            return byProbe.flatMap { $0 }
        }
        guard let found else { return nil }
        return found.isEmpty ? "Booted now: none. sim_boot or emu_boot starts one."
                             : "Booted now: " + found.joined(separator: "; ") + ". Pass the udid or serial as device."
    }

    // MARK: Resources and prompts (the skill pack)

    static func resourceURI(_ s: Skill) -> String { "joiner://skill/\(s.name)" }

    static func resourceEntry(_ s: Skill) -> JSONValue {
        .object(["uri": .string(resourceURI(s)), "name": .string(s.name), "title": .string(s.name),
                 "description": .string(s.description), "mimeType": .string("text/markdown")])
    }

    static func promptEntry(_ s: Skill) -> JSONValue {
        .object(["name": .string(s.name), "title": .string(s.name), "description": .string(s.description), "arguments": .array([])])
    }

    private func readResource(id: JSONValue, params: JSONValue) -> Data {
        guard let uri = params["uri"]?.stringValue,
              let s = skills.first(where: { Self.resourceURI($0) == uri }) ?? SkillPack.all.first(where: { Self.resourceURI($0) == uri }) else {
            return Self.error(id: id, code: -32002, "Resource not found")
        }
        return Self.result(id: id, .object(["contents": .array([.object([
            "uri": .string(uri), "mimeType": .string("text/markdown"), "text": .string(s.markdown)])])]))
    }

    private func getPrompt(id: JSONValue, params: JSONValue) -> Data {
        guard let name = params["name"]?.stringValue, let s = SkillPack.skill(named: name) else {
            return Self.error(id: id, code: MCPError.invalidParams, "Unknown prompt. Prompts: \(skills.map(\.name).joined(separator: ", ")).")
        }
        return Self.result(id: id, .object([
            "description": .string(s.description),
            "messages": .array([.object(["role": .string("user"), "content": .object([
                "type": .string("text"), "text": .string("Follow this JoinerCode workflow for the task at hand.\n\n" + s.markdown)])])]),
        ]))
    }

    // MARK: Encoding helpers

    static func toolResult(_ r: ToolCallResult) -> JSONValue {
        let r = capped(r)
        var o: [String: JSONValue] = ["content": .array(r.content.map(\.json)), "isError": .bool(!r.ok)]
        if r.ok, let s = r.structured { o["structuredContent"] = s }
        return .object(o)
    }

    static func idKey(_ id: JSONValue) -> String { id.jsonString }

    static func result(id: JSONValue, _ result: JSONValue) -> Data {
        JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]).encoded()
    }

    static func error(id: JSONValue, code: Int, _ message: String) -> Data {
        JSONValue.object([
            "jsonrpc": .string("2.0"), "id": id,
            "error": .object(["code": .int(code), "message": .string(message)]),
        ]).encoded()
    }
}
