import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Replay fixtures: lines as `claude -p --output-format stream-json` writes them.
enum ChatFixtures {
    static let initLine = #"{"type":"system","subtype":"init","session_id":"cid-1"}"#
    static let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1","usage":{"input_tokens":10,"cache_read_input_tokens":90}}}}"#
    static let blockStart = #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}"#
    static func delta(_ t: String) -> String {
        #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(t)"}}}"#
    }
    static let stop = #"{"type":"stream_event","event":{"type":"message_stop"}}"#
    static let result = #"{"type":"result","subtype":"success"}"#
    static let request = #"{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"permission_suggestions":[{"type":"addRules","behavior":"allow","rules":[{"toolName":"Bash"}]}]}}"#
}

@Suite struct ChatParserV2Tests {
    @Test func initCarriesTheConversationIDAndOnlyResultEndsATurn() {
        var p = ChatStreamParser()
        let all = [ChatFixtures.initLine, ChatFixtures.start, ChatFixtures.blockStart, ChatFixtures.delta("Hello"),
                   ChatFixtures.stop].joined(separator: "\n") + "\n"
        _ = p.feed(Data(all.utf8))
        #expect(p.takeConversationID() == "cid-1")
        #expect(p.takeConversationID() == nil)
        // message_stop finished the block, but the user's turn is not over.
        let finished = p.takeFinished()
        #expect(finished.count == 1 && finished[0].text == "Hello" && finished[0].streaming == nil)
        #expect(p.takeTurnEnds() == 0)
        _ = p.feed(Data((ChatFixtures.result + "\n").utf8))
        #expect(p.takeTurnEnds() == 1)
    }

    @Test func permissionRequestKeepsItsSuggestions() {
        var p = ChatStreamParser()
        _ = p.feed(Data((ChatFixtures.request + "\n").utf8))
        let reqs = p.takeControlRequests()
        #expect(reqs.count == 1 && reqs[0].toolName == "Bash" && reqs[0].suggestionsJSON?.contains("addRules") == true)
        let reply = ChatStreamParser.permissionResponse(requestID: "req-1", allow: true, updatedInput: ["command": "ls"],
                                                        updatedPermissions: [["type": "addRules"]])
        let text = String(decoding: reply, as: UTF8.self)
        #expect(text.contains("updatedPermissions") && text.contains("\"behavior\":\"allow\""))
    }

    @Test func codexServerArgumentsKeepConfigAndTurnModelIntoConfig() {
        let args = Daemon.codexServerArguments(["--model", "gpt-x", "-c", "foo=1", "resume", "abc"])
        #expect(args == ["-c", "model=\"gpt-x\"", "-c", "foo=1", "app-server"])
    }
}

@Suite struct ChatDriverProcessTests {
    /// A fake `claude`: prints the replay, then answers what it reads on stdin like the real control protocol.
    static func fakeClaude(log: String) -> [String] {
        let script = """
        LOG='\(log)'
        echo '\(ChatFixtures.initLine)'
        while IFS= read -r line; do
          echo "$line" >> "$LOG"
          case "$line" in
            *'"subtype":"interrupt"'*) echo '\(ChatFixtures.result)' ;;
            *control_response*) echo '\(ChatFixtures.result)' ;;
            *finish*) echo '\(ChatFixtures.result)' ;;
            *ask*) echo '\(ChatFixtures.start)'; echo '\(ChatFixtures.blockStart)'; echo '\(ChatFixtures.delta("Hel"))'; echo '\(ChatFixtures.delta("lo"))'; echo '\(ChatFixtures.stop)'; echo '\(ChatFixtures.request)' ;;
          esac
        done
        """
        return ["-c", script]
    }

    @Test func claudeDriverStreamsDeltasRaisesRequestsAndEndsTheTurnOnResult() async throws {
        let log = NSTemporaryDirectory() + "chatlog-\(UUID().uuidString)"
        let driver = ClaudePipeDriver(executable: "/bin/sh", arguments: Self.fakeClaude(log: log), environment: ["PATH": "/usr/bin:/bin"])
        try driver.start()
        defer { driver.stop() }
        try driver.sendUserMessage("ask")
        var seen: [DriverEvent] = []
        for await e in driver.events {
            seen.append(e)
            if case .permissionRequest = e { break }
        }
        #expect(seen.contains(.started(threadID: "cid-1")))
        let text = seen.compactMap { e -> String? in
            if case .turn(let t) = e, t.kind == .agent { return t.text }
            if case .textDelta(_, _, let d) = e { return d }
            return nil
        }.joined()
        #expect(text.contains("Hel"))
        // message_stop did not end the turn; the answer plus the result does.
        #expect(!seen.contains(.turnCompleted))
        try driver.replyPermission(requestID: "req-1", allow: true, updatedInputJSON: "{\"command\":\"ls\"}", message: nil,
                                   updatedPermissionsJSON: nil)
        for await e in driver.events { if e == .turnCompleted { break } }
        let written = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(written.contains("\"behavior\":\"allow\"") && written.contains("req-1"))
    }

