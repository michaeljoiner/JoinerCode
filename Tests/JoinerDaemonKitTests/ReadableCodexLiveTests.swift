import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic app-server notifications in the shapes codex-cli 0.157.1 sends; no real conversation content.

@Suite struct CodexWebSocketTests {
    @Test func encodesMaskedTextFrame() {
        let f = CodexWebSocket.text("hi", maskKey: [1, 2, 3, 4])
        #expect(f == [0x81, 0x82, 1, 2, 3, 4, UInt8(ascii: "h") ^ 1, UInt8(ascii: "i") ^ 2])
    }

    @Test func encodesLongLengths() {
        let mid = CodexWebSocket.encode(opcode: 1, payload: [UInt8](repeating: 65, count: 300), maskKey: [0, 0, 0, 0])
        #expect(mid[1] == 0x80 | 126 && mid[2] == 1 && mid[3] == 44 && mid.count == 4 + 4 + 300)
        let big = CodexWebSocket.encode(opcode: 1, payload: [UInt8](repeating: 65, count: 70_000), maskKey: [0, 0, 0, 0])
        #expect(big[1] == 0x80 | 127 && big.count == 10 + 4 + 70_000)
    }

    @Test func decodesSplitAndFragmentedFrames() {
        var d = CodexWebSocket.Decoder()
        let whole: [UInt8] = [0x81, 5] + Array("hello".utf8)
        #expect(d.feed(Array(whole[0..<3])).isEmpty)
        #expect(d.feed(Array(whole[3...])) == [.text("hello")])
        // fragmented: "ab" + "cd", with a ping between
        let frames: [UInt8] = [0x01, 2] + Array("ab".utf8) + [0x89, 0] + [0x80, 2] + Array("cd".utf8)
        #expect(d.feed(frames) == [.ping([]), .text("abcd")])
    }

    @Test func decodesLongServerFrame() {
        var d = CodexWebSocket.Decoder()
        let body = String(repeating: "x", count: 1000)
        let f: [UInt8] = [0x81, 126, UInt8(1000 >> 8), UInt8(1000 & 0xFF)] + Array(body.utf8)
        #expect(d.feed(f) == [.text(body)])
    }

    @Test func roundTripsMaskedFrames() {
        var d = CodexWebSocket.Decoder()
        #expect(d.feed(CodexWebSocket.text("{\"a\":1}")) == [.text("{\"a\":1}")])
    }
}

@Suite struct CodexLiveOverlayTests {
    private func page(_ o: CodexLiveOverlay, rows: [String: (ReadableTurn, Bool)] = [:]) -> [ReadableTurn] {
        o.turns(row: { rows[$0] })
    }

