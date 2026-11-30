import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic transcripts only.

private func line(_ obj: [String: Any]) -> Data {
    var d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    d.append(0x0A)
    return d
}

@Suite struct SubagentDaemonTests {
    @Test func claudeSubagentsAreListedReadAndFinished() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sad\(UInt32.random(in: 0..<1_000_000))")
        let subs = dir.appending(path: "projects/-tmp/conv-1/subagents")
        try FileManager.default.createDirectory(at: subs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appending(path: "projects/-tmp/conv-1.jsonl"))
        var t = line(["type": "user", "uuid": "u1", "isSidechain": true, "agentId": "a1",
                      "message": ["role": "user", "content": "Find the flaky test"]])
        t.append(line(["type": "assistant", "uuid": "x1", "isSidechain": true, "agentId": "a1",
                       "message": ["role": "assistant", "content": [
                           ["type": "tool_use", "id": "t1", "name": "Grep", "input": ["pattern": "flaky"]]]]]))
        try t.write(to: subs.appending(path: "agent-a1.jsonl"))
        let meta = subs.appending(path: "agent-a1.meta.json")
        try line(["agentType": "Explore", "description": "Find flaky test", "toolUseId": "toolu_1", "spawnDepth": 1]).write(to: meta)

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.readable.defaultConfigDir = dir.path }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        d.queue.sync {
            d.noteConversationID("conv-1", for: s.id)
            d.subagentHook(event: "SubagentStart", payload: Data(#"{"agent_id":"a1"}"#.utf8), sessionID: s.id)
        }
        let listed = ctl.waitEvent { if case .subagents(let id, let l) = $0, id == s.id, !l.isEmpty { return true }; return false }
        guard case .subagents(_, let list)? = listed else { Issue.record("no subagents event"); return }
        #expect(list.map(\.id) == ["a1"])
        #expect(list.first?.title == "Find flaky test")
        #expect(list.first?.kind == "Explore")
        #expect(list.first?.state == .running)
        #expect(list.first?.toolCount == 1)
        #expect(list.first?.activity == "Searched flaky")

        ctl.send(.subagentTurns(sessionID: s.id, subagentID: "a1", after: nil), id: "p1")
        let page = try pageFrom(ctl, "p1")
        #expect(page.turns.map(\.kind) == [.owner, .tool])

        try line(["agentType": "Explore", "description": "Find flaky test", "toolUseId": "toolu_1",
                  "spawnDepth": 1, "finished": true]).write(to: meta)
        d.queue.sync { d.subagentHook(event: "SubagentStop", payload: Data(#"{"agent_id":"a1"}"#.utf8), sessionID: s.id) }
        let done = ctl.waitEvent { if case .subagents(_, let l) = $0, l.first?.state == .done { return true }; return false }
        #expect(done != nil)
    }

    @Test func aStoppedSubagentThatGetsMoreWorkRunsAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sar\(UInt32.random(in: 0..<1_000_000))")
        let subs = dir.appending(path: "projects/-tmp/conv-2/subagents")
        try FileManager.default.createDirectory(at: subs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appending(path: "projects/-tmp/conv-2.jsonl"))
        let file = subs.appending(path: "agent-b1.jsonl")
        try line(["type": "user", "uuid": "u1", "isSidechain": true, "agentId": "b1",
                  "message": ["role": "user", "content": "Rewrite Psalm 23"]]).write(to: file)
        try line(["agentType": "general-purpose", "description": "Rewrite Psalm 23", "spawnDepth": 1])
            .write(to: subs.appending(path: "agent-b1.meta.json"))

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.readable.defaultConfigDir = dir.path }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        d.queue.sync {
            d.noteConversationID("conv-2", for: s.id)
            // The parent's process died: Claude reports the subagent stopped, never finished.
            d.subagentHook(event: "SubagentStop", payload: Data(#"{"agent_id":"b1"}"#.utf8), sessionID: s.id)
        }
        let stopped = ctl.waitEvent { if case .subagents(_, let l) = $0, l.first?.state == .done { return true }; return false }
        #expect(stopped != nil)

        // Resumed, the parent sends it more work: the same transcript grows.
        let h = try FileHandle(forWritingTo: file)
        h.seekToEndOfFile()
        h.write(line(["type": "user", "uuid": "u2", "isSidechain": true, "agentId": "b1",
                      "message": ["role": "user", "content": "Carry on from where you stopped"]]))
        try h.close()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(30)], ofItemAtPath: file.path)
        d.queue.sync { d.rescanSubagents(s.id) }
        let again = ctl.waitEvent { if case .subagents(_, let l) = $0, l.first?.state == .running { return true }; return false }
        #expect(again != nil)
    }

    @Test func eventStreamSignalsBuildTheList() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "opencode"))
        d.queue.sync {
            d.applySubagentSignals([
                .started(id: "ses_c", title: "Explore code", kind: "general", parentID: nil, at: Date()),
                .activity(id: "ses_c", line: "Read Foo.swift", callID: "c1"),
                .activity(id: "ses_c", line: "Read Foo.swift", callID: "c1"),
                .activity(id: "ses_c", line: "Ran ls", callID: "c2"),
            ], to: s.id)
            d.applySubagentSignals([.finished(id: "ses_c", failed: true)], to: s.id)
        }
        let e = ctl.waitEvent { if case .subagents(_, let l) = $0, l.first?.state == .failed { return true }; return false }
        guard case .subagents(_, let list)? = e else { Issue.record("no failed state"); return }
        #expect(list.first?.toolCount == 2)
        #expect(list.first?.activity == "Ran ls")
        #expect(list.first?.hasTranscript == true)
    }

    private func pageFrom(_ c: TestClient, _ id: String) throws -> ReadableTurnsPage {
        let e = c.waitEvent { if case .reply(let r, _, _, _) = $0, r == id { return true }; return false }
        guard case .reply(_, true, _, let payload?)? = e else { throw PageError.noReply }
        return try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data(payload.utf8))
    }
    enum PageError: Error { case noReply }
}
