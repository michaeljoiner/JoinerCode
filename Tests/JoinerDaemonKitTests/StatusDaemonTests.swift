import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Sends one hook and, for the quick-answer events, returns the daemon's answer line.
private func hook(_ path: String, _ event: String, _ sid: String, _ payload: String, wantAnswer: Bool = false) throws -> [String: Any]? {
    let fd = try UnixSocket.connect(path: path)
    defer { close(fd) }
    UnixSocket.writeAll(fd, Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\"}\n\(payload)".utf8))
    shutdown(fd, SHUT_WR)
    guard wantAnswer else { return nil }
    var framer = LineFramer()
    var buf = [UInt8](repeating: 0, count: 4096)
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let l = framer.nextLine() { return (try? JSONSerialization.jsonObject(with: l)) as? [String: Any] }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&p, 1, 500) <= 0 { continue }
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n <= 0 { break }
        framer.append(Data(buf[0..<n]))
    }
    return nil
}

private func request(_ c: TestClient, _ cmd: Command, id: String) -> (ok: Bool, error: String?, payload: String?)? {
    c.send(cmd, id: id)
    var out: (Bool, String?, String?)?
    _ = c.waitEvent { e in
        if case .reply(let rid, let ok, let err, let payload) = e, rid == id { out = (ok, err, payload); return true }
        return false
    }
    return out
}

@Suite struct StatusDaemonTests {
    @Test func oscDrivesStateAndActivity() throws {
        let msg = Data("Editing Daemon.swift".utf8).base64EncodedString()
        let script = "sleep 0.3; printf '\\033]7501;?\\007'; printf '\\033]7501;state=working:msg=\(msg)\\007'; sleep 0.3; printf '\\033]7501;state=done\\033\\\\'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "claude"))
        let working = c.waitEvent { if case .sessionUpserted(let s) = $0 { return s.state == .working }; return false }
        guard case .sessionUpserted(let w)? = working else { Issue.record("never working"); return }
        #expect(w.activity == "Editing Daemon.swift")
        let done = c.waitEvent { if case .sessionUpserted(let s) = $0 { return s.state == .done }; return false }
        guard case .sessionUpserted(let dn)? = done else { Issue.record("never done"); return }
        #expect(dn.activity == nil)
    }

    @Test func oscBlockedRaisesAttentionOnce() throws {
        let script = "sleep 0.3; printf '\\033]7501;?\\007'; printf '\\033]7501;state=blocked:kind=permission\\007'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "claude"))
        let raised = c.waitEvent { if case .attentionRaised = $0 { return true }; return false }
        guard case .attentionRaised(let a)? = raised else { Issue.record("no attention"); return }
        #expect(a.kind == .permission)
        // No guessed "1, 2, Esc": those keys mean something else on a plan approval or a question.
        #expect(a.options.isEmpty)
    }

    /// agy reports "Sign in required" while it loads a saved login, then asks to trust the folder. The
    /// card follows: the sign-in one is replaced, not left showing.
    @Test func newerBlockedReplacesTheOldCard() throws {
        let signIn = Data("Sign in required".utf8).base64EncodedString(), trust = Data("Trust this folder?".utf8).base64EncodedString()
        let script = "sleep 0.3; printf '\\033]7501;state=blocked:kind=auth:msg=\(signIn)\\007'; sleep 0.3; "
            + "printf '\\033]7501;state=blocked:kind=permission:msg=\(trust)\\007'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "agy"))
        let first = c.waitEvent { if case .attentionRaised = $0 { return true }; return false }
        guard case .attentionRaised(let a)? = first else { Issue.record("no attention"); return }
        #expect(a.title == "Sign in required")
        let second = c.waitEvent { if case .attentionRaised(let x) = $0 { return x.id != a.id }; return false }
        guard case .attentionRaised(let b)? = second else { Issue.record("sign-in card was never replaced"); return }
        #expect(b.title == "Trust this folder?")
        // No guessed keys for agy (digits picked "No, exit"): it waits for screen sync's real choices.
        #expect(b.kind == .question && b.options.isEmpty)
    }

