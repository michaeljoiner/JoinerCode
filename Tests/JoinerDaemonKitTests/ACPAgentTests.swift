import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// Collects a driver's events so a test can wait for one.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [DriverEvent] = []
    private var task: Task<Void, Never>?

    init(_ driver: any ChatDriver) {
        let stream = driver.events
        task = Task { [weak self] in for await e in stream { self?.add(e) } }
    }
    private func add(_ e: DriverEvent) { lock.lock(); store.append(e); lock.unlock() }
    deinit { task?.cancel() }

    var all: [DriverEvent] { lock.lock(); defer { lock.unlock() }; return store }

    func wait<T: Sendable>(timeout: TimeInterval = 5, _ match: @Sendable (DriverEvent) -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for e in all { if let v = match(e) { return v } }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    func started() async -> String? { await wait { if case .started(let t) = $0 { return t }; return nil } }
    func turnCompleted(timeout: TimeInterval = 5) async -> Bool {
        await wait(timeout: timeout) { if case .turnCompleted = $0 { return true }; return nil } ?? false
    }
    func permission() async -> ChatControlRequest? {
        await wait { if case .permissionRequest(let r, _) = $0 { return r }; return nil }
    }
    var turns: [ReadableTurn] { all.compactMap { if case .turn(let t) = $0 { return t }; return nil } }
}

