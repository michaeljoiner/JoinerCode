import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

struct ClosureLauncher: SessionLauncher {
    let make: @Sendable (Session) -> (String, [String])
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        let (exe, a) = make(session)
        return LaunchSpec(executable: exe, arguments: a, cwd: project.rootPath)
    }
}

/// Blocking test client.
final class TestClient {
    let fd: Int32
    var framer = LineFramer()
    var events: [ServerEvent] = []
    init(path: String) throws { fd = try UnixSocket.connect(path: path) }
    deinit { close(fd) }

    func send(_ c: Command, id: String = UUID().uuidString) {
        UnixSocket.writeAll(fd, try! JoinerWire.line(CommandEnvelope(requestID: id, command: c)))
    }

    func readBytes(timeout: TimeInterval = 5, until done: (Data) -> Bool) -> Data {
        var all = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while !done(all) {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, Int32(max(0, deadline.timeIntervalSinceNow * 1000))) <= 0 { break }
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            all.append(contentsOf: buf[0..<n])
        }
        return all
    }

    func waitEvent(timeout: TimeInterval = 5, _ match: (ServerEvent) -> Bool) -> ServerEvent? {
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            while let l = framer.nextLine() {
                if let e = try? JoinerWire.decoder.decode(ServerEvent.self, from: l), match(e) { return e }
            }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, Int32(max(0, deadline.timeIntervalSinceNow * 1000))) <= 0 { return nil }
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return nil }
            framer.append(Data(buf[0..<n]))
        }
    }
}

func makeDaemon(_ make: @escaping @Sendable (Session) -> (String, [String])) throws -> (Daemon, String) {
    let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sock = dir.appending(path: "s.sock")
    let d = Daemon(launcher: ClosureLauncher(make: make),
                   configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                        loginPATH: "/usr/bin:/bin", stopGrace: 1))
    try d.start()
    return (d, sock.path)
}

func startSession(_ c: TestClient, harness: String = "generic") -> Session? {
    let project = Project(name: "T", kind: .other, rootPath: "/tmp")
    c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
    _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
    c.send(.upsertProject(project))
    c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: harness)), id: "new")
    var session: Session?
    _ = c.waitEvent { e in
        if case .sessionUpserted(let s) = e { session = s }
        if case .reply(let id, _, _, _) = e, id == "new" { return true }
        return false
    }
    return session
}

@Suite(.serialized) struct AccountPolicyDaemonTests {
    @Test func daemonRefusesADisallowedAccountAndAcceptsAnAllowedOne() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["5"]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))
        let bad = Account(id: "bad", harnessID: "generic", label: "Max", provider: .anthropic, auth: .subscription)
        let ok = Account(id: "ok", harnessID: "generic", label: "Key", provider: .other, auth: .apiKey)
        c.send(.upsertAccount(bad)); c.send(.upsertAccount(ok))
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "generic", accountID: "bad")), id: "bad-new")
        var refusal: String?
        var refused = false
        _ = c.waitEvent {
            if case .reply(let id, let success, let error, _) = $0, id == "bad-new" { refused = !success; refusal = error; return true }
            return false
        }
        #expect(refused)
        #expect(refusal?.contains("Max can't be used with") == true)
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "generic", accountID: "ok")), id: "ok-new")
        var accepted = false
        _ = c.waitEvent {
            if case .reply(let id, let success, _, _) = $0, id == "ok-new" { accepted = success; return true }
            return false
        }
        #expect(accepted)
    }
}

@Suite struct DaemonKitTests {
    @Test func ringBufferWraps() {
        var r = RingBuffer(capacity: 8)
        r.append(Data("abcdef".utf8))
        #expect(String(decoding: r.contents(), as: UTF8.self) == "abcdef")
        r.append(Data("ghij".utf8))
        #expect(String(decoding: r.contents(), as: UTF8.self) == "cdefghij")
        r.append(Data("klmnopqrstu".utf8))
        #expect(String(decoding: r.contents(), as: UTF8.self) == "nopqrstu")
        r.append(Data("1".utf8)); r.append(Data("23".utf8))
        #expect(String(decoding: r.contents(), as: UTF8.self) == "qrstu123")
    }

    @Test func framingAcrossPartialReads() {
        var f = LineFramer()
        #expect(f.push(Data("{\"a\":".utf8)).isEmpty)
        let lines = f.push(Data("1}\n{\"b\":2}\n{\"c".utf8))
        #expect(lines.count == 2)
        #expect(String(decoding: lines[1], as: UTF8.self) == "{\"b\":2}")
        #expect(f.push(Data(":3}\n".utf8)).count == 1)
        f.append(Data("x\nraw".utf8))
        #expect(f.nextLine() != nil)
        #expect(String(decoding: f.drainRemainder(), as: UTF8.self) == "raw")
    }

