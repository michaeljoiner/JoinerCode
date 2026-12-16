import Foundation
import JoinerProtocol

// Zero-dependency Swift 6 Agent Client Protocol (ACP) client over stdio JSON-RPC 2.0.
// Negotiates ACP v2 preview first with automatic fallback to ACP v1.
// Skips non-JSON preamble lines on stdout (such as `gemini --acp` startup notices).

/// One choice an ACP agent offers with a permission request.
public struct ACPPermissionOption: Sendable, Equatable {
    public var id: String
    public var name: String
    /// `allow_once`, `allow_always`, `reject_once` or `reject_always`.
    public var kind: String
    public init(id: String, name: String, kind: String) { self.id = id; self.name = name; self.kind = kind }
}

public enum ACPProtocolVersion: Int, Codable, Sendable, Hashable {
    case v1 = 1
    case v2 = 2
}

/// Pure, testable ACP JSON-RPC frame encoder and stream decoder (v2 preview + v1 fallback).
public struct ACPProtocolParser: Sendable {
    public private(set) var negotiatedVersion: ACPProtocolVersion = .v2
    public private(set) var sessionID: String?
    public private(set) var capabilities: DriverCapabilities
    private var textOffsets: [String: Int] = [:]
    private var activeMessageIndex = 0
    /// The agent can reopen a session by id: `session/resume` (no history replayed) or `session/load` (replays it).
    public private(set) var canResume = false
    public private(set) var canLoad = false
    /// The agent saves and closes a session on `session/close`.
    public private(set) var canClose = false
    /// Modes the agent offers (`session/new`'s `modes`), and the one it is in.
    public private(set) var modeIDs: [String] = []
    public private(set) var currentMode: String?
    /// Models the agent lists (`session/new`'s `models`), and the one it uses.
    public private(set) var modelIDs: [String] = []
    public private(set) var currentModel: String?
    /// The values each select config option takes (`configOptions`: `model`, `thought_level`, `mode`...).
    public private(set) var configValues: [String: [String]] = [:]
    public private(set) var configCurrent: [String: String] = [:]
    /// Slash commands the agent offers (`available_commands_update`), without the slash.
    public private(set) var commands: [String] = []
    /// The request that reopens a session, and its id. History the agent replays for `session/load` is dropped.
    private var reopenRequestID: Int?
    private var reopenSessionID: String?
    private var reopenMethod: String?
    private var replaying = false
    /// What each open permission request offered, by request id.
    private var offered: [String: [ACPPermissionOption]] = [:]
    /// The method of each request sent and not answered yet, so an error can be told apart by what failed.
    private var pending: [Int: String] = [:]
    /// Tool calls still running, so an update that leaves out the title or the content keeps them.
    private var openTools: [String: ReadableTurn] = [:]

    public init() {
        self.capabilities = DriverCapabilities(
            streaming: true, thinking: true, approvals: true,
            questions: false, planning: true, subagents: true,
            checkpoints: true, interrupt: true, resume: true, steer: false
        )
    }

    /// Records that request `id` was sent for `method`. Call it for every request before writing it.
    public mutating func note(id: Int, method: String) { pending[id] = method }

