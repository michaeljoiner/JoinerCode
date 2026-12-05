import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

private func sendHook(_ path: String, _ event: String, _ sid: String, _ payload: String) throws {
    let fd = try UnixSocket.connect(path: path)
    defer { close(fd) }
    UnixSocket.writeAll(fd, Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\"}\n\(payload)".utf8))
    shutdown(fd, SHUT_WR)
    guard Daemon.hookWantsAnswer(event) else { return }
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    _ = poll(&p, 1, 3000)
}

private func waitState(_ c: TestClient, _ state: SessionState, timeout: TimeInterval = 5) -> Session? {
    guard case .sessionUpserted(let s)? = c.waitEvent(timeout: timeout, {
        if case .sessionUpserted(let x) = $0 { return x.state == state }; return false
    }) else { return nil }
    return s
}

/// Audit fixes in the daemon's status layer (2026-11-09).
@Suite struct AuditStatusTests {
    // MARK: p1-1 option roles

    @Test func notificationHookCardHasRoles() throws {
        let o = DefaultHookInterpreter().interpret(harnessID: "claude", event: "Notification",
                                                   payload: Data(#"{"message":"Claude needs your permission to use Bash"}"#.utf8),
                                                   session: Session(id: "s", projectID: "p", harnessID: "claude", title: "t", cwd: "/"))
        let a = try #require(o.attention)
        #expect(a.denyOption?.id == "deny")
        #expect(a.allowOption?.id == "allow")
        #expect(a.options.map(\.role) == [.allow, .allowAlways, .deny])
    }

    @Test func screenMenuRolesFromLabels() throws {
        let screen = """
         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don’t ask again for: curl -sI https://example.com
           3. Yes, and switch to auto mode · auto mode handles these prompts for you
           4. No
         Esc to cancel · Tab to amend
        """
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: screen.components(separatedBy: "\n")))
        #expect(p.options.map { $0.role(in: p.kind) } == [.allow, .allowAlways, .allowAlways, .deny])
        let options = p.options.enumerated().map { i, o in
            AttentionOption(id: "s\(i)", label: o.label, keystrokes: "", isPrimary: o.isPrimary, role: o.role(in: p.kind))
        }
        let a = Attention(sessionID: "s", kind: .permission, title: p.title, options: options)
        #expect(a.denyOption?.label == "No")
        #expect(a.allowOption?.label == "Yes")

