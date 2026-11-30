import Testing
import Foundation
import Darwin
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Counts snapshot calls so a test can tell whether the daemon's system tick is running.
private final class CountingGovernor: ResourceGovernor, Sendable {
    let calls = Mutex(0)
    func snapshot() async -> SystemSnapshot? {
        calls.withLock { $0 += 1 }
        return SystemSnapshot(memoryTotalBytes: 24 << 30, memoryUsedBytes: 8 << 30, memoryPressure: .normal, swapUsedBytes: 0,
                              cpuUsage: 0.1, loadAverage1m: 1, thermal: .nominal, diskFreeBytes: 200_000_000_000,
                              devices: [], maxDevices: 2, heavyJobs: [], verdict: AdmissionVerdict(level: .go))
    }
    func admitAgentStart() async -> AdmissionVerdict { AdmissionVerdict(level: .go) }
    func setPolicy(_ policy: AdmissionPolicy) {}
}

@Suite(.serialized) struct VisibilityTests {
    private func daemon(_ gov: CountingGovernor) throws -> (Daemon, String) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcv\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, governor: gov,
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", statsInterval: 0.1, stopGrace: 1))
        try d.start()
        return (d, sock.path)
    }

    private func isSystem(_ e: ServerEvent) -> Bool { if case .system = e { return true }; return false }

    @Test func hiddenClientsGetNoTicks() throws {
        let gov = CountingGovernor()
        let (d, path) = try daemon(gov)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t", live: false)))
        let welcome = c.waitEvent { if case .welcome = $0 { return true }; return false }
        guard case .welcome(_, _, let features)? = welcome else { Issue.record("no welcome"); return }
        #expect(features?.contains(DaemonFeature.visibility) == true)
        #expect(c.waitEvent(timeout: 0.6, isSystem) == nil)
        #expect(gov.calls.withLock { $0 } == 0)

        c.send(.setVisibility(visible: true))
        #expect(c.waitEvent(timeout: 2, isSystem) != nil)

        c.send(.setVisibility(visible: false))
        Thread.sleep(forTimeInterval: 0.3)
        let settled = gov.calls.withLock { $0 }
        Thread.sleep(forTimeInterval: 0.5)
        #expect(gov.calls.withLock { $0 } <= settled + 1)
    }

    @Test func helloWithoutTheFlagKeepsTheSetting() throws {
        let gov = CountingGovernor()
        let (d, path) = try daemon(gov)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .ios, clientVersion: "gateway", live: false)))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        // A second hello (the gateway asks for a fresh snapshot this way) doesn't make it visible.
        c.send(.hello(ClientHello(client: .ios, clientVersion: "gateway")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        #expect(c.waitEvent(timeout: 0.6, isSystem) == nil)
    }

    @Test func olderClientsStillGetTicks() throws {
        let gov = CountingGovernor()
        let (d, path) = try daemon(gov)
        defer { d.stop() }
        let c = try TestClient(path: path)
        // An old phone build's hello has no `live` key.
        UnixSocket.writeAll(c.fd, Data(#"{"requestID":"h","command":{"hello":{"_0":{"wireVersion":1,"client":"ios","clientVersion":"1.0"}}}}"#.utf8) + Data([0x0A]))
        #expect(c.waitEvent(timeout: 2, isSystem) != nil)
    }
}

@Suite struct ScreencastAckTests {
    /// Acks are owed until the frame is fully written; a frame replaced while waiting is acked then too.
    @Test func framesAreAckedOnceWritten() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        var size: Int32 = 4096
        setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK)
        let q = DispatchQueue(label: "t.sink")
        let writer = FDWriter(fd: fds[0], queue: q)
        let sink = q.sync { ScreencastSink(writer: writer) }
        let acked = Mutex<[String]>([])
        func record(_ name: String, _ bytes: Int) -> ScreencastRecord {
            (Data([0xFF, 0xD8]) + Data(repeating: 1, count: bytes), { acked.withLock { $0.append(name) } })
        }

        q.sync { sink.offer(record("small", 10)) }
        #expect(acked.withLock { $0 } == ["small"])   // written at once

        q.sync {
            sink.offer(record("big", 512 * 1024))      // backs up the socket
            sink.offer(record("a", 10))                // waits as the newest
            sink.offer(record("b", 10))                // replaces a
            sink.offer((Data("{\"changed\":[]}".utf8), { acked.withLock { $0.append("notice") } }))
        }
        #expect(acked.withLock { $0 } == ["small", "notice"])

        // Drain the reader side; the writer then finishes, acks big and a, and writes b.
        var buf = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && acked.withLock({ $0.count }) < 5 {
            var p = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 50) > 0 { _ = read(fds[1], &buf, buf.count) }
        }
        q.sync {}
        #expect(Set(acked.withLock { $0 }) == ["small", "notice", "big", "a", "b"])
        q.sync { writer.close() }
    }
}
