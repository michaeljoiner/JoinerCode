import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

@Suite struct TranscriptStoreTests {
    private func store(max: Int = 8 << 20, keep: Int = 4 << 20) -> TranscriptStore {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jct\(UInt32.random(in: 0..<1_000_000))")
        return TranscriptStore(directory: dir, queue: DispatchQueue(label: "t"), maxBytes: max, keepBytes: keep)
    }

    @Test func appendFlushAndTail() throws {
        let t = store()
        t.append("a", Data("one\r\n".utf8))
        t.append("a", Data("two\r\n".utf8))
        #expect(t.exists("a"))
        let out = try #require(t.tail("a"))   // tail flushes first
        #expect(String(decoding: out, as: UTF8.self) == "one\r\ntwo\r\n")
        let mode = try FileManager.default.attributesOfItem(atPath: t.url("a").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func capKeepsNewestFromALineStart() throws {
        let t = store(max: 64, keep: 32)
        for i in 0..<20 { t.append("a", Data("line \(i)\n".utf8)); t.flush("a") }
        let text = String(decoding: try #require(t.tail("a")), as: UTF8.self)
        #expect(text.hasSuffix("line 19\n"))
        #expect(text.hasPrefix("line "))
        #expect(text.utf8.count <= 64)
    }

    @Test func removeAndPrune() {
        let t = store()
        for id in ["a", "b", "c"] { t.append(id, Data("x".utf8)); t.flush(id) }
        t.remove("a")
        #expect(!t.exists("a"))
        t.prune(keeping: ["b"])
        #expect(t.exists("b"))
        #expect(!t.exists("c"))
    }

    @Test func fileNamesStayInTheFolder() {
        #expect(TranscriptStore.fileName("../../etc/passwd") == "etcpasswd.log")
        #expect(TranscriptStore.fileName("8B0F-12") == "8B0F-12.log")
    }
}

@Suite struct SessionResumeTests {
    private func daemon(in dir: URL) throws -> Daemon {
        // Each run prints its own pid, then waits for input.
        let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/sh", ["-c", "echo run-$$; exec cat"]) },
                       configuration: .init(socketURL: dir.appending(path: "s.sock"), stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        return d
    }

    private func attachText(_ path: String, _ id: SessionID, until needle: String) throws -> String {
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(id)\",\"cols\":80,\"rows\":24}\n".utf8))
        return String(decoding: att.readBytes { String(decoding: $0, as: UTF8.self).contains(needle) }, as: UTF8.self)
    }

    private func waitSession(_ c: TestClient, _ id: SessionID, _ match: (Session) -> Bool) -> Session? {
        var found: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, s.id == id, match(s) { found = s; return true }
            return false
        }
        return found
    }

    @Test func stoppedSessionKeepsOutputAndReason() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcr\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let d = try daemon(in: dir)
        defer { d.stop() }
        let path = dir.appending(path: "s.sock").path
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        _ = try attachText(path, s.id, until: "run-")
        ctl.send(.stopSession(id: s.id))
        let ended = try #require(waitSession(ctl, s.id) { $0.state == .exited })
        #expect(ended.endReason == .stopped)
        #expect(ended.hasSavedOutput == true)
        #expect(ended.canResumeConversation == nil)   // a shell has no conversation id
    }

    @Test func interruptedSessionReplaysAfterRestartAndResumesInPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcr\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appending(path: "s.sock").path

        // First daemon: start a session and stop the daemon while it runs.
        var first: String
        let id: SessionID
        do {
            let d = try daemon(in: dir)
            let ctl = try TestClient(path: path)
            let s = try #require(startSession(ctl))
            id = s.id
            first = try attachText(path, id, until: "run-")
            d.stop()
        }
        #expect(first.contains("run-"))
        first = first.components(separatedBy: "run-")[1].prefix { $0.isNumber }.description

        // Second daemon: the tab is interrupted, its output replays, and resume reuses the id.
        let d2 = try daemon(in: dir)
        defer { d2.stop() }
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        var restored: Session?
        _ = ctl.waitEvent { e in
            if case .snapshot(let st) = e { restored = st.sessions.first { $0.id == id }; return true }
            return false
        }
        let r = try #require(restored)
        #expect(r.state == .exited)
        #expect(r.endReason == .interrupted)
        #expect(r.hasSavedOutput == true)

        let replay = try attachText(path, id, until: "run-\(first)")
        #expect(replay.contains("run-\(first)"))