    @Test func agentTextStreamsAndIsReplacedByItsRow() {
        var o = CodexLiveOverlay(threadID: "th")
        let r1 = o.apply(method: "item/started", params: ["threadId": "th", "item": ["type": "agentMessage", "id": "msg_1", "text": "", "phase": "commentary"]]); #expect(r1)
        #expect(page(o).isEmpty)   // empty text has no turn yet
        for d in ["I will", " run", " it."] {
            let r2 = o.apply(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "msg_1", "delta": d]); #expect(r2)
        }
        var t = page(o)
        #expect(t.count == 1 && t[0].id == "msg_1" && t[0].text == "I will run it." && t[0].streaming == true && t[0].kind == .agent)
        let r3 = o.apply(method: "item/completed", params: ["threadId": "th", "item": ["type": "agentMessage", "id": "msg_1", "text": "I will run it.", "phase": "commentary"]]); #expect(r3)
        t = page(o)
        #expect(t[0].streaming == nil)
        // the database holds it complete: the overlay lets go
        let row = ReadableTurn(id: "msg_1", kind: .agent, text: "I will run it.")
        o.settle(rowDone: { $0 == "msg_1" })
        #expect(o.isEmpty)
        _ = row
    }

    @Test func commandOutputStreamsIntoACallWithTheRightId() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/started", params: ["threadId": "th", "item": [
            "type": "commandExecution", "id": "exec-9", "command": "/bin/zsh -lc 'echo a'", "status": "inProgress",
            "commandActions": [["type": "unknown", "command": "echo a"]]]])
        _ = o.apply(method: "item/commandExecution/outputDelta", params: ["threadId": "th", "itemId": "exec-9", "delta": "one\n"])
        _ = o.apply(method: "item/commandExecution/outputDelta", params: ["threadId": "th", "itemId": "exec-9", "delta": "two\n"])
        let t = page(o)
        #expect(t.count == 1 && t[0].id == "exec-9" && t[0].tool == "Bash" && t[0].streaming == true)
        #expect(t[0].call?.input == "echo a")
        #expect(t[0].call?.output?.contains("two") == true)
    }

    @Test func joiningMidCommandKeepsTheRowsCommand() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/commandExecution/outputDelta", params: ["threadId": "th", "itemId": "exec-3", "delta": "n8\n"])
        let rowTurn = ReadableTurn(id: "exec-3", kind: .tool, text: "Running echo", tool: "Bash", call: ReadableToolCall(input: "echo x"))
        let t = page(o, rows: ["exec-3": (rowTurn, true)])
        #expect(t.count == 1 && t[0].call?.input == "echo x" && t[0].call?.output?.contains("n8") == true && t[0].streaming == true)
    }

    @Test func otherThreadsAreIgnored() {
        var o = CodexLiveOverlay(threadID: "th")
        let r4 = o.apply(method: "item/agentMessage/delta", params: ["threadId": "other", "itemId": "m", "delta": "x"]); #expect(!r4)
        #expect(o.isEmpty)
        let r5 = o.apply(method: "thread/tokenUsage/updated", params: ["threadId": "th"]); #expect(!r5)
    }

    @Test func aCompleteRowWinsOverALiveVersion() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "m", "delta": "abc"])
        let done = ReadableTurn(id: "m", kind: .agent, text: "abc")
        #expect(o.turns(row: { $0 == "m" ? (done, false) : nil }).isEmpty)
    }

    @Test func turnCompletedStopsStreamingAndDisconnectClears() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "m", "delta": "abc"])
        let r6 = o.apply(method: "turn/completed", params: ["threadId": "th", "turn": ["id": "t", "status": "completed"]]); #expect(r6)
        #expect(page(o).first?.streaming == nil)
        let fin = o.finishAll(); #expect(fin)
        let again = o.finishAll(); #expect(o.isEmpty && !again)
    }

    @Test func reasoningDeltasMakeAThoughtStep() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/started", params: ["threadId": "th", "item": ["type": "reasoning", "id": "rs_1", "summary": [String](), "content": [String]()]])
        _ = o.apply(method: "item/reasoning/summaryTextDelta", params: ["threadId": "th", "itemId": "rs_1", "delta": "Checking the file."])
        let t = page(o)
        #expect(t.first?.tool == "Thinking" && t.first?.call?.output == "Checking the file.")
    }

    @Test func overlayCapsItsSize() {
        var o = CodexLiveOverlay(threadID: "th")
        for i in 0..<(CodexLiveOverlay.maxEntries + 20) {
            _ = o.apply(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "m\(i)", "delta": "x"])
        }
        #expect(o.count == CodexLiveOverlay.maxEntries && !o.holds("m0") && o.holds("m\(CodexLiveOverlay.maxEntries + 19)"))
    }
}

@Suite struct CodexHistorySourceLiveTests {
    @Test func sourceAppliesLiveDeltasWithoutADatabase() {
        let src = CodexHistorySource(sessionID: "s", threadID: "th", dbPath: "/nonexistent/thread_history_1.sqlite",
                                     queue: DispatchQueue(label: "t"), onChange: { _ in })
        #expect(src.applyLive(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "m1", "delta": "Hello"]))
        let p = src.page(after: nil)
        #expect(p.turns.map(\.text) == ["Hello"] && p.turns.first?.streaming == true)
        // a client that already has it asks from it and gets the next text
        _ = src.applyLive(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "m1", "delta": " there"])
        #expect(src.page(after: "m1").turns.map(\.text) == ["Hello there"])
        src.stop()
    }
}