/// The real `ACPDriver` over `PipeProcess`, against `FakeACPAgent`.
@Suite(.serialized) struct ACPAgentTests {
    @Test func startsAndStreamsToASettledTurn() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        #expect(await events.started() == "fake-1")
        try driver.sendUserMessage("Say hello")
        #expect(await events.turnCompleted())
        let deltas = events.all.compactMap { e -> String? in if case .textDelta(_, _, let d) = e { return d }; return nil }
        #expect(deltas == ["Hello"])
        #expect(events.all.contains { if case .thinkingDelta(_, _, "Thinking") = $0 { return true }; return false })
        // The tool call keeps its title through the updates and ends settled, with its diff and file.
        let last = try #require(events.turns.last { $0.id == "call-1" })
        #expect(last.text == "Edit a.txt" && last.tool == "edit" && last.streaming == nil && !last.failed)
        #expect(last.call?.path == "/tmp/fake/a.txt")
        #expect(last.call?.patch?.first?.lines.contains("+three") == true)
        #expect(last.call?.patch?.first?.lines.contains("-two") == true)
        let caps = driver.capabilities
        #expect(caps.images && caps.liveModel && caps.compact && caps.resume)
        // No client file access is offered.
        let initialize = try #require(agent.sent("initialize").first)
        #expect(initialize.contains(#""readTextFile":false"#) && initialize.contains(#""writeTextFile":false"#))
        await driver.stopAndWait(grace: 2)
    }

    @Test func toolCallContentReachesTheDriverTurnSource() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        try driver.sendUserMessage("Edit it")
        #expect(await events.turnCompleted())
        await driver.stopAndWait(grace: 2)

        let dir = agent.dir.appending(path: "turns")
        let q = DispatchQueue(label: "test.acp.source")
        let src = DriverTurnSource(sessionID: "s1", directory: dir, queue: q)
        let turns = events.turns
        q.sync {
            src.load()
            src.apply(turns)
            // An update that carries no details does not wipe the diff already shown.
            src.apply([ReadableTurn(id: "call-1", kind: .tool, text: "Edit a.txt", tool: "edit")])
            src.stop()
        }
        let again = DriverTurnSource(sessionID: "s1", directory: dir, queue: q)
        q.sync { again.load() }
        let saved = q.sync { again.log.turn("call-1") }
        #expect(saved?.call?.path == "/tmp/fake/a.txt")
        #expect(saved?.call?.patch?.isEmpty == false)
    }

    @Test func aPermissionRequestCanBeAllowed() async throws {
        var scenario = FakeACPAgent.Scenario()
        scenario.permission = true
        let agent = try FakeACPAgent(scenario)
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        try driver.sendUserMessage("Create probe.txt")
        let req = try #require(await events.permission())
        #expect(req.toolName == "Write probe.txt" && req.suggestionsJSON != nil)
        try driver.replyPermission(requestID: req.requestID, allow: true, updatedInputJSON: nil, message: nil)
        #expect(await events.turnCompleted())
        #expect(await agent.waitForLine { $0.contains(#""optionId":"allow-once""#) } != nil)
        #expect(events.turns.last { $0.id == "call-1" }?.failed == false)
        await driver.stopAndWait(grace: 2)
    }

    @Test func aPermissionRequestCanBeDenied() async throws {
        var scenario = FakeACPAgent.Scenario()
        scenario.permission = true
        let agent = try FakeACPAgent(scenario)
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        try driver.sendUserMessage("Create probe.txt")
        let req = try #require(await events.permission())
        try driver.replyPermission(requestID: req.requestID, allow: false, updatedInputJSON: nil, message: nil)
        #expect(await events.turnCompleted())
        #expect(await agent.waitForLine { $0.contains(#""optionId":"reject-once""#) } != nil)
        #expect(events.turns.last { $0.id == "call-1" }?.failed == true)
        await driver.stopAndWait(grace: 2)
    }

    @Test func theModelIsSetAfterSessionNewAndTheModeOnlyWhenGiven() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver(options: ACPLaunchOptions(model: "gemini-4-hydrogen-low"))
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        let setModel = await agent.waitForLine { $0.contains(#""method":"session/set_model""#) }
        #expect(setModel?.contains(#""modelId":"gemini-4-hydrogen-low""#) == true)
        // The model call goes before anything the daemon sends once the session has started.
        try driver.sendUserMessage("hi")
        #expect(await events.turnCompleted())
        let methods = agent.received.compactMap { l in ["session/new", "session/set_model", "session/prompt"].first { l.contains("\"method\":\"\($0)\"") } }
        #expect(methods == ["session/new", "session/set_model", "session/prompt"])
        #expect(agent.sent("session/set_mode").isEmpty)
        await driver.stopAndWait(grace: 2)

        let agent2 = try FakeACPAgent()
        defer { agent2.remove() }
        let withMode = agent2.driver(options: ACPLaunchOptions(mode: "plan"))
        let events2 = Events(withMode)
        try withMode.start()
        _ = await events2.started()
        let setMode = await agent2.waitForLine { $0.contains(#""method":"session/set_mode""#) }
        #expect(setMode?.contains(#""modeId":"plan""#) == true)
        #expect(agent2.sent("session/set_model").isEmpty)
        await withMode.stopAndWait(grace: 2)
    }

    @Test func mcpServersCarryEveryJoinerVariable() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let joiner: [String: String] = [
            "JOINER_SESSION_ID": "s-42", "JOINER_SOCKET": "/tmp/joiner.sock", "JOINER_SESSION_TOKEN": "tok",
            "JOINER_TOOLS": "browser,ios", "JOINER_ROLE": "worker", "JOINER_TOOL_PROFILE": "core",
        ]
        let server = ACPMCPServer(name: "joiner", command: "/opt/joiner", args: ["mcp", "--session", "s-42"])
        let driver = agent.driver(options: ACPLaunchOptions(mcpServers: [server]),
                                  environment: FakeACPAgent.environment(joiner.merging(["OTHER": "x"]) { a, _ in a }))
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        let line = try #require(agent.sent("session/new").first)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let servers = try #require((obj["params"] as? [String: Any])?["mcpServers"] as? [[String: Any]])
        #expect(servers.count == 1)
        #expect(servers.first?["command"] as? String == "/opt/joiner")
        #expect(servers.first?["args"] as? [String] == ["mcp", "--session", "s-42"])
        let env = (servers.first?["env"] as? [[String: String]]) ?? []
        var pairs: [String: String] = [:]
        for e in env { if let n = e["name"], let v = e["value"] { pairs[n] = v } }
        #expect(pairs == joiner)
        await driver.stopAndWait(grace: 2)

        // No servers given (agy with the JoinerCode plugin, OpenCode with its config document): an empty list.
        let agent2 = try FakeACPAgent()
        defer { agent2.remove() }
        let bare = agent2.driver(environment: FakeACPAgent.environment(joiner))
        let events2 = Events(bare)
        try bare.start()
        _ = await events2.started()
        #expect(agent2.sent("session/new").first?.contains(#""mcpServers":[]"#) == true)
        await bare.stopAndWait(grace: 2)
    }

    @Test func usageAndCommandsUpdateTheDriver() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        let changed = await events.wait { if case .capabilitiesChanged = $0 { return true }; return nil }
        #expect(changed == true)
        #expect(driver.capabilities.compact)
        try driver.sendUserMessage("hi")
        #expect(await events.turnCompleted())
        let context = events.all.compactMap { e -> ChatStreamUsage? in
            if case .usage(let u) = e, u.contextTokens != nil { return u }; return nil
        }
        #expect(context.last?.contextTokens == 1200 && context.last?.contextWindow == 1_048_576)
        // Compact is the agent's own command, sent as a prompt.
        try driver.compact()
        #expect(await agent.waitForLine { $0.contains(#""text":"/compact""#) } != nil)
        await driver.stopAndWait(grace: 2)
    }

    @Test func setModelSendsTheRightCall() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        try driver.setModel("claude-sonnet-5-5-low", effort: nil)
        #expect(await agent.waitForLine { $0.contains(#""modelId":"claude-sonnet-5-5-low""#) } != nil)
        // A family plus a level the agent lists as one id.
        try driver.setModel("gemini-4-neon", effort: "medium")
        #expect(await agent.waitForLine { $0.contains(#""modelId":"gemini-4-neon-medium""#) } != nil)
        // A level alone goes through the thought level option.
        try driver.setModel(nil, effort: "xhigh")
        let level = await agent.waitForLine { $0.contains(#""method":"session/set_config_option""#) }
        #expect(level?.contains(#""configId":"thought_level""#) == true && level?.contains(#""value":"xhigh""#) == true)
        #expect(throws: ChatDriverError.self) { try driver.setModel("no-such-model", effort: nil) }
        await driver.stopAndWait(grace: 2)
    }

    @Test func aMissingLoginIsAnAuthFailure() async throws {
        var scenario = FakeACPAgent.Scenario()
        scenario.authRequired = true
        let agent = try FakeACPAgent(scenario)
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        let failure = await events.wait { e -> String? in
            if case .failed(.auth, let m) = e { return m }; return nil
        }
        #expect(failure == "Authentication required")
        await driver.stopAndWait(grace: 2)
    }

    @Test func noAnswerToInitializeIsAStartFailure() async throws {
        var scenario = FakeACPAgent.Scenario()
        scenario.silentInitialize = true
        let agent = try FakeACPAgent(scenario)
        defer { agent.remove() }
        let driver = agent.driver(deadlines: ACPReplyDeadlines(initialize: 0.3, session: 0.3))
        let events = Events(driver)
        try driver.start()
        let failed = await events.wait { e -> Bool? in if case .failed(.startFailed, _) = e { return true }; return nil }
        #expect(failed == true)
        // The process is stopped, so the session ends.
        let exited = await events.wait { e -> Bool? in if case .exited = e { return true }; return nil }
        #expect(exited == true)
    }

    @Test func anUnknownAgentRequestGetsMethodNotFound() async throws {
        var scenario = FakeACPAgent.Scenario()
        scenario.fileRequest = true
        let agent = try FakeACPAgent(scenario)
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        let reply = await agent.waitForLine { $0.contains(#""id":901"#) }
        #expect(reply?.contains("-32601") == true)
        await driver.stopAndWait(grace: 2)
    }

    @Test func reopeningUsesSessionResume() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver(options: ACPLaunchOptions(mcpServers: [ACPMCPServer(name: "joiner", command: "/opt/joiner")]),
                                  resumeSessionID: "old-1")
        let events = Events(driver)
        try driver.start()
        #expect(await events.started() == "old-1")
        let resume = try #require(agent.sent("session/resume").first)
        #expect(resume.contains(#""sessionId":"old-1""#) && resume.contains(#""command":"/opt/joiner""#))
        #expect(agent.sent("session/new").isEmpty && agent.sent("session/load").isEmpty)
        await driver.stopAndWait(grace: 2)
    }

    @Test func stoppingClosesTheSession() async throws {
        let agent = try FakeACPAgent()
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        await driver.stopAndWait(grace: 2)
        #expect(agent.sent("session/close").first?.contains(#""sessionId":"fake-1""#) == true)
    }

    @Test func capabilitiesCanBeReadWhileUpdatesStreamIn() async throws {
        var scenario = FakeACPAgent.Scenario()
        scenario.flood = 400
        let agent = try FakeACPAgent(scenario)
        defer { agent.remove() }
        let driver = agent.driver()
        let events = Events(driver)
        try driver.start()
        _ = await events.started()
        try driver.sendUserMessage("go")
        let reader = Task.detached {
            var reads = 0
            while !Task.isCancelled {
                _ = driver.capabilities
                _ = driver.permissionModes
                _ = driver.stderrTail
                reads += 1
                await Task.yield()
            }
            return reads
        }
        #expect(await events.turnCompleted(timeout: 30))
        reader.cancel()
        #expect(await reader.value > 0)
        let chunks = events.all.filter { if case .textDelta = $0 { return true }; return false }.count
        #expect(chunks == 401)
        await driver.stopAndWait(grace: 2)
    }
}

/// The parser's model choice and error handling, without a process.
@Suite struct ACPParserV3Tests {
    private func line(_ s: String) -> Data { Data(s.utf8) }

    private func readyParser() -> ACPProtocolParser {
        var p = ACPProtocolParser()
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s","models":{"availableModels":[{"modelId":"gemini-4-neon-high"},{"modelId":"gemini-4-neon-low"}],"currentModelId":"gemini-4-neon-high"},"configOptions":[{"id":"model","options":[{"value":"gemini-4-neon"},{"value":"opencode/big-pickle"}]},{"id":"thought_level","options":[{"value":"low"},{"value":"high"}]}]}}"#))
        return p
    }

    @Test func modelCallsFollowWhatTheAgentListed() {
        let p = readyParser()
        #expect(p.capabilities.liveModel)
        #expect(p.modelCalls(model: "gemini-4-neon-low", effort: nil) == [.init(method: "session/set_model", key: "modelId", value: "gemini-4-neon-low")])
        #expect(p.modelCalls(model: "gemini-4-neon", effort: "high") == [.init(method: "session/set_model", key: "modelId", value: "gemini-4-neon-high")])
        #expect(p.modelCalls(model: "opencode/big-pickle", effort: "low") == [
            .init(method: "session/set_config_option", key: "model", value: "opencode/big-pickle"),
            .init(method: "session/set_config_option", key: "thought_level", value: "low"),
        ])
        #expect(p.modelCalls(model: "missing", effort: nil) == nil)
        #expect(p.modelCalls(model: nil, effort: nil) == [])
    }

    @Test func anAgentWithoutModelsHasNoLiveModel() {
        var p = ACPProtocolParser()
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}"#))
        #expect(!p.capabilities.liveModel)
    }

    @Test func errorsAreToldApartByTheRequest() {
        var p = ACPProtocolParser()
        p.note(id: 5, method: "session/prompt")
        #expect(p.parseLine(line(#"{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"quota"}}"#))
                == .events([.error(message: "quota", retryAfter: nil), .turnCompleted]))
        p.note(id: 6, method: "session/prompt")
        #expect(p.parseLine(line(#"{"jsonrpc":"2.0","id":6,"error":{"code":-32000,"message":"Authentication required"}}"#))
                == .events([.failed(kind: .auth, message: "Authentication required")]))
        p.note(id: 7, method: "session/new")
        #expect(p.parseLine(line(#"{"jsonrpc":"2.0","id":7,"error":{"code":-32603,"message":"boom"}}"#))
                == .events([.failed(kind: .startFailed, message: "boom")]))
        #expect(ACPProtocolParser.isAuthError(code: nil, message: "Gemini API key is missing or not configured."))
        #expect(!ACPProtocolParser.isAuthError(code: -32603, message: "rate limited"))
    }

    @Test func aToolUpdateWithoutATitleKeepsTheTitle() {
        var p = ACPProtocolParser()
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"t","title":"Run tests","kind":"execute","status":"pending","rawInput":{"command":"swift test"}}}}"#))
        guard case .events(let e)? = p.parseLine(line(#"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"t","status":"completed","content":[{"type":"content","content":{"type":"text","text":"All passed"}}]}}}"#)),
              case .turn(let t)? = e.first else { Issue.record("no turn"); return }
        #expect(t.text == "Run tests" && t.tool == "execute" && t.streaming == nil)
        #expect(t.call?.input == "swift test" && t.call?.output == "All passed")
    }

    @Test func toolImageContentEmitsImageAndRoundTripsThroughDriverTurnSource() {
        var p = ACPProtocolParser()
        let payload = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let json = #"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"shot1","title":"Screenshot","kind":"read","status":"completed","content":[{"type":"content","content":{"type":"image","mimeType":"image/png","data":"\#(payload)"}}]}}}"#
        guard case .events(let events)? = p.parseLine(line(json)) else { Issue.record("no events"); return }
        let imgEvent = events.compactMap { e -> (String, ReadableImageData)? in
            if case .image(let id, let data) = e { return (id, data) }; return nil
        }.first
        let turn = events.compactMap { e -> ReadableTurn? in
            if case .turn(let t) = e { return t }; return nil
        }.first
        #expect(imgEvent != nil)
        #expect(turn?.images?.count == 1)
        #expect(turn?.images?.first?.id == imgEvent?.0)
        #expect(turn?.images?.first?.width == 1 && turn?.images?.first?.height == 1)

        let src = DriverTurnSource(sessionID: "s-img", directory: nil, queue: DispatchQueue(label: "test"))
        if let (id, data) = imgEvent {
            src.storeImage(id: id, data: data)
            let loaded = src.imageLoader(id)?()
            #expect(loaded == data)
        }
    }
}