    /// Builds an ACP `initialize` request negotiating v2 preview first (or v1 on fallback retry).
    /// No client file access is offered: agents use their own file tools, and nothing waits on a client read.
    public static func initializeRequest(id: Int, version: ACPProtocolVersion = .v2, clientVersion: String = "1.0.0") throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": [
                "protocolVersion": version.rawValue,
                "clientInfo": ["name": "joinercode", "version": clientVersion],
                "clientCapabilities": [
                    "fs": ["readTextFile": false, "writeTextFile": false],
                    "terminal": false,
                ],
            ],
        ])
    }

    /// `mcpServers` entries for `session/new` and the reopen requests. Every `JOINER_*` variable of
    /// `environment` goes into each server's `env` (an ACP agent need not pass its own environment on);
    /// a server's own value wins.
    public static func mcpServers(_ servers: [ACPMCPServer], environment: [String: String]) -> [[String: Any]] {
        let joiner = environment.filter { $0.key.hasPrefix("JOINER_") }
        return servers.map { s in
            let env = joiner.merging(s.env) { _, own in own }
            return [
                "name": s.name, "command": s.command, "args": s.args,
                "env": env.sorted { $0.key < $1.key }.map { ["name": $0.key, "value": $0.value] },
            ]
        }
    }

    public static func newSessionRequest(id: Int, cwd: String, mcpServers: [[String: Any]] = []) throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/new",
            "params": ["cwd": cwd, "mcpServers": mcpServers],
        ])
    }

    /// `session/resume` when the agent has it (nothing replayed), else `session/load`.
    public static func reopenRequest(id: Int, method: String, sessionID: String, cwd: String,
                                     mcpServers: [[String: Any]] = []) throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0", "id": id, "method": method,
            "params": ["sessionId": sessionID, "cwd": cwd, "mcpServers": mcpServers],
        ])
    }

    public static func setModeRequest(id: Int, sessionID: String, modeID: String) throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0", "id": id, "method": "session/set_mode",
            "params": ["sessionId": sessionID, "modeId": modeID],
        ])
    }

    public static func closeRequest(id: Int, sessionID: String) throws -> Data {
        try encodeLine(["jsonrpc": "2.0", "id": id, "method": "session/close", "params": ["sessionId": sessionID]])
    }

    /// One call that changes the model or the thought level.
    public struct ModelCall: Sendable, Equatable {
        /// `session/set_model` or `session/set_config_option`.
        public var method: String
        /// `modelId` for `set_model`; the config option's id for `set_config_option`.
        public var key: String
        public var value: String
    }

    /// The calls that put the session on `model` and `effort`, from what the agent listed: `set_model` when
    /// the id is one of its models (agy's ids carry the effort, `gemini-4-neon-high`), else the `model` config
    /// option; the effort through `thought_level` (or `effort`) unless the model id already took it.
    /// Nil when the agent lists no such model or level, so nothing would apply.
    public func modelCalls(model: String?, effort: String?) -> [ModelCall]? {
        var calls: [ModelCall] = []
        var effortTaken = false
        if let model, !model.isEmpty {
            if modelIDs.contains(model) {
                calls.append(ModelCall(method: "session/set_model", key: "modelId", value: model))
            } else if let effort, modelIDs.contains(model + "-" + effort) {
                calls.append(ModelCall(method: "session/set_model", key: "modelId", value: model + "-" + effort))
                effortTaken = true
            } else if configValues["model"]?.contains(model) == true {
                calls.append(ModelCall(method: "session/set_config_option", key: "model", value: model))
            } else {
                return nil
            }
        }
        if let effort, !effort.isEmpty, !effortTaken {
            guard let key = ["thought_level", "effort"].first(where: { configValues[$0]?.contains(effort) == true }) else {
                return calls.isEmpty ? nil : calls
            }
            calls.append(ModelCall(method: "session/set_config_option", key: key, value: effort))
        }
        return calls
    }

    public static func modelRequest(id: Int, sessionID: String, call: ModelCall) throws -> Data {
        let params: [String: Any] = call.method == "session/set_model"
            ? ["sessionId": sessionID, "modelId": call.value]
            : ["sessionId": sessionID, "configId": call.key, "value": call.value]
        return try encodeLine(["jsonrpc": "2.0", "id": id, "method": call.method, "params": params])
    }

    /// Marks `id` as the request reopening `sessionID`: its answer makes the session ready, and the history
    /// the agent replays before it is dropped. Returns the method to send.
    public mutating func beginReopen(id: Int, sessionID: String) -> String {
        reopenRequestID = id
        reopenSessionID = sessionID
        reopenMethod = canResume ? "session/resume" : "session/load"
        replaying = !canResume
        let method = reopenMethod ?? "session/load"
        pending[id] = method
        return method
    }

    public static func promptRequest(id: Int, sessionID: String, text: String) throws -> Data {
        try promptRequest(id: id, sessionID: sessionID, blocks: [["type": "text", "text": text]])
    }

    /// A prompt of content blocks: text, and `image` blocks (`mimeType`, base64 `data`).
    public static func promptRequest(id: Int, sessionID: String, blocks: [[String: String]]) throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/prompt",
            "params": ["sessionId": sessionID, "prompt": blocks],
        ])
    }

    public static func cancelNotification(sessionID: String) throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": ["sessionId": sessionID],
        ])
    }

    public static func permissionReply(requestID: String, optionID: String?, allow: Bool) throws -> Data {
        let idVal: Any = Int(requestID) ?? requestID
        let outcome: [String: Any] = allow
            ? ["outcome": "selected", "optionId": optionID ?? "allow_once"]
            : ["outcome": "cancelled"]
        return try encodeLine([
            "jsonrpc": "2.0",
            "id": idVal,
            "result": ["outcome": outcome],
        ])
    }

    /// The JSON-RPC "method not found" answer to a request the client does not serve (file access, terminals).
    public static func methodNotFound(id: Any, method: String) throws -> Data {
        try encodeLine([
            "jsonrpc": "2.0", "id": id,
            "error": ["code": -32601, "message": "Method not found: \(method)"],
        ])
    }

    /// The option to answer a request with. "Always" prefers `allow_always`; a deny prefers `reject_once`.
    /// Nil: nothing fits (the agent offered no such kind), and the caller cancels instead.
    public static func chooseOption(_ options: [ACPPermissionOption], allow: Bool, always: Bool) -> String? {
        let order: [String] = allow
            ? (always ? ["allow_always", "allow_once"] : ["allow_once", "allow_always"])
            : ["reject_once", "reject_always"]
        for kind in order { if let o = options.first(where: { $0.kind == kind }) { return o.id } }
        return nil
    }

    /// The answer to the open request `requestID`, using what the agent offered.
    public mutating func permissionReply(requestID: String, allow: Bool, always: Bool) throws -> Data {
        let options = offered.removeValue(forKey: requestID) ?? []
        let chosen = Self.chooseOption(options, allow: allow, always: always)
        // An agent that listed options but none of the kind wanted gets a cancel, never a wrong grant.
        if let chosen { return try Self.permissionReply(requestID: requestID, optionID: chosen, allow: true) }
        if options.isEmpty { return try Self.permissionReply(requestID: requestID, optionID: nil, allow: allow) }
        return try Self.permissionReply(requestID: requestID, optionID: nil, allow: false)
    }

    /// True for an error that means the agent has no usable login (ACP's `auth_required` is -32000;
    /// agy 1.5.27 answers `session/new` with "Authentication required", Gemini with "API key is missing").
    public static func isAuthError(code: Int?, message: String) -> Bool {
        let m = message.lowercased()
        if code == -32000 && m.contains("auth") { return true }
        return ["authentication required", "auth required", "not logged in", "login required", "please log in",
                "api key is missing", "unauthenticated", "unauthorized"].contains { m.contains($0) }
    }

    public enum ParsedAction: Sendable, Equatable {
        case retryInitializeV1
        case initialized(ACPProtocolVersion)
        case sessionReady(String)
        /// `session/resume` or `session/load` failed: the driver starts a new session instead.
        case reopenFailed(String)
        case events([DriverEvent])
        /// A line to write back at once (the answer to an agent request the client does not serve).
        case respond(Data)
        /// The agent answered `session/close`.
        case closed
    }

    /// Parses one raw stdout line from an ACP agent. Safely ignores non-JSON startup preamble lines.
    public mutating func parseLine(_ raw: Data) -> ParsedAction? {
        guard let brace = raw.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        // Ignore startup log lines that happen to contain `{` mid-sentence rather than starting a JSON object.
        let prefix = raw[..<brace]
        guard prefix.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { return nil }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(raw[brace...]))) as? [String: Any] else { return nil }

        if let method = obj["method"] as? String {
            let params = (obj["params"] as? [String: Any]) ?? [:]
            if let id = obj["id"] { return parseRequest(id: id, method: method, params: params) }
            guard method == "session/update", !replaying,
                  let update = params["update"] as? [String: Any],
                  let kind = update["sessionUpdate"] as? String else { return nil }
            let events = parseSessionUpdate(kind: kind, update: update)
            return events.isEmpty ? nil : .events(events)
        }

        let rid = obj["id"] as? Int
        let method = rid.flatMap { pending.removeValue(forKey: $0) }

        if let err = obj["error"] as? [String: Any] {
            return parseError(err, id: rid, method: method)
        }

        // The answer to the request reopening a session.
        if let rid, rid == reopenRequestID, let sid = reopenSessionID {
            reopenRequestID = nil; replaying = false
            readSession(obj["result"] as? [String: Any])
            sessionID = sid
            return .sessionReady(sid)
        }
        if method == "session/close" { return .closed }
        guard let result = obj["result"] as? [String: Any] else { return nil }
        if let pv = result["protocolVersion"] as? Int {
            negotiatedVersion = ACPProtocolVersion(rawValue: pv) ?? .v1
            if let caps = result["agentCapabilities"] as? [String: Any] {
                canLoad = (caps["loadSession"] as? Bool) == true
                let session = caps["sessionCapabilities"] as? [String: Any]
                canResume = session?["resume"] != nil
                canClose = session?["close"] != nil
                capabilities.resume = canLoad || canResume
                capabilities.images = ((caps["promptCapabilities"] as? [String: Any])?["image"] as? Bool) == true
            }
            return .initialized(negotiatedVersion)
        }
        if let sid = result["sessionId"] as? String {
            sessionID = sid
            readSession(result)
            return .sessionReady(sid)
        }
        if result["stopReason"] != nil {
            activeMessageIndex += 1
            textOffsets.removeAll(keepingCapacity: true)
            var events: [DriverEvent] = []
            if let u = result["usage"] as? [String: Any] {
                func n(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
                let cached = n("cachedReadTokens")
                var usage = ChatStreamUsage(inputTokens: max(0, n("inputTokens") - cached), outputTokens: n("outputTokens"),
                                            cacheReadTokens: cached, cacheCreationTokens: n("cachedWriteTokens"))
                if usage.inputTokens + usage.outputTokens + usage.cacheReadTokens > 0 {
                    usage.ledger = Self.ledgerUsage(u, model: currentModel)
                    events.append(.usage(usage))
                }
            }
            events.append(.turnCompleted)
            return .events(events)
        }
        // `set_config_option` answers with every option's current value.
        if result["configOptions"] != nil {
            return readConfig(result["configOptions"]) ? .events([.capabilitiesChanged]) : nil
        }
        return nil
    }

    private mutating func parseRequest(id: Any, method: String, params: [String: Any]) -> ParsedAction? {
        guard method == "session/request_permission" else {
            // File access and terminals are not offered (`initialize`); anything asked anyway gets a
            // "method not found" answer so the agent never waits on the client.
            return (try? Self.methodNotFound(id: id, method: method)).map { .respond($0) }
        }
        let reqID = "\(id)"
        let toolCall = updateToolTitle(params["toolCall"] as? [String: Any])
        let inputJSON = (try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) }
        let options = ((params["options"] as? [[String: Any]]) ?? []).compactMap { o -> ACPPermissionOption? in
            guard let id = o["optionId"] as? String, let kind = o["kind"] as? String else { return nil }
            return ACPPermissionOption(id: id, name: (o["name"] as? String) ?? id, kind: kind)
        }
        offered[reqID] = options
        var req = ChatControlRequest(requestID: reqID, subtype: "session/request_permission",
                                     toolName: toolCall, inputJSON: inputJSON)
        // "Always allow" is offered only when the agent has an option for it.
        if options.contains(where: { $0.kind == "allow_always" }) { req.suggestionsJSON = "[\"always\"]" }
        return .events([.permissionRequest(req, capability: .live)])
    }

    private mutating func parseError(_ err: [String: Any], id rid: Int?, method: String?) -> ParsedAction? {
        let msg = (err["message"] as? String) ?? "ACP error"
        let code = err["code"] as? Int
        if let rid, rid == reopenRequestID {
            reopenRequestID = nil; replaying = false
            if Self.isAuthError(code: code, message: msg) { return .events([.failed(kind: .auth, message: msg)]) }
            return .reopenFailed(msg)
        }
        // An error on the v2 initialize: fall back cleanly to ACP v1.
        if method == nil || method == "initialize",
           negotiatedVersion == .v2 && sessionID == nil && (msg.lowercased().contains("version") || code == -32602) {
            negotiatedVersion = .v1
            return .retryInitializeV1
        }
        let auth = Self.isAuthError(code: code, message: msg)
        switch method {
        case "initialize", "session/new", "session/resume", "session/load":
            return .events([.failed(kind: auth ? .auth : .startFailed, message: msg)])
        case "session/prompt":
            if auth { return .events([.failed(kind: .auth, message: msg)]) }
            // A refused prompt is a finished turn: the queue moves on.
            return .events([.error(message: msg, retryAfter: nil), .turnCompleted])
        case "session/set_model", "session/set_config_option":
            return .events([.error(message: "Couldn't change the model: \(msg)", retryAfter: nil)])
        case "session/close":
            return .closed
        default:
            if auth { return .events([.failed(kind: .auth, message: msg)]) }
            return .events([.error(message: msg, retryAfter: nil)])
        }
    }

    /// A prompt result's `usage` (this turn's tokens, ACP's session-usage RFD) for the usage ledger. Like the
    /// meter, `inputTokens` is taken to include the cache reads. `thoughtTokens` count as output only when
    /// `totalTokens` shows they are not in `outputTokens` already.
    static func ledgerUsage(_ u: [String: Any], model: String?) -> DriverLedgerUsage {
        func n(_ k: String) -> Int { max((u[k] as? NSNumber)?.intValue ?? 0, 0) }
        let input = n("inputTokens"), read = n("cachedReadTokens"), out = n("outputTokens"), thought = n("thoughtTokens")
        let separateThoughts = thought > 0 && n("totalTokens") >= input + out + thought
        let t = UsageTokens(requests: 1, input: max(input - read, 0), cacheWrite5m: n("cachedWriteTokens"), cacheRead: read,
                            output: out + (separateThoughts ? thought : 0))
        return DriverLedgerUsage(amount: .delta(t), model: model.flatMap { $0.isEmpty ? nil : $0 })
    }

    private mutating func readSession(_ result: [String: Any]?) {
        guard let result else { return }
        if let modes = result["modes"] as? [String: Any] {
            modeIDs = ((modes["availableModes"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
            currentMode = modes["currentModeId"] as? String
        }
        if let models = result["models"] as? [String: Any] {
            modelIDs = ((models["availableModels"] as? [[String: Any]]) ?? []).compactMap { $0["modelId"] as? String }
            currentModel = models["currentModelId"] as? String
        }
        _ = readConfig(result["configOptions"])
        capabilities.liveModel = !modelIDs.isEmpty || configValues["model"] != nil
    }

    /// Reads `configOptions`. True when what the driver can do changed.
    private mutating func readConfig(_ raw: Any?) -> Bool {
        guard let list = raw as? [[String: Any]] else { return false }
        for o in list {
            guard let id = o["id"] as? String else { continue }
            configValues[id] = ((o["options"] as? [[String: Any]]) ?? []).compactMap { $0["value"] as? String }
            if let v = o["currentValue"] as? String { configCurrent[id] = v }
        }
        if let mode = configCurrent["mode"], modeIDs.contains(mode) { currentMode = mode }
        let live = !modelIDs.isEmpty || configValues["model"] != nil
        defer { capabilities.liveModel = live }
        return live != capabilities.liveModel
    }

    private mutating func parseSessionUpdate(kind: String, update: [String: Any]) -> [DriverEvent] {
        switch kind {
        case "agent_message_chunk":
            var events: [DriverEvent] = []
            let itemID = "acp-msg-\(activeMessageIndex)"
            if let text = extractContentText(update["content"]) {
                let offset = textOffsets[itemID] ?? 0
                textOffsets[itemID] = offset + text.utf8.count
                events.append(.textDelta(itemID: itemID, offset: offset, delta: text))
            }
            let imgs = extractContentImages(update["content"], prefix: itemID)
            if !imgs.isEmpty {
                for img in imgs { events.append(.image(id: img.meta.id, data: img.data)) }
                let turn = ReadableTurn(id: itemID + "-img-\(imageCounter)", kind: .agent, text: "", at: Date(), images: imgs.map(\.meta))
                events.append(.turn(turn))
            }
            return events

        case "agent_thought_chunk":
            guard let text = extractContentText(update["content"]) else { return [] }
            let itemID = "acp-thought-\(activeMessageIndex)"
            let offset = textOffsets[itemID] ?? 0
            textOffsets[itemID] = offset + text.utf8.count
            return [.thinkingDelta(itemID: itemID, offset: offset, delta: text)]

        case "tool_call", "tool_call_update":
            let (turn, imgEvents) = toolTurn(update)
            return imgEvents + [.turn(turn)]

        case "current_mode_update":
            if let m = update["currentModeId"] as? String { currentMode = m }
            return []

        case "config_option_update":
            return readConfig(update["configOptions"]) ? [.capabilitiesChanged] : []

        case "usage_update":
            // The context meter: tokens in the window now, and its size. It carries no token counts (and a
            // running cost), so it adds nothing to the usage ledger; the prompt result's `usage` does.
            var usage = ChatStreamUsage()
            usage.contextTokens = (update["used"] as? NSNumber)?.intValue
            usage.contextWindow = (update["size"] as? NSNumber)?.intValue
            if let cost = update["cost"] as? [String: Any], (cost["currency"] as? String)?.uppercased() == "USD" {
                usage.costUSD = (cost["amount"] as? NSNumber)?.doubleValue
            }
            guard usage.contextTokens != nil || usage.contextWindow != nil || usage.costUSD != nil else { return [] }
            return [.usage(usage)]

        case "available_commands_update":
            commands = ((update["availableCommands"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
            let compact = commands.contains("compact")
            guard compact != capabilities.compact else { return [] }
            capabilities.compact = compact
            return [.capabilitiesChanged]

        case "plan":
            let entries = (update["entries"] as? [[String: Any]]) ?? []
            let summary = entries.compactMap { e -> String? in
                guard let c = e["content"] as? String else { return nil }
                let st = (e["status"] as? String) ?? "pending"
                return "[\(st)] \(c)"
            }.joined(separator: "\n")
            guard !summary.isEmpty else { return [] }
            let turn = ReadableTurn(id: "acp-plan-\(activeMessageIndex)", kind: .event, text: summary, at: Date())
            return [.turn(turn)]

        default:
            return []
        }
    }

    /// A tool call with what its update adds: the title and kind, the diff of an edit (`content` blocks of
    /// type `diff`: `path`, `oldText`, `newText`), text output, images, and the file it touches (`locations`).
    /// Fields an update leaves out keep their earlier values.
    private mutating func toolTurn(_ update: [String: Any]) -> (ReadableTurn, [DriverEvent]) {
        let callID = (update["toolCallId"] as? String) ?? UUID().uuidString
        var t = openTools[callID] ?? ReadableTurn(id: callID, kind: .tool, text: "", at: Date(), tool: "Tool", streaming: true)
        if let kind = update["kind"] as? String, !kind.isEmpty { t.tool = kind }
        if let title = update["title"] as? String, !title.isEmpty { t.text = title }
        if t.text.isEmpty { t.text = t.tool ?? "Tool" }
        var call = t.call ?? ReadableToolCall()
        if let raw = update["rawInput"] as? [String: Any] {
            for key in ["command", "cmd", "pattern", "query", "url"] {
                if let v = raw[key] as? String, !v.isEmpty { call.input = String(v.prefix(ToolSummary.maxInput)); break }
                if let v = raw[key] as? [String], !v.isEmpty { call.input = String(v.joined(separator: " ").prefix(ToolSummary.maxInput)); break }
            }
        }
        if let first = (update["locations"] as? [[String: Any]])?.first, let path = first["path"] as? String {
            call.path = path
        }
        var imgEvents: [DriverEvent] = []
        if let content = update["content"] as? [[String: Any]] {
            var hunks: [ReadablePatchHunk] = []
            var texts: [String] = []
            var imgs: [ReadableImage] = t.images ?? []
            for block in content {
                switch block["type"] as? String {
                case "diff":
                    if let path = block["path"] as? String, call.path == nil || hunks.isEmpty { call.path = path }
                    hunks += ToolSummary.patch(old: (block["oldText"] as? String) ?? "", new: (block["newText"] as? String) ?? "")
                case "content":
                    if let text = extractContentText(block["content"]) { texts.append(text) }
                    for extracted in extractContentImages(block["content"], prefix: callID) {
                        imgs.append(extracted.meta)
                        imgEvents.append(.image(id: extracted.meta.id, data: extracted.data))
                    }
                case "image":
                    for extracted in extractContentImages(block, prefix: callID) {
                        imgs.append(extracted.meta)
                        imgEvents.append(.image(id: extracted.meta.id, data: extracted.data))
                    }
                default:
                    break
                }
            }
            if !hunks.isEmpty { call.patch = ToolSummary.capped(hunks) }
            if !texts.isEmpty {
                let out = texts.joined(separator: "\n")
                call.truncated = out.count > ToolSummary.maxOutputChars ? true : nil
                call.output = String(out.prefix(ToolSummary.maxOutputChars))
            }
            if !imgs.isEmpty { t.images = imgs }
        }
        if call != ReadableToolCall() { t.call = call }
        let status = (update["status"] as? String) ?? (t.streaming == true ? "in_progress" : "completed")
        t.failed = status == "failed" || status == "error"
        let running = status == "in_progress" || status == "pending"
        t.streaming = running ? true : nil
        if running { openTools[callID] = t } else { openTools[callID] = nil }
        return (t, imgEvents)
    }

    private var imageCounter = 0

    private mutating func extractContentImages(_ content: Any?, prefix: String) -> [(meta: ReadableImage, data: ReadableImageData)] {
        let items: [[String: Any]]
        if let dict = content as? [String: Any] { items = [dict] }
        else if let arr = content as? [[String: Any]] { items = arr }
        else { return [] }
        var out: [(ReadableImage, ReadableImageData)] = []
        for item in items where (item["type"] as? String) == "image" {
            guard let base64 = item["data"] as? String, !base64.isEmpty else { continue }
            let mime = (item["mimeType"] as? String) ?? "image/png"
            imageCounter += 1
            let id = "acp-img-\(prefix)-\(imageCounter)"
            let size = ClaudeTurnParser.imageSize(base64: base64)
            let meta = ReadableImage(id: id, mediaType: mime, width: size?.0, height: size?.1)
            out.append((meta, ReadableImageData(mediaType: mime, data: base64)))
        }
        return out
    }

    private func extractContentText(_ content: Any?) -> String? {
        if let dict = content as? [String: Any], let text = dict["text"] as? String { return text }
        if let arr = content as? [[String: Any]] {
            let joined = arr.compactMap { $0["text"] as? String }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private func updateToolTitle(_ toolCall: [String: Any]?) -> String {
        (toolCall?["title"] as? String) ?? (toolCall?["kind"] as? String) ?? "Tool"
    }

    private static func encodeLine(_ obj: [String: Any]) throws -> Data {
        var d = try JSONSerialization.data(withJSONObject: obj)
        d.append(0x0A)
        return d
    }
}

/// How long `ACPDriver` waits for the answers that open a session before it reports `startFailed`.
struct ACPReplyDeadlines: Sendable {
    var initialize: TimeInterval = 15
    var session: TimeInterval = 30
    static let standard = ACPReplyDeadlines()
}

/// Live single-writer ACP stdio driver: Antigravity (`agy acp`), OpenCode (`opencode acp`, `opencode2 acp`),
/// Gemini CLI (`gemini --acp`) and other ACP agents.
///
/// Every read and write of `parser`, `nextID` and the other mutable state happens on `queue`; the public
/// entry points hop onto it with `queue.sync`, and the pipe's callbacks already run on it.
///
/// Checked live against agy 1.5.27, opencode 1.19.5 and opencode2 beta-19271 on 2026-12-09, with
/// `initialize`, `session/new` and setup calls only (no prompt reached a model):
/// 1. The ACP `sessionId` is agy's conversation id: `session/list` over ACP and `agy conversations list`
///    show the same UUIDs, so `agy --conversation <id>` opens a chat session's conversation. Antigravity may
///    be handed to a terminal (`ChatDriverKind.canHandoffToTerminal`).
/// 2. agy accepts a stdio entry in `mcpServers` although `mcpCapabilities` names only `http`: it started
///    the command with its `args` and the `env` given as `[{name, value}]` (and nothing else of ours).
/// 3. `session/set_model {sessionId, modelId}` takes agy's full ids (`gemini-4-hydrogen-low`, answer `{}`);
///    `session/set_config_option {sessionId, configId, value}` takes `model` (family, `gemini-4-neon`),
///    `thought_level` and `mode`, answers with every option's current value and sends
///    `config_option_update`. `session/set_mode` answers `{}` and sends `current_mode_update`.
///    `session/close` answers `{}`. An unknown method gets -32601.
/// 4. With a HOME that has no agy login, `session/new` and `session/prompt` answer
///    `{code: -32000, message: "Authentication required"}`; that is reported as `.failed(.auth)`. An account
///    HOME with its own login was not tried (it would mean reading the app's account folders).
/// 5. Not needed: the agy manifest injects no session instructions (`instructions: .none`).
/// 6. `opencode acp` and `opencode2 acp` both read `OPENCODE_CONFIG_CONTENT`: an MCP server in it was started
///    (marker file written) and its `model` became the session's current model. So OpenCode gets an empty
///    `mcpServers` and its model stays in the config document. `opencode acp` lists no `models` or `modes`,
///    only `configOptions` (`model`, `effort`, `mode`), so its model goes through `set_config_option`.
public final class ACPDriver: ChatDriver, @unchecked Sendable {
    public var capabilities: DriverCapabilities { queue.sync { parser.capabilities } }
    public let events: AsyncStream<DriverEvent>

    private let continuation: AsyncStream<DriverEvent>.Continuation
    private let queue = DispatchQueue(label: "joiner.driver.acp")
    private let pipe: PipeProcess
    private let cwd: String
    private let options: ACPLaunchOptions
    private let environment: [String: String]
    private let deadlines: ACPReplyDeadlines
    private var parser = ACPProtocolParser()
    private var framer = Data()
    private var framerHead = 0
    private var nextID = 1
    private let resumeSessionID: String?
    private var deadline: DispatchWorkItem?
    private var stderrBuffer = Data()
    private var closeWaiter: (id: Int, resume: @Sendable () -> Void)?
    /// The process has exited: nothing more is written to it.
    private var exited = false
    private static let stderrLimit = 4096

    public convenience init(executable: String, arguments: [String], environment: [String: String], cwd: String,
                            resumeSessionID: String? = nil) {
        self.init(executable: executable, arguments: arguments, environment: environment, cwd: cwd,
                  resumeSessionID: resumeSessionID, options: ACPLaunchOptions())
    }

    /// The launcher's spec: its arguments and working folder, and `spec.acp` for what goes over the protocol.
    /// `executable` and `environment` are the resolved values the daemon launches with.
    public convenience init(spec: LaunchSpec, executable: String, environment: [String: String], resumeSessionID: String?) {
        self.init(executable: executable, arguments: spec.arguments, environment: environment, cwd: spec.cwd,
                  resumeSessionID: resumeSessionID, options: spec.acp ?? ACPLaunchOptions())
    }

    init(executable: String, arguments: [String], environment: [String: String], cwd: String,
         resumeSessionID: String?, options: ACPLaunchOptions, deadlines: ACPReplyDeadlines = .standard) {
        self.resumeSessionID = resumeSessionID
        self.options = options
        self.environment = environment
        self.deadlines = deadlines
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
        self.cwd = cwd
        self.pipe = PipeProcess(executable: executable, arguments: arguments, environment: environment,
                                currentDirectory: cwd, queue: queue)
    }

    public var stderrTail: String { queue.sync { String(decoding: stderrBuffer, as: UTF8.self) } }

    public func start() throws {
        try pipe.launch(
            onStdout: { [weak self] chunk in self?.handleStdout(chunk) },
            onStderr: { [weak self] chunk in self?.keepStderr(chunk) },
            onExit: { [weak self] code in
                guard let self else { return }
                self.exited = true
                self.deadline?.cancel(); self.deadline = nil
                self.finishClose()
                self.continuation.yield(.exited(exitCode: code))
                self.continuation.finish()
            }
        )
        let data = try queue.sync { () throws -> Data in
            let id = request("initialize")
            arm(deadlines.initialize, what: "its start request")
            return try ACPProtocolParser.initializeRequest(id: id, version: .v2)
        }
        try pipe.write(data)
    }

    public func sendUserMessage(_ text: String) throws {
        let images = queue.sync { options.promptAttachments && parser.capabilities.images }
        let blocks = [["type": "text", "text": text]] + (images ? imageBlocks(in: text) : [])
        let data = try queue.sync { () throws -> Data in
            guard let sid = parser.sessionID else {
                throw NSError(domain: "JoinerACP", code: 2, userInfo: [NSLocalizedDescriptionKey: "ACP session not initialized yet."])
            }
            return try ACPProtocolParser.promptRequest(id: request("session/prompt"), sessionID: sid, blocks: blocks)
        }
        try pipe.write(data)
    }

    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws {
        try replyPermission(requestID: requestID, allow: allow, updatedInputJSON: updatedInputJSON, message: message,
                            updatedPermissionsJSON: nil)
    }

    /// Answers with one of the options the agent offered: Allow, Allow always (`updatedPermissionsJSON` set) or Deny.
    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?,
                                updatedPermissionsJSON: String?) throws {
        let data = try queue.sync {
            try parser.permissionReply(requestID: requestID, allow: allow, always: updatedPermissionsJSON != nil)
        }
        try pipe.write(data)
    }

    public var permissionModes: [String] { queue.sync { parser.modeIDs } }

    public func setPermissionMode(_ mode: String) throws {
        let data: Data = try queue.sync {
            guard let sid = parser.sessionID, parser.modeIDs.contains(mode) else {
                throw ChatDriverError.unsupported("This agent has no mode called \(mode).")
            }
            return try ACPProtocolParser.setModeRequest(id: request("session/set_mode"), sessionID: sid, modeID: mode)
        }
        try pipe.write(data)
    }

    /// Switches the model and thought level live, with the calls `ACPProtocolParser.modelCalls` picks.
    public func setModel(_ model: String?, effort: String?) throws {
        let lines: [Data] = try queue.sync {
            guard let sid = parser.sessionID, parser.capabilities.liveModel else {
                throw ChatDriverError.unsupported("This agent can't change its model while it runs.")
            }
            guard let calls = parser.modelCalls(model: model, effort: effort) else {
                throw ChatDriverError.unsupported("This agent has no model called \(model ?? effort ?? "that").")
            }
            return try calls.map { try ACPProtocolParser.modelRequest(id: request($0.method), sessionID: sid, call: $0) }
        }
        for line in lines { try pipe.write(line) }
    }

    /// Sends the agent's own `/compact` command as a prompt, when it lists one.
    public func compact() throws {
        let data: Data = try queue.sync {
            guard let sid = parser.sessionID, parser.capabilities.compact else {
                throw ChatDriverError.unsupported("This agent can't compact from here.")
            }
            return try ACPProtocolParser.promptRequest(id: request("session/prompt"), sessionID: sid, text: "/compact")
        }
        try pipe.write(data)
    }

    public func interrupt() throws {
        guard let sid = queue.sync(execute: { parser.sessionID }) else { return }
        try pipe.write(try ACPProtocolParser.cancelNotification(sessionID: sid))
    }

    public func stop() {
        if let data = queue.sync(execute: { closeRequest() }) { try? pipe.write(data.line) }
        pipe.stop()
        continuation.finish()
    }

    /// Asks the agent to close the session (so agy saves the conversation), waits a moment for the answer,
    /// then stops the process.
    public func stopAndWait(grace: TimeInterval) async {
        if let close = queue.sync(execute: { closeRequest() }), (try? pipe.write(close.line)) != nil {
            let wait = min(grace, 3)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let once = OnceFlag()
                let resume: @Sendable () -> Void = { if once.claim() { cont.resume() } }
                queue.async { [weak self] in
                    guard let self else { resume(); return }
                    self.closeWaiter = (close.id, resume)
                    self.queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                        if self?.closeWaiter?.id == close.id { self?.finishClose() }
                    }
                }
            }
        }
        continuation.finish()
        await pipe.terminateAndWait(grace: grace)
    }

    // MARK: On queue

    /// A new request id, noted with its method.
    private func request(_ method: String) -> Int {
        let id = nextID
        nextID += 1
        parser.note(id: id, method: method)
        return id
    }

    private func closeRequest() -> (id: Int, line: Data)? {
        guard !exited, parser.canClose, let sid = parser.sessionID else { return nil }
        let id = request("session/close")
        return (try? ACPProtocolParser.closeRequest(id: id, sessionID: sid)).map { (id, $0) }
    }

    private func finishClose() {
        let w = closeWaiter
        closeWaiter = nil
        w?.resume()
    }

    /// One-shot timer for the answer that opens the session; cancelled by the answer. Nothing runs while idle.
    private func arm(_ seconds: TimeInterval, what: String) {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.deadline != nil else { return }
            self.deadline = nil
            self.continuation.yield(.failed(kind: .startFailed,
                                            message: "The agent didn't answer \(what) within \(Int(seconds)) seconds."))
            self.pipe.stop()
        }
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func disarm() {
        deadline?.cancel()
        deadline = nil
    }

    private func keepStderr(_ chunk: Data) {
        stderrBuffer.append(chunk)
        if stderrBuffer.count > Self.stderrLimit { stderrBuffer = Data(stderrBuffer.suffix(Self.stderrLimit)) }
    }

    private func write(_ data: Data?) {
        guard let data else { return }
        try? pipe.write(data)
    }

    private func handleStdout(_ chunk: Data) {
        if framerHead == framer.count {
            framer.removeAll(keepingCapacity: framer.count <= 262_144)
            framerHead = 0
        }
        framer.append(chunk)
        let base = framer.startIndex
        var start = base + framerHead
        let end = framer.endIndex
        while start < end, let nl = framer[start..<end].firstIndex(of: 0x0A) {
            if let action = parser.parseLine(Data(framer[start..<nl])) {
                handleAction(action)
            }
            start = framer.index(after: nl)
        }
        framerHead = start - base
        if framerHead == framer.count {
            framer.removeAll(keepingCapacity: framer.count <= 262_144)
            framerHead = 0
        } else if framerHead >= framer.count / 2 && framerHead >= 4096 {
            framer = Data(framer[start..<end])
            framerHead = 0
        }
    }

    private func openSession() {
        let servers = ACPProtocolParser.mcpServers(options.mcpServers, environment: environment)
        if let resume = resumeSessionID, parser.canResume || parser.canLoad {
            let id = nextID
            nextID += 1
            let method = parser.beginReopen(id: id, sessionID: resume)
            write(try? ACPProtocolParser.reopenRequest(id: id, method: method, sessionID: resume, cwd: cwd, mcpServers: servers))
        } else {
            write(try? ACPProtocolParser.newSessionRequest(id: request("session/new"), cwd: cwd, mcpServers: servers))
        }
        arm(deadlines.session, what: "the request that opens its session")
    }

    /// Model, thought level and permission mode, right after the session opens and before the first prompt.
    private func applyLaunchOptions(sessionID sid: String) {
        if options.model != nil || options.effort != nil {
            if let calls = parser.modelCalls(model: options.model, effort: options.effort) {
                for c in calls { write(try? ACPProtocolParser.modelRequest(id: request(c.method), sessionID: sid, call: c)) }
            } else if parser.capabilities.liveModel, let model = options.model {
                continuation.yield(.error(message: "This agent has no model called \(model). It is using its default model.",
                                          retryAfter: nil))
            }
        }
        if let mode = options.mode, parser.modeIDs.contains(mode), mode != parser.currentMode {
            write(try? ACPProtocolParser.setModeRequest(id: request("session/set_mode"), sessionID: sid, modeID: mode))
        }
    }

    private func handleAction(_ action: ACPProtocolParser.ParsedAction) {
        switch action {
        case .retryInitializeV1:
            write(try? ACPProtocolParser.initializeRequest(id: request("initialize"), version: .v1))
            arm(deadlines.initialize, what: "its start request")
        case .initialized:
            disarm()
            openSession()
        case .reopenFailed(let message):
            continuation.yield(.error(message: "Couldn't reopen the earlier conversation (\(message)). Starting a new one.", retryAfter: nil))
            write(try? ACPProtocolParser.newSessionRequest(
                id: request("session/new"), cwd: cwd,
                mcpServers: ACPProtocolParser.mcpServers(options.mcpServers, environment: environment)))
            arm(deadlines.session, what: "the request that opens its session")
        case .sessionReady(let sid):
            disarm()
            applyLaunchOptions(sessionID: sid)
            continuation.yield(.started(threadID: sid))
        case .events(let list):
            for e in list {
                if case .failed = e {
                    disarm()
                }
                continuation.yield(e)
            }
        case .respond(let data):
            write(data)
        case .closed:
            finishClose()
        }
    }

    /// Image blocks for pictures the message names that sit in the attachments folder (pasted or dropped
    /// in the Reader), at most eight, each under `AttachmentUpload.maxBytes`. The folder's path has a space
    /// in it ("Application Support"), so names are found after each mention of the folder.
    private func imageBlocks(in text: String) -> [[String: String]] {
        let root = URL(fileURLWithPath: options.attachmentsDir ?? AttachmentFolder.url.path).standardizedFileURL.path + "/"
        let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
        let stops = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>`"))
        var seen: Set<String> = []
        var out: [[String: String]] = []
        var rest = text[...]
        while out.count < 8, let r = rest.range(of: root) {
            rest = rest[r.upperBound...]
            var name = String(rest.prefix { ch in !ch.unicodeScalars.contains { stops.contains($0) } })
            while let last = name.last, ".,;:)]}".contains(last) { name.removeLast() }
            let path = root + name
            guard !name.isEmpty, !name.contains(".."), seen.insert(path).inserted,
                  let mime = types[(name as NSString).pathExtension.lowercased()],
                  let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue,
                  size <= AttachmentUpload.maxBytes,
                  let data = FileManager.default.contents(atPath: path) else { continue }
            out.append(["type": "image", "mimeType": mime, "data": data.base64EncodedString()])
        }
        return out
    }
}

/// True the first time `claim` is called, false after.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
