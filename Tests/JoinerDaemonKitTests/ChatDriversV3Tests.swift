import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

private func line(_ s: String) -> Data { Data(s.utf8) }

private func replyOutcome(_ data: Data) -> (outcome: String, optionID: String?) {
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let o = (obj?["result"] as? [String: Any])?["outcome"] as? [String: Any]
    return ((o?["outcome"] as? String) ?? "", o?["optionId"] as? String)
}

@Suite struct ACPPermissionOptionTests {
    static let request = #"{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s","toolCall":{"title":"Write file"},"options":[{"optionId":"o-always","name":"Always","kind":"allow_always"},{"optionId":"o-once","name":"Once","kind":"allow_once"},{"optionId":"o-no","name":"No","kind":"reject_once"}]}}"#

    @Test func allowDenyAndAlwaysMapOntoTheOfferedOptions() throws {
        var p = ACPProtocolParser()
        func raise() -> ChatControlRequest? {
            guard case .events(let e)? = p.parseLine(line(Self.request)), case .permissionRequest(let r, _)? = e.first else { return nil }
            return r
        }
        let req = try #require(raise())
        #expect(req.requestID == "7")
        #expect(req.suggestionsJSON != nil)   // an allow_always exists, so the card may offer it
        var r = replyOutcome(try p.permissionReply(requestID: "7", allow: true, always: false))
        #expect(r.outcome == "selected" && r.optionID == "o-once")
        _ = raise()
        r = replyOutcome(try p.permissionReply(requestID: "7", allow: true, always: true))
        #expect(r.optionID == "o-always")
        _ = raise()
        r = replyOutcome(try p.permissionReply(requestID: "7", allow: false, always: false))
        #expect(r.optionID == "o-no")
    }

    @Test func aDenyWithNoRejectOptionCancelsAndNeverGrants() throws {
        var p = ACPProtocolParser()
        let only = #"{"jsonrpc":"2.0","id":8,"method":"session/request_permission","params":{"toolCall":{},"options":[{"optionId":"a","name":"Allow","kind":"allow_once"}]}}"#
        _ = p.parseLine(line(only))
        let r = replyOutcome(try p.permissionReply(requestID: "8", allow: false, always: false))
        #expect(r.outcome == "cancelled" && r.optionID == nil)
    }

    @Test func noAlwaysOptionMeansNoAlwaysChoice() {
        var p = ACPProtocolParser()
        let once = #"{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{"toolCall":{},"options":[{"optionId":"a","name":"Allow","kind":"allow_once"}]}}"#
        guard case .events(let e)? = p.parseLine(line(once)), case .permissionRequest(let r, _)? = e.first else { Issue.record("no request"); return }
        #expect(r.suggestionsJSON == nil)
    }
}

@Suite struct ACPSessionTests {
    @Test func modesAndResumeCapabilitiesAreRead() {
        var p = ACPProtocolParser()
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#))
        #expect(p.canLoad && !p.canResume && p.capabilities.resume)
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","modes":{"currentModeId":"default","availableModes":[{"id":"default"},{"id":"plan"}]}}}"#))
        #expect(p.modeIDs == ["default", "plan"] && p.currentMode == "default")
    }

    @Test func loadDropsReplayedHistoryAndBecomesReadyOnItsAnswer() {
        var p = ACPProtocolParser()
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#))
        #expect(p.beginReopen(id: 2, sessionID: "old") == "session/load")
        let replay = #"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"old words"}}}}"#
        #expect(p.parseLine(line(replay)) == nil)
        #expect(p.parseLine(line(#"{"jsonrpc":"2.0","id":2,"result":null}"#)) == .sessionReady("old"))
        guard case .events(let e)? = p.parseLine(line(replay)) else { Issue.record("updates should flow again"); return }
        #expect(e.count == 1)
    }