@Suite struct CodexRemoteLaunchTests {
    @Test func plainLaunchGetsRemoteAndServerOverrides() {
        let args = ["-c", "mcp_servers.joiner.command=\"x\"", "-m", "gpt-x", "-s", "workspace-write", "fix the bug"]
        let (tui, server) = CodexRemoteLaunch.rewrite(arguments: args, socket: "/tmp/s.sock")
        #expect(tui == ["--remote", "unix:///tmp/s.sock"] + args)
        #expect(server == ["app-server", "--listen", "unix:///tmp/s.sock", "-c", "mcp_servers.joiner.command=\"x\"", "-c", "model=\"gpt-x\""])
    }

    @Test func resumePutsRemoteAfterTheSubcommand() {
        let args = ["resume", "abc-123", "-c", "k=1"]
        let (tui, server) = CodexRemoteLaunch.rewrite(arguments: args, socket: "/tmp/s.sock")
        #expect(tui == ["resume", "--remote", "unix:///tmp/s.sock", "abc-123", "-c", "k=1"])
        #expect(server == ["app-server", "--listen", "unix:///tmp/s.sock", "-c", "k=1"])
    }

    @Test func overridesBeforeResume() {
        let (tui, server) = CodexRemoteLaunch.rewrite(arguments: ["--enable", "foo", "resume", "id"], socket: "/s")
        #expect(tui == ["--enable", "foo", "resume", "--remote", "unix:///s", "id"])
        #expect(server == ["app-server", "--listen", "unix:///s", "--enable", "foo"])
    }

    @Test func socketPathIsShort() {
        let p = CodexRemoteLaunch.socketPath(id: "8B22E051-CECC-469B-8138-E45B6883E48D")
        // In a folder only this user can open (the per-user temp dir, else /tmp/jc-<uid>), never loose in /tmp.
        #expect(p.hasSuffix("/jc-cx-8b22e051.sock") && p.utf8.count < 100)
        let dir = (p as NSString).deletingLastPathComponent
        #expect(dir != "/tmp" && dir != "/private/tmp")
        let mode = (try? FileManager.default.attributesOfItem(atPath: dir))?[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
    }
}

@Suite struct ChatStreamParserTests {
    private func ev(_ e: [String: Any]) -> Data {
        var d = (try? JSONSerialization.data(withJSONObject: ["type": "stream_event", "event": e, "parent_tool_use_id": NSNull()])) ?? Data()
        d.append(contentsOf: Array("\r\n".utf8))   // a terminal adds the carriage return
        return d
    }

    @Test func textBlocksStreamAndClearAtMessageEnd() {
        var p = ChatStreamParser()
        var changed = p.feed(ev(["type": "message_start", "message": ["id": "msg_1"]]))
        #expect(!changed)
        changed = p.feed(ev(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]))
        changed = p.feed(ev(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Hel"]]))
        #expect(changed)
        _ = p.feed(ev(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "lo"]]))
        #expect(p.turns.map(\.text) == ["Hello"] && p.turns.first?.streaming == true && p.turns.first?.id == "msg_1#0")
        changed = p.feed(ev(["type": "message_stop"]))
        #expect(changed && p.turns.isEmpty)
    }

