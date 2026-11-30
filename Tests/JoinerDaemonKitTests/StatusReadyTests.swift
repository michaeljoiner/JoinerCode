import Testing
import Foundation
import Darwin
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Sends one hook; PreToolUse, PostToolUse and UserPromptSubmit wait for the daemon's answer line.
private func sendHook(_ path: String, _ event: String, _ sid: String, _ payload: String) throws {
    let fd = try UnixSocket.connect(path: path)
    defer { close(fd) }
    UnixSocket.writeAll(fd, Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\"}\n\(payload)".utf8))
    shutdown(fd, SHUT_WR)
    guard Daemon.hookWantsAnswer(event) else { return }
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    _ = poll(&p, 1, 3000)
}

private func ask(_ c: TestClient, _ cmd: Command, id: String) -> (ok: Bool, error: String?, payload: String?)? {
    c.send(cmd, id: id)
    var out: (Bool, String?, String?)?
    _ = c.waitEvent { e in
        if case .reply(let rid, let ok, let err, let payload) = e, rid == id { out = (ok, err, payload); return true }
        return false
    }
    return out
}

private func waitState(_ c: TestClient, _ state: SessionState, timeout: TimeInterval = 5) -> Session? {
    guard case .sessionUpserted(let s)? = c.waitEvent(timeout: timeout, {
        if case .sessionUpserted(let x) = $0 { return x.state == state }; return false
    }) else { return nil }
    return s
}

/// Records compactions; OpenCode-style sessions can compact once the daemon has their id.
final class CompactRecorder: CompactingLauncher, @unchecked Sendable {
    let calls = Mutex<[String?]>([])
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        LaunchSpec(executable: "/bin/cat", arguments: [], cwd: project.rootPath)
    }
    func canCompact(session: Session) -> Bool { session.harnessID == "opencode" }
    func compact(session: Session, conversationID: String?) async throws { calls.withLock { $0.append(conversationID) } }
}

