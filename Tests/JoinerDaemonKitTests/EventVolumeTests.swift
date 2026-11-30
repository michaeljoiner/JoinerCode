import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

private func sendHook(_ path: String, _ event: String, _ sid: String, _ payload: String, answer: Bool) throws {
    let fd = try UnixSocket.connect(path: path)
    defer { close(fd) }
    UnixSocket.writeAll(fd, Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\"}\n\(payload)".utf8))
    shutdown(fd, SHUT_WR)
    guard answer else { return }
    var buf = [UInt8](repeating: 0, count: 4096)
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    if poll(&p, 1, 3000) > 0 { _ = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) } }
}

/// Events a subscribed app receives while agents work. Prints the counts (the perf notes quote them)
/// and holds the line on the redundant ones.
private final class Locked<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
    func update(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

@Suite(.serialized) struct EventVolumeTests {
    @Test func busyAgentsSendFewSessionUpserts() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop() }
        let setup = try TestClient(path: path)
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        setup.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = setup.waitEvent { if case .snapshot = $0 { return true }; return false }
        setup.send(.upsertProject(project))
        var ids: [SessionID] = []
        for i in 0..<4 {
            setup.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude")), id: "n\(i)")
            var sid: SessionID?
            _ = setup.waitEvent { e in
                if case .sessionUpserted(let s) = e { sid = s.id }
                if case .reply(let id, _, _, _) = e, id == "n\(i)" { return true }
                return false
            }
            ids.append(try #require(sid))
        }
        Thread.sleep(forTimeInterval: 0.3)

        // The app: subscribed, not visible (no stats ticks), counting what arrives.
        let app = try TestClient(path: path)
        app.send(.hello(ClientHello(client: .mac, clientVersion: "t", live: false)))
        _ = app.waitEvent { if case .snapshot = $0 { return true }; return false }

        // Counts state.json rewrites (each save renames a new file into place).
        let statePath = d.config.stateURL.path
        let watching = Locked(true), saves = Locked(0)
        let watcher = Thread {
            var last: ino_t = 0
            while watching.value {
                var st = stat()
                if stat(statePath, &st) == 0, st.st_ino != last { if last != 0 { saves.update { $0 += 1 } }; last = st.st_ino }
                usleep(2000)
            }
        }
        watcher.start()
        Thread.sleep(forTimeInterval: 1)

        // A busy period of about 3 s: each agent takes a prompt, makes 25 tool calls, and finishes.
        let calls = 25
        var hooks = 0
        for sid in ids {
            try sendHook(path, "UserPromptSubmit", sid, #"{"prompt":"go"}"#, answer: true); hooks += 1
            for n in 0..<calls {
                try sendHook(path, "PreToolUse", sid, #"{"tool_name":"Read","tool_use_id":"t\#(n)"}"#, answer: true)
                try sendHook(path, "PostToolUse", sid, #"{"tool_name":"Read","tool_use_id":"t\#(n)"}"#, answer: true)
                hooks += 2
                usleep(30_000)
            }
            try sendHook(path, "Stop", sid, #"{"last_assistant_message":"done"}"#, answer: false); hooks += 1
        }
        // Long enough for saves scheduled within 5 s to land.
        Thread.sleep(forTimeInterval: 6)
        d.queue.sync {}
        watching.value = false

        var kinds: [String: Int] = [:]
        var bytes = 0
        let raw = app.readBytes(timeout: 1.5) { _ in false }
        bytes = raw.count
        app.framer.append(raw)
        while let line = app.framer.nextLine() {
            guard let e = try? JoinerWire.decoder.decode(ServerEvent.self, from: line) else { continue }
            let name = String(describing: e).prefix { $0 != "(" }
            kinds[String(name), default: 0] += 1
        }
        let upserts = kinds["sessionUpserted"] ?? 0
        print("event-volume: \(ids.count) agents, \(hooks) hooks -> \(kinds.values.reduce(0, +)) events, "
              + "\(upserts) sessionUpserted, \(bytes) bytes, \(saves.value) state.json saves; by kind: \(kinds.sorted { $0.key < $1.key })")
        // Per agent: working (with the prompt), then done. Nothing per tool call.
        #expect(upserts <= ids.count * 3)
        #expect(saves.value <= 3)
    }

    @Test func commitTellsClientsOnlyAboutRealChanges() {
        let s = Session(projectID: "p", harnessID: "claude", title: "t", cwd: "/", state: .working)
        var later = s
        later.updatedAt = s.updatedAt.addingTimeInterval(5)
        #expect(Daemon.commitChange(s, later) == .timeOnly)
        var status = later
        status.state = .done; status.lastMessage = "ok"; status.activity = nil
        #expect(Daemon.commitChange(s, status) == .statusOnly)
        var renamed = later
        renamed.title = "new"
        #expect(Daemon.commitChange(s, renamed) == .other)
        #expect(Daemon.commitChange(nil, s) == .other)
        var both = status
        both.pid = 42
        #expect(Daemon.commitChange(s, both) == .other)
    }

    @Test func systemTicksGoOutOnlyWhenSomethingMoved() {
        let gb: UInt64 = 1 << 30
        let base = SystemSnapshot(memoryTotalBytes: 24 * gb, memoryUsedBytes: 12 * gb, memoryPressure: .normal,
                                  swapUsedBytes: 0, cpuUsage: 0.20, loadAverage1m: 3, thermal: .nominal,
                                  diskFreeBytes: 90 * gb, devices: [], maxDevices: 2, heavyJobs: [],
                                  verdict: AdmissionVerdict(level: .go))
        var jitter = base
        jitter.timestamp = base.timestamp.addingTimeInterval(3)
        jitter.cpuUsage = 0.22; jitter.memoryUsedBytes += 50 << 20; jitter.loadAverage1m = 3.4
        #expect(!Daemon.systemChangeIsNotable(old: base, new: jitter, elapsed: 3))
        #expect(Daemon.systemChangeIsNotable(old: base, new: jitter, elapsed: 15))
        var busy = jitter
        busy.cpuUsage = 0.6
        #expect(Daemon.systemChangeIsNotable(old: base, new: busy, elapsed: 3))
        var pressure = jitter
        pressure.memoryPressure = .warning
        #expect(Daemon.systemChangeIsNotable(old: base, new: pressure, elapsed: 3))
        var held = jitter
        held.verdict = AdmissionVerdict(level: .hold, reasons: ["RAM"])
        #expect(Daemon.systemChangeIsNotable(old: base, new: held, elapsed: 3))
        var memory = jitter
        memory.memoryUsedBytes = base.memoryUsedBytes + gb
        #expect(Daemon.systemChangeIsNotable(old: base, new: memory, elapsed: 3))

        // Through the daemon: the latest snapshot is always kept for new clients, quiet ones aren't sent.
        let d = Daemon(configuration: .init(socketURL: FileManager.default.temporaryDirectory.appending(path: "jsys.sock"),
                                            stateURL: FileManager.default.temporaryDirectory.appending(path: "jsys-state.json")))
        let t0 = Date()
        d.publishSystem(base, now: t0)
        d.publishSystem(jitter, now: t0.addingTimeInterval(3))
        #expect(d.system == jitter)
        #expect(d.systemSent?.snapshot == base)
        d.publishSystem(busy, now: t0.addingTimeInterval(6))
        #expect(d.systemSent?.snapshot == busy)
    }
}

@Suite struct ProcessStatsTests {
    @Test func treeWalkFindsChildrenFromOneTableRead() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["5"]
        try p.run()
        defer { p.terminate() }
        let kids = try #require(ProcessStats.childrenByParent())
        #expect(kids[getpid()]?.contains(p.processIdentifier) == true)
        let withTree = ProcessStats.residentBytes(roots: [getpid()])[getpid()] ?? 0
        let own = ProcessStats.residentBytes(roots: [p.processIdentifier])[p.processIdentifier] ?? 0
        #expect(own > 0)
        #expect(withTree > own)
    }
}