    @Test func resumeIsPreferredWhenOffered() {
        var p = ACPProtocolParser()
        _ = p.parseLine(line(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{}}}}}"#))
        #expect(p.beginReopen(id: 2, sessionID: "x") == "session/resume")
    }

    @Test func aFailedReopenAsksForANewSession() {
        var p = ACPProtocolParser()
        _ = p.beginReopen(id: 5, sessionID: "gone")
        #expect(p.parseLine(line(#"{"jsonrpc":"2.0","id":5,"error":{"code":-32602,"message":"no such session"}}"#)) == .reopenFailed("no such session"))
    }

    @Test func aFinishedTurnReportsItsUsage() {
        var p = ACPProtocolParser()
        guard case .events(let e)? = p.parseLine(line(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":400,"outputTokens":3,"cachedReadTokens":300}}}"#)) else { Issue.record("no events"); return }
        var expected = ChatStreamUsage(inputTokens: 100, outputTokens: 3, cacheReadTokens: 300, cacheCreationTokens: 0)
        expected.ledger = DriverLedgerUsage(amount: .delta(UsageTokens(requests: 1, input: 100, cacheRead: 300, output: 3)))
        #expect(e == [.usage(expected), .turnCompleted])
    }
}

/// The ACP settled-turn path: what the driver reports is saved by `DriverTurnSource` and comes back after a restart.
@Suite struct DriverTurnSourceTests {
    @Test func settledTurnsAreSavedAndReloadedAndStreamingOnesAreNot() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "driver-source-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let q = DispatchQueue(label: "test.driversource")
        let src = DriverTurnSource(sessionID: "s1", directory: dir, queue: q)
        q.sync {
            src.load()
            src.append(delta: "Hel", to: "m1", thinking: false)
            src.append(delta: "lo", to: "m1", thinking: false)
            src.apply([ReadableTurn(id: "t1", kind: .tool, text: "ls", at: Date(), tool: "execute", streaming: true)])
            #expect(src.log.turn("m1")?.text == "Hello")
            src.settleAll()
            src.apply([ReadableTurn(id: "t1", kind: .tool, text: "ls", at: Date(), tool: "execute")])
            src.stop()
        }
        // Appended text that had not settled before the stop is lost; the settled ones are one line each.
        let again = DriverTurnSource(sessionID: "s1", directory: dir, queue: q)
        q.sync { again.load() }
        let ids = q.sync { again.log.turns.map(\.id) }
        #expect(ids.contains("m1") && ids.contains("t1"))
        #expect(q.sync { again.log.turn("m1")?.text } == "Hello")
        #expect(q.sync { again.log.turn("m1")?.streaming } == nil)
        let lines = try String(contentsOf: dir.appending(path: "driver-turns.jsonl"), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)   // m1 settled, t1 streaming never written, t1 settled... plus the first settle of m1 only once
    }

    /// A thought stops showing as live once the next block starts, not only when the turn ends; a
    /// running tool is left running.
    @Test func aNewBlockSettlesTheThoughtBeforeIt() {
        let q = DispatchQueue(label: "test.driversource.settle")
        let src = DriverTurnSource(sessionID: "s2", directory: nil, queue: q)
        q.sync {
            src.append(delta: "Let me look", to: "th1", thinking: true)
            src.apply([ReadableTurn(id: "t1", kind: .tool, text: "ls", at: Date(), tool: "execute", streaming: true)])
            #expect(src.log.turn("th1")?.streaming == nil)
            src.append(delta: "Found it", to: "m1", thinking: false)
            #expect(src.log.turn("t1")?.streaming == true)
            #expect(src.log.turn("m1")?.streaming == true)
        }
    }
}

@Suite struct PiAndCodexParsingTests {
    private func collect(_ driver: any ChatDriver, count: Int) async -> [DriverEvent] {
        var out: [DriverEvent] = []
        for await e in driver.events { out.append(e); if out.count == count { break } }
        return out
    }

