import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// The keeper's wire format and rules, and what a daemon rebuilds from saved output. The whole restart, with
/// real processes and signals, is scripts/test-restart.sh.
@Suite(.serialized) struct TerminalKeeperTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jk\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func descriptorsTravelAndStayCloseOnExec() throws {
        var pair: [Int32] = [0, 0], pipeFDs: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 && pipe(&pipeFDs) == 0)
        defer { (pair + pipeFDs).forEach { close($0) } }
        KeeperWire.setTimeouts(pair[1], seconds: 1)
        let t = KeptTerminal(sessionID: "s", pid: 7, startedAt: .init(seconds: 1, micros: 2))
        #expect(KeeperWire.send(pair[0], KeeperMessage(.keep, terminal: t), fds: pipeFDs))
        let got = try #require(KeeperWire.receive(pair[1]))
        #expect(got.message.terminal == t && got.fds.count == 2)
        #expect(got.fds.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 })
        UnixSocket.writeAll(got.fds[1], Data("x".utf8))
        var b: UInt8 = 0
        #expect(read(pipeFDs[0], &b, 1) == 1 && b == 0x78)
        got.fds.forEach { close($0) }
        // Garbage is refused, not waited on.
        UnixSocket.writeAll(pair[0], Data("GET / HTTP/1.1\r\n".utf8))
        #expect(KeeperWire.receive(pair[1]) == nil)
    }

    @Test func startTimeNamesOneProcess() {
        #expect(ProcessStart.of(getpid()) != nil)
        #expect(ProcessStart.of(getpid()) == ProcessStart.of(getpid()))
        #expect(ProcessStart.of(getpid()) != ProcessStart.of(getppid()))
        #expect(ProcessStart.of(-1) == nil)
    }

    @Test func hooksOnlyWaitWhileARestartIsUnderWay() throws {
        let sock = try folder().appending(path: "s.sock").path
        var tries = 0
        #expect(RestartGap.connect(socket: sock) { tries += 1; return nil } == nil)
        #expect(tries == 2)
        RestartGap.open(socket: sock)
        #expect((RestartGap.remaining(socket: sock) ?? 0) > 15)
        #expect(RestartGap.remaining(socket: sock, now: Date().addingTimeInterval(RestartGap.limit + 1)) == nil)
        tries = 0
        #expect(RestartGap.connect(socket: sock) { tries += 1; return tries == 4 ? 99 : nil } == 99)
        RestartGap.end(socket: sock)
        #expect(RestartGap.remaining(socket: sock) == nil)
    }

    @Test func savedModesWinOverATailThatLostThem() {
        var modes = TerminalModes()
        modes.alt = true; modes.privateModes = [1000, 1006, 2004]; modes.kitty = [1]
        let t = ScreenTracker(capacity: 1024, saved: Data("plain redraw".utf8), modes: modes)
        #expect(t.state.modes == modes)
        #expect(t.offset == 12)
        // The program left the alternate screen after the note was made.
        let left = ScreenTracker(capacity: 1024, saved: Data("a\u{1b}[?1049lb".utf8), modes: modes)
        #expect(!left.state.modes.alt)
    }

    @Test func memoRoundTrips() throws {
        let url = TerminalMemo.url("abc", directory: try folder().appending(path: "terminals"))
        var m = TerminalMemo()
        m.modes.kitty = [3]; m.promptHooks = true
        m.queued = [.init(text: "hi", from: "peer-1", title: "Kernel", at: Date(timeIntervalSince1970: 5))]
        m.write(url)
        #expect(TerminalMemo.load(url) == m)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func httpHookAddressIsKeptForTheNextDaemon() throws {
        let file = try folder().appending(path: "http-hooks.json")
        let q = DispatchQueue(label: "t")
        let a = try #require(HTTPHookListener(queue: q, saved: file) { _, done in done(nil) })
        // Still taken: the next one gets another port, never none.
        let b = try #require(HTTPHookListener(queue: q) { _, done in done(nil) })
        #expect(a.endpoint != b.endpoint)
        a.stop(); b.stop(); q.sync {}
        usleep(50_000)
        let c = try #require(HTTPHookListener(queue: q, saved: file) { _, done in done(nil) })
        #expect(c.endpoint == a.endpoint)
        c.stop()
    }

    @Test func withoutAKeeperNothingChanges() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        let pid = try #require(s.pid)
        #expect(d.queue.sync { d.live[s.id]?.kept } == nil)
        d.stop()
        #expect(ProcessStart.of(pid) == nil)
        #expect(RestartGap.remaining(socket: path) == nil)
    }
}