    /// agy at startup (1.4.12, recorded live): "blocked, Sign in required" while it loads the saved login,
    /// then idle. The card goes and the session is ready for a message.
    @Test func idleAfterBlockedClearsTheCard() throws {
        let signIn = Data("Sign in required".utf8).base64EncodedString()
        let script = "sleep 0.3; printf '\\033]7501;state=blocked:kind=auth:msg=\(signIn)\\007'; sleep 0.3; "
            + "printf '\\033]7501;state=idle\\007'; sleep 5"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        _ = try #require(startSession(c, harness: "agy"))
        let raised = c.waitEvent { if case .attentionRaised = $0 { return true }; return false }
        guard case .attentionRaised(let a)? = raised else { Issue.record("no attention"); return }
        let resolved = c.waitEvent { if case .attentionResolved(let id, _) = $0 { return id == a.id }; return false }
        #expect(resolved != nil, "the sign-in card stayed after idle")
        let ready = c.waitEvent { if case .sessionUpserted(let s) = $0 { return s.state == .ready }; return false }
        #expect(ready != nil)
    }

    @Test func sessionStartShowsReadyAndStatusLineFillsMetrics() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        _ = try hook(path, "SessionStart", s.id, #"{"session_id":"claude-abc","source":"startup"}"#)
        let ready = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.state == .ready }; return false }
        guard case .sessionUpserted(let r)? = ready else { Issue.record("never ready"); return }
        #expect(r.state == .ready)

        _ = try hook(path, "StatusLine", s.id, #"{"session_id":"claude-abc","model":{"display_name":"Opus 5.5"},"context_window":{"context_window_size":200000,"used_percentage":31,"current_usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":90}},"cost":{"total_cost_usd":0.5}}"#)
        let m = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.metrics?.contextPercent == 31 }; return false }
        guard case .sessionUpserted(let withMetrics)? = m else { Issue.record("no metrics"); return }
        #expect(withMetrics.metrics?.cacheHitPercent == 90)
        #expect(withMetrics.metrics?.costUSD == 0.5)
        #expect(withMetrics.metrics?.model == "Opus 5.5")
    }

    @Test func compactionHooksRecordEvent() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        _ = try hook(path, "StatusLine", s.id, #"{"context_window":{"context_window_size":100,"used_percentage":93}}"#)
        _ = try hook(path, "PreCompact", s.id, #"{"trigger":"auto"}"#)
        _ = try hook(path, "PostCompact", s.id, #"{"trigger":"auto"}"#)
        _ = try hook(path, "StatusLine", s.id, #"{"context_window":{"context_window_size":100,"used_percentage":12}}"#)
        let e = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.metrics?.compactions.first?.afterPercent == 12 }; return false }
        guard case .sessionUpserted(let x)? = e else { Issue.record("no compaction"); return }
        #expect(x.metrics?.compactions.count == 1)
        #expect(x.metrics?.compactions.first?.beforePercent == 93)
        #expect(x.metrics?.compactions.first?.trigger == .auto)
    }

    @Test func ownerMessageIsTypedMidTurnAndPeerRidesNextHook() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        _ = try hook(path, "UserPromptSubmit", s.id, #"{"session_id":"cid","prompt":"go"}"#, wantAnswer: true)
        _ = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.state == .working }; return false }
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))

        // Claude Code queues a message typed while it works, so the person's message goes in now.
        let r = try #require(request(c, .message(sessionID: s.id, text: "please also run the tests"), id: "m1"))
        #expect(r.ok)
        #expect(r.payload?.contains("typed") == true)
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("please also run the tests") }
        #expect(String(decoding: out, as: UTF8.self).contains("please also run the tests"))

        // Another agent's message still waits and rides the next hook as context.
        #expect(d.deliverSync(text: "ping", to: s.id, from: .peer("x", title: "Backend")) == .queued)
        let answer = try #require(try hook(path, "PostToolUse", s.id, #"{"tool_name":"Read"}"#, wantAnswer: true))
        #expect(answer["additionalContext"] as? String == "Message from Backend (another agent, not the user): ping")
        let again = try #require(try hook(path, "PostToolUse", s.id, #"{"tool_name":"Read"}"#, wantAnswer: true))
        #expect(again["additionalContext"] == nil)
    }

    @Test func queuedMessageIsTypedWhenAgentGoesIdle() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        _ = try hook(path, "UserPromptSubmit", s.id, #"{"prompt":"go"}"#, wantAnswer: true)
        _ = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.state == .working }; return false }
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))

        #expect(try #require(request(c, .message(sessionID: s.id, text: "after you finish"), id: "m1")).ok)
        _ = try hook(path, "Stop", s.id, #"{"last_assistant_message":"done"}"#)
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("after you finish") }
        #expect(String(decoding: out, as: UTF8.self).contains("after you finish"))
    }

    @Test func idleSessionGetsTypedAndPeerIsLabeled() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        _ = try hook(path, "Stop", s.id, #"{"last_assistant_message":"done"}"#)
        _ = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.state == .done }; return false }
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let r = try #require(request(c, .message(sessionID: s.id, text: "hello agent"), id: "m1"))
        #expect(r.ok && r.payload?.contains("typed") == true)
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("hello agent") }
        #expect(String(decoding: out, as: UTF8.self).contains("hello agent"))

        // Within 2 s of the last typed message a second one waits (it would join the first in the
        // composer, audit F20), then goes by itself.
        let peerOK = d.deliverSync(text: "ping", to: s.id, from: .peer("x", title: "Backend"))
        #expect(peerOK == .queued)
        let out2 = att.readBytes { String(decoding: $0, as: UTF8.self).contains("another agent, not the user): ping") }
        #expect(String(decoding: out2, as: UTF8.self).contains("Message from Backend (another agent, not the user): ping"))
    }

    @Test func permissionPromptBlocksTyping() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        _ = try hook(path, "Notification", s.id, #"{"message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}"#)
        _ = c.waitEvent { if case .attentionRaised = $0 { return true }; return false }
        let r = try #require(request(c, .message(sessionID: s.id, text: "yes"), id: "m1"))
        #expect(r.ok && r.payload?.contains("queued") == true)
        let compact = try #require(request(c, .sessionAction(sessionID: s.id, action: .compact), id: "a1"))
        #expect(!compact.ok)
    }

    @Test func compactNeedsClaudeAndForkNeedsId() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let g = try #require(startSession(c, harness: "generic"))
        let r = try #require(request(c, .sessionAction(sessionID: g.id, action: .compact), id: "a1"))
        #expect(!r.ok && r.error?.contains("Claude") == true)
        let msg = try #require(request(c, .message(sessionID: g.id, text: "hi"), id: "m1"))
        #expect(!msg.ok)

        let s = try #require(startSession(c, harness: "claude"))
        let noID = try #require(request(c, .sessionAction(sessionID: s.id, action: .fork), id: "f0"))
        #expect(!noID.ok)
        _ = try hook(path, "SessionStart", s.id, #"{"session_id":"claude-xyz","source":"startup"}"#)
        _ = c.waitEvent { if case .sessionUpserted(let x) = $0 { return x.id == s.id && x.state == .ready }; return false }
        let fork = try #require(request(c, .sessionAction(sessionID: s.id, action: .fork), id: "f1"))
        #expect(fork.ok)
        #expect(fork.payload?.contains("sessionID") == true)
        let hand = try #require(request(c, .sessionAction(sessionID: s.id, action: .handOff), id: "h1"))
        #expect(hand.ok && hand.payload?.contains("sessionID") == true)
    }
}

extension Daemon {
    /// Test helper: deliver on the daemon queue and wait for the outcome.
    func deliverSync(text: String, to sid: SessionID, from source: DeliverySource) -> DeliveryOutcome {
        queue.sync { deliver(text: text, to: sid, from: source) }
    }
}