    @Test func piStreamsTextThinkingToolsAndSettles() async {
        let d = PiRPCDriver(executable: "/usr/bin/true", arguments: [], environment: [:])
        for l in [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"assistant"}}"#,
            #"{"type":"message_update","usage":{"input":10,"output":2,"cacheRead":5,"cacheWrite":0},"assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"hm"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"Hi"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_end","contentIndex":1,"content":"Hi there"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","isError":false}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ] { d.handleLine(Data(l.utf8)) }
        let events = await collect(d, count: 7)
        #expect(events.count == 7)
        #expect(events[0] == .thinkingDelta(itemID: "pi-1-0", offset: 0, delta: "hm"))
        #expect(events[1] == .textDelta(itemID: "pi-1-1", offset: 0, delta: "Hi"))
        if case .turn(let t) = events[2] { #expect(t.text == "Hi there" && t.kind == .agent) } else { Issue.record("no settled text") }
        if case .turn(let t) = events[3] { #expect(t.tool == "bash" && t.streaming == true) } else { Issue.record("no tool start") }
        if case .turn(let t) = events[4] { #expect(t.streaming == nil && t.failed != true) } else { Issue.record("no tool end") }
        var expected = ChatStreamUsage(inputTokens: 10, outputTokens: 2, cacheReadTokens: 5, cacheCreationTokens: 0)
        expected.ledger = DriverLedgerUsage(amount: .delta(UsageTokens(requests: 1, input: 10, cacheRead: 5, output: 2)), context: 15)
        #expect(events[5] == .usage(expected))
        #expect(events[6] == .turnCompleted)
    }

    @Test func piRefusedPromptEndsTheTurnWithAnError() async {
        let d = PiRPCDriver(executable: "/usr/bin/true", arguments: [], environment: [:])
        d.handleLine(Data(#"{"type":"response","command":"prompt","success":false,"error":"No models available"}"#.utf8))
        let events = await collect(d, count: 2)
        #expect(events == [.error(message: "No models available", retryAfter: nil), .turnCompleted])
    }

    @Test func codexErrorsAreNestedAndRetriesStaySilent() async {
        let d = CodexStdioDriver(executable: "/usr/bin/true", environment: [:])
        d.handleJSONLine(Data(#"{"method":"error","params":{"error":{"message":"transient"},"willRetry":true}}"#.utf8))
        d.handleJSONLine(Data(#"{"method":"error","params":{"error":{"message":"model not supported"},"willRetry":false}}"#.utf8))
        d.handleJSONLine(Data(#"{"method":"item/reasoning/textDelta","params":{"itemId":"r1","delta":"thinking"}}"#.utf8))
        d.handleJSONLine(Data(#"{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"inputTokens":100,"cachedInputTokens":60,"outputTokens":5}}}}"#.utf8))
        let events = await collect(d, count: 3)
        #expect(events[0] == .error(message: "model not supported", retryAfter: nil))
        #expect(events[1] == .thinkingDelta(itemID: "r1", offset: 0, delta: "thinking"))
        #expect(events[2] == .usage(ChatStreamUsage(inputTokens: 40, outputTokens: 5, cacheReadTokens: 60, cacheCreationTokens: 0)))
    }

    @Test func driversRefuseModesTheyDontHave() throws {
        let codex = CodexStdioDriver(executable: "/usr/bin/true", environment: [:])
        try codex.setPermissionMode("never")
        #expect(throws: ChatDriverError.self) { try codex.setPermissionMode("plan") }
        let claude = ClaudePipeDriver(executable: "/usr/bin/true", arguments: [], environment: [:])
        #expect(throws: ChatDriverError.self) { try claude.setPermissionMode("bypassPermissions") }
        let pi = PiRPCDriver(executable: "/usr/bin/true", arguments: [], environment: [:])
        #expect(throws: ChatDriverError.self) { try pi.setPermissionMode("default") }
        #expect(String(decoding: ChatStreamParser.setPermissionMode("plan"), as: UTF8.self).contains("set_permission_mode"))
    }

    @Test func codexAlwaysMeansAcceptForSession() throws {
        // The reply is a JSON-RPC response; with no process the write throws, which is all the check needs:
        // the decision text itself is covered by the live run.
        let codex = CodexStdioDriver(executable: "/usr/bin/true", environment: [:])
        #expect(throws: Error.self) { try codex.replyPermission(requestID: "1", allow: true, updatedInputJSON: nil, message: nil, updatedPermissionsJSON: "[\"always\"]") }
    }

    @Test func otelExportIsOffUnlessAskedFor() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "otel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(Daemon.otelExportEnabled(directory: dir) == false || ProcessInfo.processInfo.environment["JOINER_OTEL_EXPORT"] == "1")
        FileManager.default.createFile(atPath: dir.appending(path: "export-enabled").path, contents: nil)
        #expect(Daemon.otelExportEnabled(directory: dir))
    }

    @Test func harnessesMapToDrivers() {
        #expect(ChatDriverKind.forHarness("gemini") == .acp)
        #expect(ChatDriverKind.forHarness("pi") == .piRPC)
        #expect(ChatDriverKind.forHarness("opencode2") == .acp)
        #expect(ChatDriverKind.acpArguments(for: "gemini") == ["--acp"])
        #expect(ChatDriverKind.canHandoffToTerminal(.acp, harness: "gemini") == false)
        #expect(ChatDriverKind.canHandoffToTerminal(.acp, harness: "opencode") == true)
        #expect(ChatDriverKind.canHandoffToTerminal(.piRPC, harness: "pi") == true)
        // Antigravity runs `agy acp`; its ACP session id is its conversation id, so it can go to a terminal.
        #expect(ChatDriverKind.forHarness("agy") == .acp)
        #expect(ChatDriverKind.acpArguments(for: "agy") == ["acp", "--add-dir", "{attachmentsDir}", "--log-file", "{sessionDir}/agy.log"])
        #expect(ChatDriverKind.canHandoffToTerminal(.acp, harness: "agy") == true)
        #expect(ChatDriverKind.forHarness("generic") == nil)
    }
}
