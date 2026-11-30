import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A stand-in for Claude Code's inbox socket (code.claude.com/docs/en/cross-session-messaging): a unix
/// socket that takes newline-delimited JSON, an optional `{"type":"auth","token":...}` first line, then
/// `{"type":"user","message":{"role":"user","content":...},...}`. It records every line it reads.
final class FakeClaudeInbox: @unchecked Sendable {
    let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var got: [[String: Any]] = []
    private let arrived = DispatchSemaphore(value: 0)

    init() throws {
        let dir = "/tmp/jcm\(UInt32.random(in: 0..<1_000_000))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        path = dir + "/1.sock"
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = try UnixSocket.makeAddress(path: path)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, listen(fd, 4) == 0 else { throw UnixSocketError.syscall("bind", errno) }
        let fd = self.fd
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                var all = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(c, &buf, buf.count)
                    if n <= 0 { break }
                    all.append(contentsOf: buf[0..<n])
                }
                close(c)
                guard let self else { return }
                let lines = all.split(separator: 0x0A).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
                self.lock.lock(); self.got.append(contentsOf: lines); self.lock.unlock()
                self.arrived.signal()
            }
        }
    }

    /// Lines from the next connection, waiting up to `timeout`.
    func nextConnectionLines(timeout: TimeInterval = 5) -> [[String: Any]] {
        _ = arrived.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return got
    }

    func stop() {
        Darwin.shutdown(fd, SHUT_RDWR); close(fd)
        unlink(path)
    }
}

@Suite(.serialized) struct ClaudeMessagingTests {
    static let token = "tok-SECRET-4f1e9a"

    func daemonWithLog() throws -> (Daemon, String, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcm\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock"), log = dir.appending(path: "d.log")
        let d = Daemon(launcher: ClosureLauncher(make: { _ in ("/bin/cat", []) }),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", logger: DaemonLogger(fileURL: log), stopGrace: 1))
        try d.start()
        return (d, sock.path, log)
    }

    /// What `joiner hook` sends when Claude exported its messaging socket and token to the hook.
    func sendHook(_ path: String, event: String, session: String, socket: String, token: String?) throws {
        let h = try TestClient(path: path)
        var messaging: [String: Any] = ["socket": socket]
        if let token { messaging["token"] = token }
        let header: [String: Any] = ["hook": event, "session": session, "messaging": messaging]
        var msg = try JSONSerialization.data(withJSONObject: header)
        msg.append(0x0A)
        msg.append(Data("{}".utf8))
        UnixSocket.writeAll(h.fd, msg)
        shutdown(h.fd, SHUT_WR)
        _ = h.readBytes(timeout: 2) { _ in false }
    }

    func waitFor(_ timeout: TimeInterval = 5, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if cond() { return true }; usleep(20_000) }
        return cond()
    }

    @Test func framesFollowTheDocumentedWireFormat() throws {
        let data = ClaudeInbox.frames(text: "hello", token: Self.token)
        let lines = data.split(separator: 0x0A).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
        #expect(lines.count == 2)
        #expect(lines[0]["type"] as? String == "auth")
        #expect(lines[0]["token"] as? String == Self.token)
        #expect(lines[1]["type"] as? String == "user")
        #expect(lines[1]["priority"] as? String == "next")
        let message = lines[1]["message"] as? [String: Any]
        #expect(message?["role"] as? String == "user")
        #expect(message?["content"] as? String == "hello")
        // No token, no auth line (optional on macOS).
        let bare = ClaudeInbox.frames(text: "x", token: nil)
        #expect(bare.split(separator: 0x0A).count == 1)
    }

    @Test func addressNeverPrintsItsTokenAndBadInputIsRefused() {
        let a = ClaudeInboxAddress(socketPath: "/tmp/x.sock", token: Self.token, pid: 1, source: .hook)
        #expect(!String(describing: a).contains(Self.token))
        #expect(!"\(a)".contains(Self.token))
        #expect(ClaudeInbox.validToken("a b") == nil)
        #expect(ClaudeInbox.validToken("line\n{\"type\":\"user\"}") == nil)
        #expect(ClaudeInbox.validToken("") == nil)
        #expect(ClaudeInbox.validToken(Self.token) == Self.token)
        #expect(!ClaudeInbox.isOwnSocket("relative.sock"))
        #expect(!ClaudeInbox.isOwnSocket("/etc/hosts"))
    }

    @Test func hookReportedSocketCarriesMessagesWithoutTyping() throws {
        let inbox = try FakeClaudeInbox()
        defer { inbox.stop() }
        let (d, path, log) = try daemonWithLog()
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))

        // SessionStart re-reads the registry; the address the hook just reported must survive that.
        try sendHook(path, event: "SessionStart", session: s.id, socket: inbox.path, token: Self.token)
        #expect(waitFor { d.queue.sync { d.coord.extras.claudeInbox[s.id]?.source == .hook } })
        usleep(200_000)
        #expect(d.queue.sync { d.coord.extras.claudeInbox[s.id]?.socketPath } == inbox.path)

        let outcome = d.queue.sync { d.deliverMessage("build is green", to: s.id, fromPeer: nil, viaInbox: true) }
        #expect(outcome == .sentViaAPI)
        let lines = inbox.nextConnectionLines()
        #expect(lines.first?["type"] as? String == "auth")
        #expect(lines.first?["token"] as? String == Self.token)
        let content = (lines.last?["message"] as? [String: Any])?["content"] as? String
        #expect(content == "Message from JoinerCode: build is green")
        // Nothing went to the terminal queue.
        #expect(d.queue.sync { d.status.sessions[s.id]?.delivery.isEmpty ?? true })

        let logged = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(!logged.contains(Self.token))
    }

    @Test func goneSocketFallsBackToTheTerminalQueue() throws {
        let inbox = try FakeClaudeInbox()
        let (d, path, log) = try daemonWithLog()
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        try sendHook(path, event: "SessionStart", session: s.id, socket: inbox.path, token: Self.token)
        #expect(waitFor { d.queue.sync { d.coord.extras.claudeInbox[s.id]?.source == .hook } })

        inbox.stop()  // Claude exited or rebound its inbox.
        let outcome = d.queue.sync { d.deliverMessage("review is done", to: s.id, fromPeer: nil, viaInbox: true) }
        #expect(outcome == .sentViaAPI)
        // The failed send drops the address and hands the message to the typed path.
        #expect(waitFor { d.queue.sync { d.coord.extras.claudeInbox[s.id]?.source != .hook } })
        #expect(waitFor { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("delivering through the terminal") })
        let logged = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(!logged.contains(Self.token))

        // A path that isn't a live socket is never taken.
        try sendHook(path, event: "SessionStart", session: s.id, socket: inbox.path, token: Self.token)
        usleep(300_000)
        #expect(d.queue.sync { d.coord.extras.claudeInbox[s.id]?.source } != .hook)
    }

    @Test func messagingIsIgnoredForNonClaudeSessions() throws {
        let inbox = try FakeClaudeInbox()
        defer { inbox.stop() }
        let (d, path, _) = try daemonWithLog()
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "generic"))
        try sendHook(path, event: "SessionStart", session: s.id, socket: inbox.path, token: Self.token)
        usleep(300_000)
        #expect(d.queue.sync { d.coord.extras.claudeInbox[s.id] } == nil)
    }
}