    @Test func interruptEndsTheTurnWithoutKillingTheProcess() async throws {
        let log = NSTemporaryDirectory() + "chatlog-\(UUID().uuidString)"
        let driver = ClaudePipeDriver(executable: "/bin/sh", arguments: Self.fakeClaude(log: log), environment: ["PATH": "/usr/bin:/bin"])
        try driver.start()
        defer { driver.stop() }
        try driver.sendUserMessage("ask")
        try driver.interrupt()
        for await e in driver.events { if e == .turnCompleted { break } }
        // Still alive: a second message gets through.
        try driver.sendUserMessage("finish")
        for await e in driver.events { if e == .turnCompleted { break } }
    }

    @Test func stopAndWaitReturnsOnlyAfterTheProcessExited() async throws {
        let driver = ClaudePipeDriver(executable: "/bin/sh", arguments: ["-c", "while :; do sleep 1; done"], environment: ["PATH": "/usr/bin:/bin"])
        try driver.start()
        let began = Date()
        await driver.stopAndWait(grace: 3)
        #expect(Date().timeIntervalSince(began) < 3.5)
    }

    @Test func codexDriverSteersWithTheActiveTurnAndInitializes() throws {
        let driver = CodexStdioDriver(executable: "/bin/cat", environment: ["PATH": "/usr/bin:/bin"])
        try driver.start()
        defer { driver.stop() }
        // Without a started turn there is nothing to steer: it falls back to a plain message (no throw).
        #expect(throws: Never.self) { try driver.steer("x") }
    }
}

struct ChatLauncher: SessionLauncher {
    let script: String
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        LaunchSpec(executable: "/bin/sh", arguments: ["-c", script], cwd: project.rootPath, chatDriver: .claudePipe)
    }
}

@Suite(.serialized) struct ChatDaemonTests {
    func chatDaemon(log: String) throws -> (Daemon, String) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: ChatLauncher(script: ChatDriverProcessTests.fakeClaude(log: log)[1]),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        return (d, sock.path)
    }

    func reply(_ c: TestClient, _ id: String) -> (ok: Bool, error: String?, payload: String?)? {
        var out: (Bool, String?, String?)?
        _ = c.waitEvent { e in
            if case .reply(let rid, let ok, let err, let payload) = e, rid == id { out = (ok, err, payload); return true }
            return false
        }
        return out
    }

    @Test func chatSessionRunsThroughADriverWithLiveCardsQueueSteerAndInterrupt() throws {
        let log = NSTemporaryDirectory() + "chatlog-\(UUID().uuidString)"
        let (d, path) = try chatDaemon(log: log)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")), id: "hello")
        let welcome = c.waitEvent { if case .welcome = $0 { return true }; return false }
        guard case .welcome(_, _, let features)? = welcome else { Issue.record("no welcome"); return }
        #expect(features?.contains(DaemonFeature.chatDriversV2) == true && features?.contains(DaemonFeature.readerDeltaPush) == true)
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))
        var req = NewSessionRequest(projectID: project.id, harnessID: "claude")
        req.chatMode = true
        c.send(.newSession(req), id: "new")
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e { session = s }
            if case .reply(let id, _, _, _) = e, id == "new" { return true }
            return false
        }
        guard let s = session else { Issue.record("no session"); return }
        #expect(s.chatMode == true && s.pid == nil)
        #expect(s.driverCapabilities?.interrupt == true && s.driverCapabilities?.steer == true
                && s.driverCapabilities?.canHandoffToTerminal == true)

        // A message starts a turn that stops at a permission request: a live card.
        c.send(.message(sessionID: s.id, text: "ask"), id: "m1")
        let raised = c.waitEvent { if case .attentionRaised = $0 { return true }; return false }
        guard case .attentionRaised(let card)? = raised else { Issue.record("no card"); return }
        #expect(card.kind == .permission && card.responseMode == .live && card.title == "Allow Bash?")

        // Queue: held by the daemon, editable; a steer goes into the running turn.
        c.send(.messageWithMode(sessionID: s.id, text: "finish", mode: .queue), id: "q")
        let q = reply(c, "q")
        #expect(q?.ok == true)
        let queued = q?.payload.flatMap { try? JoinerWire.decoder.decode(MessageWithModeReply.self, from: Data($0.utf8)) }
        #expect(queued?.delivery == "queued" && queued?.queuedMessageID != nil)
        c.send(.editQueuedMessage(sessionID: s.id, messageID: queued?.queuedMessageID ?? "", text: "finish please"), id: "e")
        #expect(reply(c, "e")?.ok == true)
        c.send(.messageWithMode(sessionID: s.id, text: "steered note", mode: .steer), id: "st")
        let st = reply(c, "st")
        #expect(st?.payload?.contains("steered") == true)

        // Answer from any client: Allow goes back to the agent, the turn ends, the queued message follows.
        c.send(.answer(attentionID: card.id, version: card.version, optionID: "allow", text: nil), id: "a")
        #expect(reply(c, "a")?.ok == true)
        let deadline = Date().addingTimeInterval(5)
        var written = ""
        while Date() < deadline {
            written = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            if written.contains("finish please") { break }
            usleep(50_000)
        }
        #expect(written.contains("\"behavior\":\"allow\""))
        #expect(written.contains("steered note"))
        #expect(written.contains("finish please"))
        // Held message is gone from the session once sent.
        let done = c.waitEvent { e in
            if case .sessionUpserted(let u) = e, u.id == s.id, u.state == .done, u.queuedMessages == nil { return true }
            return false
        }
        #expect(done != nil)

        // Interrupt keeps the session.
        c.send(.interruptSession(id: s.id), id: "i")
        #expect(reply(c, "i")?.ok == true)
        c.send(.stopSession(id: s.id), id: "stop")
        #expect(reply(c, "stop")?.ok == true)
    }
}

