import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct OpenCodeTests {
    func run(_ lines: [String]) -> [HookOutcome] {
        var p = OpenCodeEventParser(sessionID: "s1")
        return lines.compactMap { p.parse(Data($0.utf8)) }
    }

    @Test func idleAndStatus() {
        let o = run([
            #"{"type":"server.connected","properties":{}}"#,
            #"{"type":"session.status","properties":{"sessionID":"ses_1","status":{"type":"busy"}}}"#,
            #"{"type":"session.idle","properties":{"sessionID":"ses_1"}}"#,
        ])
        #expect(o.map(\.newState) == [.working, .done])
    }

    @Test func permissionAsked() {
        let o = run([#"{"type":"permission.asked","properties":{"id":"per_9","sessionID":"ses_1","permission":"bash","patterns":["rm -rf build"],"always":["rm *"],"metadata":{}}}"#])
        #expect(o.count == 1)
        #expect(o[0].newState == .needsInput)
        #expect(o[0].attention?.id == "opencode:permission:per_9")
        #expect(o[0].attention?.title == "Allow bash?")
        #expect(o[0].attention?.detail == "rm -rf build")
        #expect(o[0].attention?.options.map(\.id) == ["once", "always", "reject"])
    }

    @Test func repliedResolves() {
        let o = run([#"{"type":"permission.replied","properties":{"sessionID":"ses_1","requestID":"per_9","reply":"once"}}"#])
        #expect(o[0].resolvesAttention)
    }

    @Test func assistantTextBecomesLastMessageButUserTextDoesNot() {
        let o = run([
            #"{"type":"message.updated","properties":{"info":{"id":"m1","role":"user","sessionID":"ses_1"}}}"#,
            #"{"type":"message.part.updated","properties":{"part":{"id":"p1","messageID":"m1","type":"text","text":"fix it"}}}"#,
            #"{"type":"message.updated","properties":{"info":{"id":"m2","role":"assistant","sessionID":"ses_1"}}}"#,
            #"{"type":"message.part.updated","properties":{"part":{"id":"p2","messageID":"m2","type":"text","text":"Fixed."}}}"#,
        ])
        // Every message event tells readers to refetch, even when it carries nothing else.
        #expect(o.allSatisfy { $0.transcriptChanged })
        let o2 = o.filter { !$0.isEmpty }
        // The first event also reports the conversation id; the only message is the assistant's.
        #expect(o2.count == 2)
        #expect(o2[0].conversationID == "ses_1" && o2[0].lastMessage == nil)
        #expect(o2[1].lastMessage == "Fixed.")
    }

    @Test func questionAndGlobalWrapper() {
        let o = run([#"{"directory":"/x","payload":{"type":"question.asked","properties":{"id":"que_1","sessionID":"s","questions":[{"question":"Which db?","header":"DB","options":[{"label":"SQLite","description":""},{"label":"Postgres","description":""}]}]}}}"#])
        #expect(o[0].attention?.kind == .question)
        #expect(o[0].attention?.options.map(\.label) == ["SQLite", "Postgres"])
    }

    @Test func rateLimitError() {
        let o = run([#"{"type":"session.error","properties":{"sessionID":"s","error":{"name":"APIError","data":{"message":"Rate limit exceeded"}}}}"#])
        #expect(o[0].newState == .rateLimited)
    }

    @Test func ignoresUnknownAndGarbage() {
        #expect(run([#"{"type":"file.watcher.updated","properties":{}}"#, "garbage", ""]).isEmpty)
    }

    @Test func clientCancelsCleanly() async {
        // Nothing listens on this port: the stream must stay quiet and finish when cancelled.
        let client = OpenCodeEventClient(port: 1, sessionID: "s1")
        let task = Task { var n = 0; for await _ in client.events() { n += 1 }; return n }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        #expect(await task.value == 0)
    }
}

@Suite struct OpenCodeConversationIDTests {
    @Test func reportsSessionIDOncePerChange() {
        var p = OpenCodeEventParser(sessionID: "s")
        let busy = Data(#"{"type":"session.status","properties":{"sessionID":"ses_abc","status":{"type":"busy"}}}"#.utf8)
        let first = p.parse(busy)
        #expect(first?.conversationID == "ses_abc")
        #expect(first?.newState == .working)
        #expect(p.parse(busy)?.conversationID == nil)
        // Another session's events (a subagent we weren't told about) never replace the id.
        let other = p.parse(Data(#"{"type":"session.idle","properties":{"sessionID":"ses_def"}}"#.utf8))
        #expect(other == nil)
        // A new top-level session (/new in the TUI) does.
        let created = p.parse(Data(#"{"type":"session.created","properties":{"info":{"id":"ses_new","title":"New"}}}"#.utf8))
        #expect(created?.conversationID == "ses_new")
    }

    @Test func childSessionsBecomeSubagents() {
        var p = OpenCodeEventParser(sessionID: "s")
        _ = p.parse(Data(#"{"type":"session.created","properties":{"info":{"id":"ses_main","title":"Main"}}}"#.utf8))
        let started = p.parse(Data(#"{"type":"session.created","properties":{"info":{"id":"ses_kid","parentID":"ses_main","title":"Explore code (@general subagent)","agent":"general","time":{"created":1760000000000}}}}"#.utf8))
        guard case .started(let id, let title, let kind, let parent, _)? = started?.subagents.first else {
            Issue.record("no started signal"); return
        }
        #expect(id == "ses_kid"); #expect(title == "Explore code (@general subagent)")
        #expect(kind == "general"); #expect(parent == nil)
        #expect(started?.newState == nil)
        // The child's idle finishes the subagent and leaves the main session alone.
        let idle = p.parse(Data(#"{"type":"session.idle","properties":{"sessionID":"ses_kid"}}"#.utf8))
        #expect(idle?.newState == nil)
        #expect(idle?.subagents == [.finished(id: "ses_kid", failed: false)])
        let tool = p.parse(Data(#"{"type":"message.part.updated","properties":{"part":{"type":"tool","tool":"read","callID":"c1","sessionID":"ses_kid","state":{"status":"running","input":{"filePath":"/a/b/Foo.swift"}}}}}"#.utf8))
        #expect(tool?.subagents == [.activity(id: "ses_kid", line: "Read b/Foo.swift", callID: "c1"), .turnsChanged(id: "ses_kid")])
        // A child's permission prompt still reaches the owner.
        let perm = p.parse(Data(#"{"type":"permission.asked","properties":{"id":"per_1","sessionID":"ses_kid","permission":"bash"}}"#.utf8))
        #expect(perm?.attention?.kind == .permission)
    }

    @Test func messagesBecomeTurns() {
        let json = #"[{"info":{"id":"m1","role":"user","time":{"created":1760000000000}},"parts":[{"id":"p1","type":"text","text":"Look around"}]},{"info":{"id":"m2","role":"assistant","time":{"created":1760000001000}},"parts":[{"id":"p2","type":"reasoning","text":"hidden"},{"id":"p3","type":"tool","tool":"bash","callID":"c1","state":{"status":"error","input":{"command":"make test"},"error":"exit 2"}},{"id":"p4","type":"text","text":"Done."}]}]"#
        let turns = OpenCodeTurns.turns(fromMessagesJSON: Data(json.utf8))
        #expect(turns.map(\.kind) == [.owner, .tool, .tool, .agent])
        #expect(turns[1].tool == "Thinking" && turns[1].call?.output == "hidden")
        #expect(turns[2].text == "Ran make test, failed")
        #expect(turns[2].failed && turns[2].detail == "exit 2")
        #expect(turns[2].call?.input == "make test")
    }
}
