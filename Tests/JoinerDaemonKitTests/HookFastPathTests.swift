import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A daemon whose hook fast path files live in a temp folder, running `sleep` as every agent.
private func makeFastDaemon() throws -> (Daemon, String, URL) {
    let dir = FileManager.default.temporaryDirectory.appending(path: "jf\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sessions = dir.appending(path: "sessions")
    var cfg = Daemon.Configuration(socketURL: dir.appending(path: "s.sock"), stateURL: dir.appending(path: "state.json"),
                                   loginPATH: "/usr/bin:/bin", stopGrace: 1)
    cfg.hookFilesDirectory = sessions
    let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/sleep", ["30"]) }, configuration: cfg)
    try d.start()
    return (d, dir.appending(path: "s.sock").path, sessions)
}

/// One hook connection as `joiner hook` makes it. Returns the answer line when `wantAnswer`.
@discardableResult
private func hook(_ path: String, _ event: String, _ sid: String, _ payload: String, nowait: Bool = false,
                  wantAnswer: Bool = false) throws -> [String: Any]? {
    let fd = try UnixSocket.connect(path: path)
    defer { close(fd) }
    let extra = nowait ? ",\"nowait\":1" : ""
    let message = Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\"\(extra)}\n\(payload)".utf8)
    // As `joiner hook` does: room for the whole message, so a busy daemon doesn't hold up the write.
    var room = Int32(message.count + 1024)
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    #expect(UnixSocket.writeAll(fd, message), "the whole hook fits in the socket without the daemon reading")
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

/// Waits until the daemon queue has handled everything sent so far (hooks are read asynchronously).
private func settle(_ d: Daemon, _ seconds: TimeInterval = 0.3) {
    Thread.sleep(forTimeInterval: seconds)
    d.queue.sync {}
}

@Suite(.serialized) struct HookFastPathTests {
    private func start(_ d: Daemon, _ path: String, _ sessions: URL, role: SessionRole? = nil) throws -> (TestClient, Session) {
        let c = try TestClient(path: path)
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        c.send(.upsertProject(project))
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude", role: role)), id: "new")
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e { session = s }
            if case .reply(let id, _, _, _) = e, id == "new" { return true }
            return false
        }
        let s = try #require(session)
        // The launcher makes this folder for the session's settings.
        try FileManager.default.createDirectory(at: sessions.appending(path: s.id), withIntermediateDirectories: true)
        return (c, s)
    }

    private func quiet(_ sessions: URL, _ s: Session) -> Bool {
        FileManager.default.fileExists(atPath: sessions.appending(path: s.id).appending(path: "hook-quiet").path)
    }

    @Test func quietFileFollowsTheQueueAndANoWaitHookTakesNothing() throws {
        let (d, path, sessions) = try makeFastDaemon()
        defer { d.stop() }
        let (_, s) = try start(d, path, sessions)
        #expect(!quiet(sessions, s))

        // A hook that waits finds nothing queued: the quiet file appears.
        let first = try hook(path, "PostToolUse", s.id, #"{"tool_name":"Read"}"#, wantAnswer: true)
        #expect(first?["additionalContext"] == nil)
        #expect(quiet(sessions, s))
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .working)

        // A peer's message for the busy agent is queued, and the quiet file goes first.
        let outcome = d.queue.sync { d.deliver(text: "check the build", to: s.id, from: .peer("p1", title: "Peer")) }
        #expect(outcome == .queued)
        #expect(!quiet(sessions, s))

        // A hook that doesn't wait (it saw the file just before) is applied but takes nothing.
        try hook(path, "PostToolUse", s.id, #"{"tool_name":"Read"}"#, nowait: true)
        settle(d)
        #expect(d.queue.sync { d.status.sessions[s.id]?.delivery.items.count } == 1)
        #expect(!quiet(sessions, s))

        // The next hook asks, gets the message, and the file is back.
        let answer = try hook(path, "PostToolUse", s.id, #"{"tool_name":"Read"}"#, wantAnswer: true)
        #expect((answer?["additionalContext"] as? String)?.contains("check the build") == true)
        #expect(d.queue.sync { d.status.sessions[s.id]?.delivery.items.count } == 0)
        #expect(quiet(sessions, s))

        // The session ends: no hook of it may skip the daemon again.
        d.queue.sync { d.statusSessionEnded(s.id) }
        #expect(!quiet(sessions, s))
    }

    @Test func aCoordinatorAlwaysAsks() throws {
        let (d, path, sessions) = try makeFastDaemon()
        defer { d.stop() }
        let (_, s) = try start(d, path, sessions, role: .coordinator)
        _ = try hook(path, "UserPromptSubmit", s.id, #"{"prompt":"go"}"#, wantAnswer: true)
        _ = try hook(path, "PostToolUse", s.id, #"{"tool_name":"Read"}"#, wantAnswer: true)
        #expect(!quiet(sessions, s))
    }

    @Test func preToolUseIgnoresNoWaitAndStillAnswers() throws {
        let (d, path, sessions) = try makeFastDaemon()
        defer { d.stop() }
        let (_, s) = try start(d, path, sessions)
        let answer = try hook(path, "PreToolUse", s.id, #"{"tool_name":"Bash","tool_input":{"command":"ls"}}"#,
                              nowait: true, wantAnswer: true)
        #expect(answer?["decision"] as? String == "allow")
    }

    /// A big fast-path hook and the small one right after it apply in the order they were sent: a hook
    /// connection is read to its end in one turn.
    @Test func bigHookThenStopKeepsOrder() throws {
        let (d, path, sessions) = try makeFastDaemon()
        defer { d.stop() }
        let (_, s) = try start(d, path, sessions)
        let big = #"{"tool_name":"Read","tool_response":{"stdout":""# + String(repeating: "x", count: 900_000) + #""}}"#
        for _ in 0..<5 {
            // Hold the queue so both connections are waiting when it frees up.
            let gate = DispatchSemaphore(value: 0)
            d.queue.async { gate.wait() }
            try hook(path, "PostToolUse", s.id, big, nowait: true)
            try hook(path, "Stop", s.id, #"{"last_assistant_message":"done"}"#)
            gate.signal()
            settle(d)
            #expect(d.queue.sync { d.sessions[s.id]?.state } == .done)
        }
    }

    @Test func sessionIDsThatAreNotAFolderNameGetNoFile() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jfp\(UInt32.random(in: 0..<1_000_000))")
        var cfg = Daemon.Configuration(socketURL: dir.appending(path: "s.sock"), stateURL: dir.appending(path: "state.json"))
        cfg.hookFilesDirectory = dir.appending(path: "sessions")
        let d = Daemon(configuration: cfg)
        #expect(d.hookQuietPath("../etc") == nil)
        #expect(d.hookQuietPath("..") == nil)
        #expect(d.hookQuietPath("") == nil)
        #expect(d.hookQuietPath("abc") == dir.path + "/sessions/abc/hook-quiet")
    }
}

/// `joiner hook` itself against an in-process daemon: the built binary, never the live daemon.
@Suite(.serialized) struct HookFastPathCLITests {
    private static let joiner: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/debug/joiner")

    private func run(_ args: [String], socket: String, input: String) throws -> (code: Int32, out: String, ms: Double) {
        try #require(FileManager.default.isExecutableFile(atPath: Self.joiner.path), "build the joiner product first")
        let p = Process()
        p.executableURL = Self.joiner
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin", "JOINER_SOCKET": socket]
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        let t = Date()
        try p.run()
        try i.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try i.fileHandleForWriting.close()
        let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out, Date().timeIntervalSince(t) * 1000)
    }

    @Test func postToolUseSkipsTheRoundTripOnlyWhileNothingIsQueued() throws {
        let (d, path, sessions) = try makeFastDaemon()
        defer { d.stop() }
        let c = try TestClient(path: path)
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        c.send(.upsertProject(project))
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude")), id: "new")
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e { session = s }
            if case .reply(let id, _, _, _) = e, id == "new" { return true }
            return false
        }
        let s = try #require(session)
        let dir = sessions.appending(path: s.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let args = ["hook", "PostToolUse", "--session", s.id, "--dir", dir.path]

        // First call: no quiet file yet, so it asks (and the daemon makes the file).
        let first = try run(args, socket: path, input: #"{"tool_name":"Read"}"#)
        #expect(first.code == 0 && first.out.isEmpty)
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "hook-quiet").path))

        // Quiet: reports without waiting, even while the daemon queue is held up.
        let gate = DispatchSemaphore(value: 0)
        d.queue.async { gate.wait() }
        let fast = try run(args, socket: path, input: #"{"tool_name":"Edit"}"#)
        gate.signal()
        #expect(fast.code == 0 && fast.out.isEmpty)
        settle(d)
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .working)

        // A queued message: the next call asks and prints it for Claude.
        #expect(d.queue.sync { d.deliver(text: "rebase first", to: s.id, from: .peer("p1", title: "Peer")) } == .queued)
        let slow = try run(args, socket: path, input: #"{"tool_name":"Read"}"#)
        #expect(slow.code == 0)
        let obj = (try? JSONSerialization.jsonObject(with: Data(slow.out.utf8))) as? [String: Any]
        let ctx = (obj?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String
        #expect(ctx?.contains("rebase first") == true)
    }

    @Test func statusLineTellsTheDaemonOnlyWhatChanged() throws {
        // A listener that counts connections stands in for the daemon.
        let dir = FileManager.default.temporaryDirectory.appending(path: "jsl\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in sock.utf8.enumerated() { buf[i] = b } }
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        listen(fd, 16)
        UnixSocket.setNonBlocking(fd)
        defer { close(fd) }
        func accepted() -> Int {
            var n = 0
            while true { let c = accept(fd, nil, nil); if c < 0 { return n }; close(c); n += 1 }
        }
        let args = ["statusline", "--session", "S1", "--dir", dir.path]
        func payload(ms: Int, cost: Double) -> String {
            #"{"session_id":"x","model":{"display_name":"Opus"},"cost":{"total_cost_usd":\#(cost),"total_duration_ms":\#(ms)},"context_window":{"used_percentage":40}}"#
        }
        let a = try run(args, socket: sock, input: payload(ms: 1000, cost: 1.5))
        #expect(a.out.contains("Opus"))
        #expect(accepted() == 1)
        // Only the clock moved: printed, not sent.
        let b = try run(args, socket: sock, input: payload(ms: 1400, cost: 1.5))
        #expect(b.out.contains("Opus"))
        #expect(accepted() == 0)
        // The cost moved: sent.
        _ = try run(args, socket: sock, input: payload(ms: 1800, cost: 1.75))
        #expect(accepted() == 1)
        // A minute after the last one, the same payload is sent again.
        let seen = dir.appending(path: "statusline.last").path
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-61)], ofItemAtPath: seen)
        _ = try run(args, socket: sock, input: payload(ms: 9000, cost: 1.75))
        #expect(accepted() == 1)
    }
}