    @Test func linesSplitAcrossChunksAndNoiseAreHandled() {
        var p = ChatStreamParser()
        _ = p.feed(ev(["type": "message_start", "message": ["id": "m"]]))
        _ = p.feed(ev(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]))
        let line = ev(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "ok"]])
        let mid = line.count / 2
        let a = p.feed(Data("not json\n".utf8))
        let b = p.feed(line.prefix(mid))
        let c = p.feed(line.suffix(from: mid))
        #expect(!a && !b && c)
        #expect(p.turns.first?.text == "ok")
    }

    @Test func subagentEventsAreIgnoredAndUserMessagesAreStreamJSON() {
        var p = ChatStreamParser()
        var d = (try? JSONSerialization.data(withJSONObject: ["type": "stream_event", "parent_tool_use_id": "toolu_1",
                                                              "event": ["type": "message_start", "message": ["id": "x"]]])) ?? Data()
        d.append(0x0A)
        let ignored = p.feed(d)
        #expect(!ignored)
        let m = ChatStreamParser.userMessage("hi \"there\"\nline two")
        #expect(m.last == 0x0A && m.dropLast().firstIndex(of: 0x0A) == nil)
        let obj = (try? JSONSerialization.jsonObject(with: m)) as? [String: Any]
        #expect(obj?["type"] as? String == "user")
    }

    @Test func thinkingDeltasControlRequestsAndCacheUsageAreParsed() throws {
        var p = ChatStreamParser()
        _ = p.feed(ev(["type": "message_start", "message": [
            "id": "msg_t",
            "usage": ["input_tokens": 100, "cache_read_input_tokens": 900, "cache_creation_input_tokens": 0],
        ]]))
        _ = p.feed(ev(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]]))
        let changed = p.feed(ev(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Checking plan"]]))
        #expect(changed)
        #expect(p.turns.count == 1)
        #expect(p.turns[0].tool == ReadableThinking.tool)
        #expect(p.turns[0].call?.output == "Checking plan")
        #expect(p.turns[0].streaming == true)

        _ = p.feed(ev(["type": "message_delta", "usage": ["output_tokens": 42]]))
        #expect(p.lastUsage.outputTokens == 42)
        #expect(p.lastUsage.cacheReadTokens == 900)
        #expect(abs((p.lastUsage.cacheHitRate ?? 0) - 0.9) < 0.001)

        var reqLine = try JSONSerialization.data(withJSONObject: [
            "type": "control_request",
            "request_id": "req_1",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "swift test"], "decision_reason": "shell"],
        ])
        reqLine.append(0x0A)
        _ = p.feed(reqLine)
        let reqs = p.takeControlRequests()
        #expect(reqs.count == 1)
        #expect(reqs[0].requestID == "req_1" && reqs[0].toolName == "Bash" && reqs[0].inputJSON == #"{"command":"swift test"}"#)
        #expect(p.takeControlRequests().isEmpty)

        let reply = ChatStreamParser.permissionResponse(requestID: "req_1", allow: true)
        let replyObj = try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        let inner = try #require(replyObj["response"] as? [String: Any])
        #expect(replyObj["type"] as? String == "control_response")
        #expect(inner["request_id"] as? String == "req_1")
        #expect((inner["response"] as? [String: Any])?["behavior"] as? String == "allow")
    }
}

/// Runs only with JOINER_LIVE_CODEX_SOCKET, _THREAD and _OUT set (a manual check against a real
/// `codex app-server`): subscribes as a second client and writes what the overlay saw.
@Suite struct CodexLiveManualTests {
    @Test func subscribesToARealThread() throws {
        let env = ProcessInfo.processInfo.environment
        guard let sock = env["JOINER_LIVE_CODEX_SOCKET"], let thread = env["JOINER_LIVE_CODEX_THREAD"],
              let out = env["JOINER_LIVE_CODEX_OUT"] else { return }
        let q = DispatchQueue(label: "live")
        let src = CodexHistorySource(sessionID: "s", threadID: thread, dbPath: "/nonexistent/db.sqlite", queue: q, onChange: { _ in })
        let done = DispatchSemaphore(value: 0)
        let log = LockedLines()
        let client = CodexAppServerClient(path: sock, threadID: thread, queue: q)
        client.onSubscribed = { log.add("subscribed"); FileManager.default.createFile(atPath: out + ".ready", contents: Data()) }
        client.onClose = { log.add("closed"); done.signal() }
        client.onNotification = { method, params in
            log.add(method)
            src.applyLive(method: method, params: params)
            for t in src.page(after: nil).turns { log.add("turn \(t.id) streaming=\(t.streaming == true) text=\(t.text.prefix(60)) out=\((t.call?.output ?? "").prefix(40))") }
            if method == "turn/completed" { done.signal() }
        }
        q.async { src.renewLease() }
        client.start()
        _ = done.wait(timeout: .now() + 60)
        client.stop()
        try log.joined().write(toFile: out, atomically: true, encoding: .utf8)
    }
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    func joined() -> String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}