struct HandoffLauncher: SessionLauncher {
    let script: String
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        if session.chatMode == true {
            return LaunchSpec(executable: "/bin/sh", arguments: ["-c", script], cwd: project.rootPath, chatDriver: .claudePipe)
        }
        return LaunchSpec(executable: "/bin/sh", arguments: ["-c", "sleep 30"], cwd: project.rootPath)
    }
}

@Suite(.serialized) struct ChatHandoffTests {
    @Test func chatToTerminalAndBackKeepsOneWriterAndTheSameSession() throws {
        let log = NSTemporaryDirectory() + "chatlog-\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: HandoffLauncher(script: ChatDriverProcessTests.fakeClaude(log: log)[1]),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        defer { d.stop() }
        let c = try TestClient(path: sock.path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))
        var req = NewSessionRequest(projectID: project.id, harnessID: "claude")
        req.chatMode = true
        c.send(.newSession(req), id: "new")
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e { session = s }
            if case .reply(let id, _, _, _) = e, id == "new" { return true }
            return false
        }
        guard let s = session else { Issue.record("no session"); return }
        // The conversation id arrives from the driver's init line.
        c.send(.message(sessionID: s.id, text: "finish"), id: "m")
        _ = c.waitEvent { if case .sessionUpserted(let u) = $0, u.id == s.id, u.canResumeConversation == true { return true }; return false }

        func handoff(_ toChat: Bool, _ id: String) -> HandoffResult? {
            c.send(.handoffSession(id: s.id, toChatMode: toChat), id: id)
            var out: HandoffResult?
            _ = c.waitEvent(timeout: 15) { e in
                if case .reply(let rid, let ok, _, let payload) = e, rid == id {
                    if ok, let p = payload { out = try? JoinerWire.decoder.decode(HandoffResult.self, from: Data(p.utf8)) }
                    return true
                }
                return false
            }
            return out
        }
        #expect(handoff(false, "h1")?.chatMode == false)
        var live = d.queue.sync { (d.chat.sessions[s.id] != nil, d.chatDrivers.isActive(s.id), d.sessions[s.id]?.state) }
        #expect(live.0 == false && live.1 == false && live.2 == .starting)
        #expect(handoff(true, "h2")?.chatMode == true)
        live = d.queue.sync { (d.chat.sessions[s.id] != nil, d.chatDrivers.isActive(s.id), d.sessions[s.id]?.state) }
        #expect(live.0 == true && live.1 == true)
        c.send(.stopSession(id: s.id), id: "stop")
    }
}