        let codex = ScreenPrompt.Option(label: "No, and tell Codex what to do differently", keys: ["\u{1b}"])
        #expect(codex.role(in: .permission) == .deny)
        // Unclear labels are never a deny, and question choices are never allow or deny.
        #expect(ScreenPrompt.Option(label: "Maybe later", keys: ["3"]).role(in: .permission) == .other)
        #expect(ScreenPrompt.Option(label: "No", keys: ["2"]).role(in: .question) == .other)
    }

    @Test func screenCardsFromBothReadersDenyWithNo() throws {
        let (d, _) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let codex = """
          Would you like to run the following command?
          $ touch made.txt
        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for commands that start with `touch made.txt` (p)
          3. No, and tell Codex what to do differently (esc)
          Press enter to confirm or esc to cancel
        """
        let claude = """
         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don’t ask again for: curl -sI https://example.com
           3. No
         Esc to cancel · Tab to amend
        """
        for (harness, screen) in [("codex", codex), ("claude", claude)] {
            let p = try #require(ScreenPromptReader.read(harness: harness, lines: screen.components(separatedBy: "\n")))
            let a = d.promptCard(p, sessionID: "s", id: "a", version: 1, createdAt: Date())
            let deny = try #require(a.denyOption, "\(harness)")
            #expect(deny.label.hasPrefix("No"), "\(harness)")
            #expect(!a.isAllowing(deny), "\(harness)")
            #expect(a.allowOption?.role == .allow && a.allowOption?.id != deny.id, "\(harness)")
            #expect(a.options.filter { $0.role == .allowAlways }.count == 1, "\(harness)")
        }
    }

    @Test func questionCardsAreOther() throws {
        let flow = try #require(ClaudeQuestionFlow(toolInput: ["questions": [["question": "Pick", "options": [["label": "No"], ["label": "Yes"]]]]]))
        let a = flow.attention(sessionID: "s", id: "a", payload: [:], createdAt: Date())
        #expect(a.options.allSatisfy { $0.role == .other })
        #expect(a.denyOption == nil)
    }

    @Test func oscBlockedPermissionHasRoles() throws {
        let script = "sleep 0.2; printf '\\033]7501;?\\007'; sleep 0.2; printf '\\033]7501;state=blocked:kind=permission\\007'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "claude"))
        guard case .attentionRaised(let a)? = c.waitEvent({ if case .attentionRaised = $0 { return true }; return false }) else {
            Issue.record("no card"); return
        }
        // No guessed keys: screen sync fills in the menu's real choices, and until then the card
        // points at the terminal.
        #expect(a.options.isEmpty)
        #expect(a.detail == "The agent is waiting on a prompt in its terminal.")
    }

    // MARK: F15 OSC handshake

    @Test func oscWithoutTheProbeIsIgnored() throws {
        let script = "sleep 0.3; printf '\\033]7501;state=blocked:kind=permission\\007'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "claude"))
        #expect(c.waitEvent(timeout: 1.5, { if case .attentionRaised = $0 { return true }; return false }) == nil)
    }

    @Test func oscMessagesAreCappedAndOneLine() throws {
        let long = Data(("line one\nline two " + String(repeating: "x", count: 500)).utf8).base64EncodedString()
        let p = try #require(ProgramStatus.parse(fields: "state=working:msg=\(long)"))
        let m = try #require(p.message)
        #expect(m.hasPrefix("line one line two"))
        #expect(m.count <= ProgramStatus.maxMessageLength)
    }

    // MARK: F1 subagent hooks

    @Test func subagentToolCallAfterStopKeepsTheSessionDone() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        try sendHook(path, "UserPromptSubmit", s.id, #"{"prompt":"go"}"#)
        try sendHook(path, "Stop", s.id, #"{"last_assistant_message":"ok"}"#)
        #expect(waitState(c, .done) != nil)
        try sendHook(path, "PostToolUse", s.id, #"{"agent_id":"a1","tool_name":"Read","tool_use_id":"t9"}"#)
        #expect(waitState(c, .working, timeout: 1.5) == nil)
        // A main-agent event still moves it.
        try sendHook(path, "UserPromptSubmit", s.id, #"{"prompt":"again"}"#)
        #expect(waitState(c, .working) != nil)
    }

    @Test func isSubagentEventNeedsANonEmptyAgentID() {
        #expect(Daemon.isSubagentEvent(["agent_id": "a1"]))
        #expect(!Daemon.isSubagentEvent(["agent_id": ""]))
        #expect(!Daemon.isSubagentEvent(["tool_name": "Read"]))
    }

    // MARK: F5 metrics

    @Test func unchangedStatusLineDoesNotMoveLastRequest() throws {
        let payload = #"{"session_id":"x","cost":{"total_cost_usd":1.5},"context_window":{"context_window_size":200000,"current_usage":{"input_tokens":10,"cache_read_input_tokens":90}}}"#
        let s = try #require(StatusLineSample.parse(Data(payload.utf8)))
        var m = SessionMetrics()
        let t1 = Date(timeIntervalSince1970: 1000), t2 = Date(timeIntervalSince1970: 1010)
        s.apply(to: &m, now: t1)
        #expect(m.lastRequestAt == t1)
        let before = m
        s.apply(to: &m, now: t2)
        #expect(m == before)
        var next = s; next.costUSD = 1.6
        next.apply(to: &m, now: t2)
        #expect(m.lastRequestAt == t2)
    }

    // MARK: F7 menu shape

    @Test func quotedNumberedListIsNotAClaudeMenu() {
        let echoed = ["> 1. add a login page", "  2. fix the tests", "", "⏺ Working on it"]
        #expect(ScreenPromptReader.read(harness: "claude", lines: echoed) == nil)
        let noHint = ["Here is the plan", "❯ 1. Add a page", "  2. Fix tests", "", "> "]
        #expect(ScreenPromptReader.read(harness: "claude", lines: noHint) == nil)
    }

    // MARK: F12 risk

    @Test(arguments: ["PATH=./bin ls", "GIT_EXTERNAL_DIFF=./x git diff", "DYLD_INSERT_LIBRARIES=/tmp/x.dylib cat a",
                      "FOO=1 swift test", "find . -fls out", "find . -fprintf out %p", "swift test", "swift build",
                      "npm test", "cargo build", "pytest", "python3 -m pytest", "xcodebuild test -scheme A"])
    func riskyCommandsAreHigh(_ cmd: String) {
        #expect(RiskClassifier.classify(tool: "Bash", detail: cmd) == .high, "\(cmd)")
    }

    @Test func readOnlyCommandsStayLow() {
        for cmd in ["ls -la", "git status", "find . -name x", "rg foo"] {
            #expect(RiskClassifier.classify(tool: "Bash", detail: cmd) == .low, "\(cmd)")
        }
    }

    // MARK: F20 busy after typing

    @Test func justTypedSessionIsBusy() {
        #expect(!DeliveryRules.canTypeNow(state: .done, ready: false, openAttention: [], source: .system, typedAgo: 0.5))
        #expect(DeliveryRules.canTypeNow(state: .done, ready: false, openAttention: [], source: .system, typedAgo: 3))
    }

    // MARK: p1-9 key epoch

    @Test func delayedKeyIsDroppedWhenTheEpochMoves() throws {
        let out = FileManager.default.temporaryDirectory.appending(path: "keys\(UInt32.random(in: 0..<1_000_000)).txt").path
        // No echo, so the session prints nothing and its state stays put; cat logs what it was typed.
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", "stty -echo; exec cat > '\(out)'"]) }
        defer { d.stop(); try? FileManager.default.removeItem(atPath: out) }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        Thread.sleep(forTimeInterval: 0.5)
        d.queue.sync {
            guard let l = d.live[s.id] else { return }
            d.typeKeys([(Data("first\r".utf8), 0), (Data("late\r".utf8), 0.5)], into: l)
        }
        Thread.sleep(forTimeInterval: 0.15)
        d.queue.sync {
            d.bumpKeyEpoch(s.id)
            guard let l = d.live[s.id] else { return }
            d.typeKeys([(Data("next\r".utf8), 0), (Data("kept\r".utf8), 0.2)], into: l)
        }
        Thread.sleep(forTimeInterval: 1.0)
        let typed = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        #expect(typed.contains("first") && typed.contains("next") && typed.contains("kept"), "\(typed)")
        #expect(!typed.contains("late"), "\(typed)")
    }
}