@Suite struct StatusReadyTests {
    @Test func worktreeTrustIsAddedWithoutTouchingTheRest() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc-trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: ".claude.json")
        let before = #"{"numStartups":7,"projects":{"/r":{"hasTrustDialogAccepted":true,"allowedTools":["x"]},"/r/w":{"lastCost":1.5}}}"#
        try Data(before.utf8).write(to: file)
        chmod(file.path, 0o600)

        #expect(Daemon.addClaudeTrust(paths: ["/r/w", "/r/v"], configFile: file) == nil)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let projects = try #require(obj["projects"] as? [String: Any])
        #expect(obj["numStartups"] as? Int == 7)
        #expect((projects["/r"] as? [String: Any])?["allowedTools"] as? [String] == ["x"])
        #expect((projects["/r/w"] as? [String: Any])?["hasTrustDialogAccepted"] as? Bool == true)
        #expect((projects["/r/w"] as? [String: Any])?["lastCost"] as? Double == 1.5)
        #expect((projects["/r/v"] as? [String: Any])?["hasTrustDialogAccepted"] as? Bool == true)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [".claude.json"])
        // Already trusted: nothing to write, and a missing file is reported, not created.
        #expect(Daemon.addClaudeTrust(paths: ["/r/w"], configFile: file) == nil)
        #expect(Daemon.addClaudeTrust(paths: ["/x"], configFile: dir.appending(path: "none.json")) != nil)
    }

    @Test func trustMenuSelectionIsReadFromTheScreen() {
        let opening = "Quick safety check: Is this a project you created or one you trust?\n\n ❯ No, exit\n   Yes, I trust this folder\n\n Enter to confirm · Esc to cancel"
        let moved = "Quick safety check\n\n   No, exit\n ❯ Yes, I trust this folder\n"
        #expect(Daemon.trustMenu(screen: opening) == (true, true, false))
        #expect(Daemon.trustMenu(screen: moved) == (true, true, true))
        #expect(Daemon.trustMenu(screen: "> working on it") == (true, false, nil))
        // Keys come one per entry so they can be typed apart, and only as many as the selection needs.
        #expect(Daemon.trustKeys(yes: true, selection: false) == ["\u{1b}[B", "\r"])
        #expect(Daemon.trustKeys(yes: true, selection: true) == ["\r"])
        #expect(Daemon.trustKeys(yes: false, selection: true) == ["\u{1b}[A", "\r"])
        #expect(Daemon.trustKeys(yes: false, selection: false) == ["\r"])
        // Unread screen: assume the menu is where it opens.
        #expect(Daemon.trustKeys(yes: true, selection: nil) == ["\u{1b}[B", "\r"])
    }

    @Test func trustAnsweredInTheTerminalThenSessionStartShowsReady() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", "sleep 0.2; printf 'Yes, I trust this folder'; sleep 5"]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        guard case .attentionRaised(let a)? = c.waitEvent({ if case .attentionRaised = $0 { return true }; return false }) else {
            Issue.record("no trust question"); return
        }
        #expect(a.title == "Trust this folder?")
        #expect(waitState(c, .needsInput) != nil)

        try sendHook(path, "SessionStart", s.id, #"{"session_id":"c1","source":"startup"}"#)
        let resolved = c.waitEvent { if case .attentionResolved(let id, _) = $0 { return id == a.id }; return false }
        #expect(resolved != nil)
        #expect(waitState(c, .ready) != nil)
    }

    @Test func oscIdleAfterTheTrustQuestionShowsReady() throws {
        let script = "sleep 0.2; printf 'Yes, I trust this folder'; sleep 0.4; printf '\\033]7501;?\\007'; printf '\\033]7501;state=idle\\007'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "claude"))
        #expect(waitState(c, .needsInput) != nil)
        #expect(waitState(c, .ready) != nil)
    }

    @Test func clearMakesTheNextPromptAFirstPromptAgain() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        try sendHook(path, "UserPromptSubmit", s.id, #"{"prompt":"go"}"#)
        try sendHook(path, "Stop", s.id, #"{"last_assistant_message":"ok"}"#)
        #expect(waitState(c, .done) != nil)
        try sendHook(path, "SessionStart", s.id, #"{"session_id":"c2","source":"clear"}"#)
        #expect(waitState(c, .ready) != nil)
    }

    @Test func messageWaitsWhileAToolIsStillOpen() throws {
        // OSC done arrives, then a PreToolUse for a new turn whose `working` the OSC filter drops:
        // the state still says done, but a tool is in flight, so the message waits.
        let script = "sleep 0.2; printf '\\033]7501;?\\007'; printf '\\033]7501;state=done\\007'; sleep 6"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        #expect(waitState(c, .done) != nil)
        try sendHook(path, "PreToolUse", s.id, #"{"tool_name":"Read","tool_use_id":"t1"}"#)

        let r = try #require(ask(c, .message(sessionID: s.id, text: "hold on"), id: "m1"))
        #expect(r.ok)
        #expect(r.payload?.contains("queued") == true)

        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\"}\n".utf8))
        try sendHook(path, "PostToolUse", s.id, #"{"tool_name":"Read","tool_use_id":"t1"}"#)
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("hold on") }
        #expect(String(decoding: out, as: UTF8.self).contains("hold on"))
    }

    @Test func compactGoesThroughTheHarnessAPI() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let recorder = CompactRecorder()
        let d = Daemon(launcher: recorder, configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                                                loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        defer { d.stop() }
        let c = try TestClient(path: sock.path)
        let s = try #require(startSession(c, harness: "opencode"))

        let busy = try #require(ask(c, .sessionAction(sessionID: s.id, action: .compact), id: "c0"))
        #expect(!busy.ok)

        d.apply(outcome: HookOutcome(newState: .done, conversationID: "ses_abc"), to: s.id)
        #expect(waitState(c, .done) != nil)
        let r = try #require(ask(c, .sessionAction(sessionID: s.id, action: .compact), id: "c1"))
        #expect(r.ok)
        #expect(recorder.calls.withLock { $0 } == ["ses_abc"])
    }

    @Test func attachReplaysACappedTailWithoutQueries() throws {
        let line = String(repeating: "x", count: 70)
        let script = "printf '\\033[c'; i=0; while [ $i -lt 20000 ]; do echo \"line $i \(line)\"; i=$((i+1)); done; printf 'END\\033[6n'; sleep 10"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        // Follow the live stream until the script is done printing, then attach again.
        let first = try TestClient(path: path)
        UnixSocket.writeAll(first.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":120,\"rows\":32}\n".utf8))
        let live = first.readBytes(timeout: 10) { String(decoding: $0.suffix(64), as: UTF8.self).contains("END") }
        #expect(String(decoding: live.suffix(64), as: UTF8.self).contains("END"))
        let a = try TestClient(path: path)
        UnixSocket.writeAll(a.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":120,\"rows\":32}\n".utf8))
        let replay = a.readBytes(timeout: 2) { String(decoding: $0.suffix(64), as: UTF8.self).contains("END") }
        let text = String(decoding: replay, as: UTF8.self)
        #expect(text.contains("line 19999"))
        #expect(replay.count <= ReplayPlanner.liveCap + 1024)
        #expect(!text.contains("\u{1b}[c") && !text.contains("\u{1b}[6n"))
        #expect(!text.contains("line 0 "))
    }
}

@Suite struct DeliveryInFlightTests {
    @Test func inFlightToolsPairByID() {
        var t = InFlightTools()
        t.start("a"); t.start("b"); t.start(nil)
        #expect(t.count == 3)
        t.finish("a"); t.finish("zzz")   // unknown id: nothing to match, an anonymous one closes
        #expect(t.count == 1)
        t.finish("b")
        #expect(t.count == 0)
        t.start("c"); t.reset()
        #expect(t.count == 0)
    }

    @Test func idleStatesWaitWhileAToolIsOpen() {
        #expect(!DeliveryRules.canTypeNow(state: .done, ready: false, openAttention: [], source: .user, toolsInFlight: 1))
        #expect(!DeliveryRules.canTypeNow(state: .ready, ready: true, openAttention: [], source: .user, toolsInFlight: 2))
        #expect(DeliveryRules.canTypeNow(state: .done, ready: false, openAttention: [], source: .user, toolsInFlight: 0))
        // A question the agent asked mid-tool (AskUserQuestion) still takes the user's answer.
        #expect(DeliveryRules.canTypeNow(state: .needsInput, ready: false, openAttention: [.question], source: .user, toolsInFlight: 1))
    }
}