        ctl.send(.resumeSession(id: id), id: "resume")
        let running = try #require(waitSession(ctl, id) { $0.state != .exited })
        #expect(running.endReason == nil)
        #expect(running.runs == 2)
        #expect(running.runKey != r.runKey)
        let live = try attachText(path, id, until: "run-")
        let second = live.components(separatedBy: "run-").last?.prefix { $0.isNumber }.description ?? ""
        #expect(!second.isEmpty && second != first)

        // The saved output now holds both runs with a marker between them.
        let saved = String(decoding: d2.transcripts.tail(id) ?? Data(), as: UTF8.self)
        #expect(saved.contains("run-\(first)"))
        #expect(saved.contains("Started again"))
    }
}

@Suite struct SessionRestartTests {
    private func info(_ version: String) -> HarnessInfo {
        HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "C", colorHex: "#D97757", installed: true,
                    installedVersion: version, statusStrategy: .hooks, supportsAccounts: true)
    }

    private func waitSession(_ c: TestClient, _ id: SessionID, timeout: TimeInterval = 5, _ match: (Session) -> Bool) -> Session? {
        var found: Session?
        _ = c.waitEvent(timeout: timeout) { e in
            if case .sessionUpserted(let s) = e, s.id == id, match(s) { found = s; return true }
            return false
        }
        return found
    }

    private func hook(_ path: String, _ event: String, _ id: SessionID, _ body: String = "{}") throws {
        let fd = try UnixSocket.connect(path: path)
        var msg = Data("{\"hook\":\"\(event)\",\"session\":\"\(id)\"}\n".utf8)
        msg.append(Data(body.utf8))
        UnixSocket.writeAll(fd, msg)
        shutdown(fd, SHUT_WR)
        close(fd)
    }

    @Test func updateMarksSessionAndRestartWaitsForIdle() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.setHarnessInfos([info("2.1.0")])
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        #expect(s.harnessVersion == "2.1.0")

        // Busy, then a newer version lands.
        try hook(path, "UserPromptSubmit", s.id, #"{"prompt":"go"}"#)
        _ = waitSession(ctl, s.id) { $0.state == .working }
        d.setHarnessInfos([info("2.1.3")])
        #expect(waitSession(ctl, s.id) { $0.updateWaiting == true } != nil)

        // Restart when idle: only marked pending while it works.
        ctl.send(.restartSession(id: s.id, whenIdle: true))
        let pending = try #require(waitSession(ctl, s.id) { $0.restartPending == true })
        #expect(pending.runs == nil)

        // Going idle restarts it in place on the new version.
        try hook(path, "Stop", s.id)
        let restarted = try #require(waitSession(ctl, s.id, timeout: 8) { ($0.runs ?? 1) == 2 && $0.state != .exited })
        #expect(restarted.harnessVersion == "2.1.3")
        #expect(restarted.updateWaiting == nil)
        #expect(restarted.restartPending == nil)
    }

    @Test func restartNowKeepsTheTab() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        ctl.send(.restartSession(id: s.id, whenIdle: false))
        let back = try #require(waitSession(ctl, s.id, timeout: 8) { ($0.runs ?? 1) == 2 && $0.state != .exited })
        #expect(back.id == s.id)
        #expect(back.title == s.title)
    }
}

@Suite struct RestartNoticeTests {
    @Test func aCutOffAgentIsToldWhatItLost() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        d.queue.sync {
            d.applyHook(sessionID: s.id, event: "Stop", payload: Data(#"{"last_assistant_message":"done"}"#.utf8))
            d.cutOff[s.id] = CutOffRun(wasBusy: true, lastSeen: Date())
            if let session = d.sessions[s.id] { d.noteRestart(session) }
        }
        let out = String(decoding: att.readBytes { String(decoding: $0, as: UTF8.self).contains("continue from where it stopped") },
                         as: UTF8.self)
        #expect(out.contains("JoinerCode restarted around"))
        #expect(out.contains("continue from where it stopped"))
        #expect(d.queue.sync { d.cutOff[s.id] } == nil)
    }

    @Test func anIdleCutOffAgentIsNotTold() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        d.queue.sync {
            d.applyHook(sessionID: s.id, event: "Stop", payload: Data(#"{"last_assistant_message":"done"}"#.utf8))
            d.cutOff[s.id] = CutOffRun(wasBusy: false, lastSeen: Date())
            if let session = d.sessions[s.id] { d.noteRestart(session) }
        }
        let out = String(decoding: att.readBytes(timeout: 1.5) { _ in false }, as: UTF8.self)
        #expect(!out.contains("JoinerCode restarted"))
        #expect(d.queue.sync { d.cutOff[s.id] } == nil)
    }
}