    @Test func attachReplaysOutput() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/echo", ["hello"]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("hello") }
        #expect(String(decoding: out, as: UTF8.self).contains("hello"))
    }

    @Test func staleAttentionAnswerRejected() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))

        let hook = try UnixSocket.connect(path: path)
        var msg = Data("{\"hook\":\"Notification\",\"session\":\"\(s.id)\"}\n".utf8)
        msg.append(Data(#"{"message":"Claude needs your permission to use Bash"}"#.utf8))
        UnixSocket.writeAll(hook, msg)
        shutdown(hook, SHUT_WR)
        defer { close(hook) }

        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0 { raised = a; return true }; return false }
        let a = try #require(raised)

        ctl.send(.answer(attentionID: a.id, version: a.version + 5, optionID: "allow", text: nil), id: "stale")
        let stale = ctl.waitEvent { if case .reply("stale", _, _, _) = $0 { return true }; return false }
        guard case .reply(_, let ok, _, _)? = stale else { Issue.record("no reply"); return }
        #expect(ok == false)

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "allow", text: nil), id: "good")
        var resolved = false
        _ = ctl.waitEvent { e in
            if case .attentionResolved = e { resolved = true }
            if case .reply("good", _, _, _) = e { return true }
            return false
        }
        #expect(resolved)
        ctl.send(.stopSession(id: s.id))
        let exited = ctl.waitEvent { if case .sessionUpserted(let x) = $0 { return x.state == .exited }; return false }
        #expect(exited != nil)
    }

    @Test func askUserHoldsUntilAnswered() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        let args = #"{"question":"Ship it?","options":[{"id":"y","label":"Yes"},{"id":"n","label":"No"}]}"#
        // The call comes from the agent's bridge, with its session token, as in a real session.
        let agent = try TestClient(path: path)
        agent.send(.hello(ClientHello(client: .cli, clientVersion: "t", sessionToken: d.sessionToken(for: s.id))))
        agent.send(.callTool(sessionID: s.id, name: "ask_user", argumentsJSON: args), id: "ask")
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0 { raised = a; return true }; return false }
        let a = try #require(raised)
        #expect(a.kind == .question && a.acceptsText && a.options.map(\.label) == ["Yes", "No"])
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "n", text: nil))
        let result = agent.waitEvent { if case .toolResult("ask", _, _) = $0 { return true }; return false }
        guard case .toolResult(_, let ok, let content)? = result else { Issue.record("no tool result"); return }
        #expect(ok && content.contains("No"))
    }

    @Test func askUserReturnsStillWaitingAndHandsOverALaterAnswer() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.askSlice = 0.3 }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        let agent = try TestClient(path: path)
        agent.send(.hello(ClientHello(client: .cli, clientVersion: "t", sessionToken: d.sessionToken(for: s.id))))
        agent.send(.callTool(sessionID: s.id, name: "ask_user", argumentsJSON: #"{"question":"Ship it?","options":[{"id":"y","label":"Yes"}]}"#), id: "ask1")
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0 { raised = a; return true }; return false }
        let a = try #require(raised)
        // The slice ends: the call returns, the question stays up.
        let first = agent.waitEvent { if case .toolResult("ask1", _, _) = $0 { return true }; return false }
        guard case .toolResult(_, let ok1, let text1)? = first else { Issue.record("no first result"); return }
        #expect(ok1 && text1.contains("still_waiting") && text1.contains(a.id))
        // Answered between calls: the next call gets it at once.
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "y", text: nil))
        _ = ctl.waitEvent { if case .attentionResolved(let id, _) = $0 { return id == a.id }; return false }
        agent.send(.callTool(sessionID: s.id, name: "ask_user", argumentsJSON: #"{"attentionId":"\#(a.id)"}"#), id: "ask2")
        let second = agent.waitEvent { if case .toolResult("ask2", _, _) = $0 { return true }; return false }
        guard case .toolResult(_, let ok2, let text2)? = second else { Issue.record("no second result"); return }
        #expect(ok2 && text2.contains("Yes"))
    }

    @Test func notifyUserRaisesIdleAttention() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        let agent = try TestClient(path: path)
        agent.send(.hello(ClientHello(client: .cli, clientVersion: "t", sessionToken: d.sessionToken(for: s.id))))
        agent.send(.callTool(sessionID: s.id, name: "notify_user", argumentsJSON: #"{"title":"Build done","body":"All green"}"#), id: "n")
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0 { raised = a; return true }; return false }
        #expect(raised?.kind == .idle && raised?.title == "Build done" && raised?.detail == "All green")
        let result = agent.waitEvent { if case .toolResult("n", _, _) = $0 { return true }; return false }
        guard case .toolResult(_, let ok, _)? = result else { Issue.record("no tool result"); return }
        #expect(ok)
    }
}
