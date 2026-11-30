import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic rollout lines in Codex's `{timestamp, type, payload}` shape; nothing is copied from a
// real conversation.

private func line(_ type: String, _ payload: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: ["timestamp": "2026-10-29T10:00:00.123Z", "type": type, "payload": payload],
                                options: [.sortedKeys])
}
private func event(_ payload: [String: Any]) -> Data { line("event_msg", payload) }
private func item(_ payload: [String: Any]) -> Data { line("response_item", payload) }
private func args(_ obj: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self)
}

private func parse(_ lines: [Data]) -> CodexTurnParser {
    var p = CodexTurnParser()
    var offset: UInt64 = 0
    for l in lines { p.feed(line: l, offset: offset); offset += UInt64(l.count + 1) }
    return p
}

@Suite struct ReadableCodexTests {
    static let tinyPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    @Test func buildsTheSameTurnsAsClaude() {
        let patch = """
        *** Begin Patch
        *** Update File: Sources/App/Timer.swift
        @@ struct Timer
         let a = 1
        -let b = 2
        +let b = 3
        +let c = 4
        *** End Patch
        """
        let p = parse([
            line("session_meta", ["id": "abc", "cwd": "/repo"]),
            // The context Codex injects is a response_item user message; only event_msg user_message counts.
            item(["type": "message", "role": "user", "content": [["type": "input_text", "text": "<environment_context>x</environment_context>"]]]),
            event(["type": "user_message", "message": "Fix the timer", "images": ["data:image/png;base64," + Self.tinyPNG]]),
            item(["type": "reasoning", "summary": [["type": "summary_text", "text": "**Looking** at the timer"]], "encrypted_content": "zzz"]),
            item(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Let me look."]]]),
            event(["type": "agent_message", "message": "Let me look."]),   // duplicate of the item above
            item(["type": "function_call", "name": "shell", "call_id": "c1",
                  "arguments": args(["command": ["bash", "-lc", "swift test --filter Timer"], "workdir": "/repo"])]),
            item(["type": "function_call_output", "call_id": "c1", "output": "Exit code: 1\nWall time: 2.1 seconds\nOutput:\nerror: b is let"]),
            item(["type": "custom_tool_call", "name": "apply_patch", "call_id": "c2", "status": "completed", "input": patch]),
            item(["type": "custom_tool_call_output", "call_id": "c2", "output": args(["output": "Success. Updated the following files:\nM Sources/App/Timer.swift\n", "metadata": ["exit_code": 0]])]),
            item(["type": "function_call", "name": "update_plan", "call_id": "c3",
                  "arguments": args(["plan": [["step": "Fix it", "status": "completed"], ["step": "Test it", "status": "in_progress"]]])]),
            item(["type": "function_call_output", "call_id": "c3", "output": "Plan updated"]),
            item(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Fixed."]]]),
        ])
        #expect(p.turns.map(\.kind) == [.owner, .tool, .agent, .tool, .tool, .tool, .agent])
        let owner = p.turns[0]
        #expect(owner.text == "Fix the timer")
        #expect(owner.images?.first?.width == 1 && owner.images?.first?.mediaType == "image/png")
        #expect(p.turns[1].tool == "Thinking" && p.turns[1].call?.output == "**Looking** at the timer")
        #expect(p.turns[2].text == "Let me look.")
        let bash = p.turns[3]
        #expect(bash.tool == "Bash" && bash.text == "Ran swift test --filter Timer, failed" && bash.failed)
        #expect(bash.call?.input == "swift test --filter Timer" && bash.call?.output == "error: b is let")
        let edit = p.turns[4]
        #expect(edit.tool == "Edit" && edit.text == "Edited App/Timer.swift +2 -1" && !edit.failed)
        #expect(edit.call?.path == "Sources/App/Timer.swift")
        #expect(edit.call?.patch?.first?.lines == [" let a = 1", "-let b = 2", "+let b = 3", "+let c = 4"])
        #expect(edit.call?.output == nil)   // "Success. Updated..." adds nothing to the diff
        #expect(p.turns[5].tool == "TodoWrite" && p.turns[5].call?.todos?.map(\.status) == [.completed, .inProgress])
        #expect(p.endsWithAnswer && p.toolCount == 3)
    }

    @Test func imagesAreReadBackFromTheLine() throws {
        let l = event(["type": "user_message", "message": "", "images": ["data:image/png;base64," + Self.tinyPNG]])
        var p = CodexTurnParser()
        p.feed(line: l, offset: 4096)
        let id = try #require(p.turns.first?.images?.first?.id)
        let loc = try #require(ReadableImageID.location(id))
        #expect(loc.offset == 4096 && loc.length == l.count && loc.index == 0)
        #expect(CodexTurnParser.image(in: l, index: 0)?.data == Self.tinyPNG)
        #expect(CodexTurnParser.image(in: l, index: 1) == nil)
    }

    @Test func pendingCallsStayInLaterPages() {
        let p = parse([
            event(["type": "user_message", "message": "go"]),
            item(["type": "function_call", "name": "exec_command", "call_id": "c1", "arguments": args(["cmd": "sleep 5"])]),
            item(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Waiting."]]]),
        ])
        let page = p.page(after: p.turns.last?.id)
        #expect(page.turns.first?.id == "c1")   // still waiting on its output
        #expect(p.turns[1].text == "Ran sleep 5")
    }

    @Test func outputFormats() {
        #expect(CodexTurnParser.outputText(args(["output": "hi", "metadata": ["exit_code": 2]])) == ("hi", 2))
        #expect(CodexTurnParser.outputText("plain") == ("plain", nil))
        #expect(CodexTurnParser.outputText([["type": "input_text", "text": "a"], ["type": "input_image", "image_url": "x"]]) == ("a", nil))
        #expect(CodexTurnParser.command(["command": ["ls", "-la", "My Folder"]]) == "ls -la 'My Folder'")
        #expect(CodexTurnParser.command(["cmd": "make"]) == "make")
    }

    @Test func patchesWithSeveralFiles() {
        let files = CodexPatch.parse("""
        *** Begin Patch
        *** Add File: a.txt
        +one
        +two
        *** Update File: b.txt
        *** Move to: c.txt
        @@
        -x
        +y
        @@
         keep
        -z
        *** Delete File: d.txt
        *** End Patch
        """)
        #expect(files.map(\.path) == ["a.txt", "c.txt", "d.txt"])
        #expect(files[0].added == 2 && files[1].hunks.count == 2 && files[1].removed == 2)
        #expect(files[2].hunks.isEmpty)
    }

    @Test func findsRolloutFilesNewestFirst() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        let id = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
        for day in ["2026/10/27", "2026/10/29"] {
            try FileManager.default.createDirectory(atPath: "\(home)/sessions/\(day)", withIntermediateDirectories: true)
        }
        let want = "\(home)/sessions/2026/10/27/rollout-2026-10-27T09-00-00-\(id).jsonl"
        FileManager.default.createFile(atPath: want, contents: Data())
        FileManager.default.createFile(atPath: "\(home)/sessions/2026/10/29/rollout-2026-10-29T09-00-00-other.jsonl", contents: Data())
        #expect(Daemon.codexRolloutPath(home: home, conversationID: id) == want)
        #expect(Daemon.codexRolloutPath(home: home, conversationID: "../etc") == nil)
        #expect(Daemon.codexRolloutPath(home: home, conversationID: "missing") == nil)
    }

    @Test func harnessRouting() {
        #expect(ReadableHarness("claude") == .claude)
        #expect(ReadableHarness("codex") == .codex)
        #expect(ReadableHarness("opencode") == .opencode)
        #expect(ReadableHarness("agy") == .agy)
        #expect(ReadableHarness("generic") == .unsupported)
    }

    @Test func emptyThinkingStaysHidden() {
        var p = ClaudeTurnParser()
        p.feed(line: try! JSONSerialization.data(withJSONObject: [
            "type": "assistant", "uuid": "a1",
            "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "", "signature": "sig"]]]]))
        #expect(p.turns.isEmpty)
    }
}

@Suite struct ReadableCodexDaemonTests {
    @Test func servesCodexRollouts() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cxd\(UInt32.random(in: 0..<1_000_000))")
        let day = home.appending(path: "sessions/2026/10/29")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let id = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
        let file = day.appending(path: "rollout-2026-10-29T09-00-00-\(id).jsonl")
        var data = event(["type": "user_message", "message": "hello"]); data.append(0x0A)
        try data.write(to: file)

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.readable.defaultCodexHome = home.path }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        d.queue.sync { d.noteConversationID(id, for: s.id) }

        ctl.send(.readableTurns(sessionID: s.id, after: nil), id: "c1")
        var page = try page(ctl, "c1")
        #expect(page.available && page.turns.map(\.text) == ["hello"])

        var more = item(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "hi there"]]])
        more.append(0x0A)
        let h = try FileHandle(forWritingTo: file)
        try h.seekToEnd(); try h.write(contentsOf: more); try h.close()
        let changed = ctl.waitEvent { if case .turnsChanged(let sid) = $0, sid == s.id { return true }; return false }
        #expect(changed != nil)
        ctl.send(.readableTurns(sessionID: s.id, after: page.cursor), id: "c2")
        page = try self.page(ctl, "c2")
        #expect(page.turns.last?.text == "hi there")
    }

    private func page(_ c: TestClient, _ id: String) throws -> ReadableTurnsPage {
        let e = c.waitEvent { if case .reply(let r, _, _, _) = $0, r == id { return true }; return false }
        guard case .reply(_, true, _, let payload?)? = e else { throw CodexTestError.noReply }
        return try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data(payload.utf8))
    }
    enum CodexTestError: Error { case noReply }
}
