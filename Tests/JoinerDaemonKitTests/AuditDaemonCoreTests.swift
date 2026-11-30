import Testing
import Foundation
import Darwin
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

// Audit fixes in the daemon core: state.json safety, hook acks, ended-session memory, short request
// connections, tool permissions, tool cancellation and restart admission.

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "jcaudit\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func daemon(in dir: URL, governor: ResourceGovernor = DefaultResourceGovernor(),
                    tools: ToolRouter = DefaultToolRouter(),
                    _ make: @escaping @Sendable (Session) -> (String, [String]) = { _ in ("/bin/sleep", ["30"]) },
                    configure: (inout Daemon.Configuration) -> Void = { _ in }) throws -> (Daemon, String) {
    let sock = dir.appending(path: "s.sock")
    var config = Daemon.Configuration(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                      loginPATH: "/usr/bin:/bin", stopGrace: 1)
    configure(&config)
    let d = Daemon(launcher: ClosureLauncher(make: make), governor: governor, tools: tools, configuration: config)
    try d.start()
    return (d, sock.path)
}

private func snapshot(_ c: TestClient) -> FullState? {
    c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
    if case .snapshot(let s) = c.waitEvent({ if case .snapshot = $0 { return true }; return false }) { return s }
    return nil
}

private func replyFor(_ c: TestClient, _ id: String, timeout: TimeInterval = 5) -> (ok: Bool, error: String?)? {
    if case .reply(_, let ok, let err, _) = c.waitEvent(timeout: timeout, { if case .reply(let rid, _, _, _) = $0 { return rid == id }; return false }) {
        return (ok, err)
    }
    return nil
}

@Suite(.serialized) struct AuditStateFileTests {
    @Test func aCorruptStateFileIsKeptAndNeverOverwritten() throws {
        let dir = try tempDir()
        let state = dir.appending(path: "state.json")
        let garbage = Data(#"{"projects":[{"id":"#.utf8)
        try garbage.write(to: state)
        let (d, path) = try daemon(in: dir)
        let c = try TestClient(path: path)
        _ = snapshot(c)
        c.send(.upsertProject(Project(name: "New", kind: .other, rootPath: "/tmp")), id: "p")
        _ = replyFor(c, "p")
        Thread.sleep(forTimeInterval: 0.8)   // past the save delay
        d.stop()
        #expect(d.saveBlocked)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let bad = try #require(names.first { $0.hasPrefix("state.json.bad-") })
        #expect(try Data(contentsOf: dir.appending(path: bad)) == garbage)
        #expect(!FileManager.default.fileExists(atPath: state.path))
    }

    @Test func aCorruptStateFileFallsBackToTheBackup() throws {
        let dir = try tempDir()
        let project = Project(name: "Kept", kind: .other, rootPath: "/tmp")
        try JoinerWire.encoder.encode(PersistedState(projects: [project]))
            .write(to: dir.appending(path: "state.json.bak"))
        try Data("not json".utf8).write(to: dir.appending(path: "state.json"))
        let (d, path) = try daemon(in: dir)
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(snapshot(c))
        #expect(s.projects.map(\.id) == [project.id])
        #expect(!d.saveBlocked)
    }

    @Test func oneBadSessionRowKeepsTheOthers() throws {
        let dir = try tempDir()
        // A real state file with a project and two sessions.
        do {
            let (d, path) = try daemon(in: dir)
            let c = try TestClient(path: path)
            _ = try #require(startSession(c))
            c.send(.newSession(NewSessionRequest(projectID: try #require(snapshot(c)?.projects.first?.id), harnessID: "generic")), id: "two")
            _ = replyFor(c, "two")
            d.stop()
        }
        let url = dir.appending(path: "state.json")
        var obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var rows = try #require(obj["sessions"] as? [[String: Any]])
        #expect(rows.count == 2)
        let goodID = try #require(rows[1]["id"] as? String)
        rows[0]["startedAt"] = "not a date"   // a field this build can't read
        obj["sessions"] = rows
        try JSONSerialization.data(withJSONObject: obj).write(to: url)

        let decoded = try JoinerWire.decoder.decode(PersistedState.self, from: Data(contentsOf: url))
        #expect(decoded.sessions.map(\.id) == [goodID])
        #expect(decoded.dropped.count == 1)
        #expect(decoded.projects.count == 1)

        let (d, path) = try daemon(in: dir)
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(snapshot(c))
        #expect(s.sessions.map(\.id) == [goodID])
        #expect(s.projects.count == 1)
    }

    @Test func savesKeepARollingBackupOfThePreviousFile() throws {
        let dir = try tempDir()
        let url = dir.appending(path: "state.json")
        let w = StateFileWriter(url: url, backupInterval: 0) { _ in }
        w.saveSync(PersistedState(projects: [Project(name: "One", kind: .other, rootPath: "/tmp")]))
        w.save(PersistedState(projects: [Project(name: "Two", kind: .other, rootPath: "/tmp")]))
        w.drain()
        let now = try JoinerWire.decoder.decode(PersistedState.self, from: Data(contentsOf: url))
        let bak = try JoinerWire.decoder.decode(PersistedState.self, from: Data(contentsOf: StateFile.backupURL(url)))
        #expect(now.projects.map(\.name) == ["Two"])
        #expect(bak.projects.map(\.name) == ["One"])
    }

    @Test func aMissingFileIsAFreshStartAndSavesNormally() throws {
        let dir = try tempDir()
        let (d, path) = try daemon(in: dir)
        let c = try TestClient(path: path)
        _ = snapshot(c)
        c.send(.upsertProject(Project(name: "New", kind: .other, rootPath: "/tmp")), id: "p")
        _ = replyFor(c, "p")
        d.stop()
        #expect(!d.saveBlocked)
        let st = try JoinerWire.decoder.decode(PersistedState.self, from: Data(contentsOf: dir.appending(path: "state.json")))
        #expect(st.projects.map(\.name) == ["New"])
    }
}

@Suite(.serialized) struct AuditHookAckTests {
    private func lines(_ path: String, header: String) throws -> [String] {
        let h = try TestClient(path: path)
        UnixSocket.writeAll(h.fd, Data((header + "\n{}").utf8))
        shutdown(h.fd, SHUT_WR)
        let data = h.readBytes { String(decoding: $0, as: UTF8.self).contains("decision") }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    @Test func aGatedHookIsAcknowledgedBeforeItsDecision() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let out = try lines(path, header: #"{"hook":"PreToolUse","session":"nobody","ack":1}"#)
        #expect(out.first == #"{"ack":1}"#)
        #expect(out.last?.contains(#""decision":"allow""#) == true)
    }

    @Test func anOlderCLIGetsNoAck() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let out = try lines(path, header: #"{"hook":"PreToolUse","session":"nobody"}"#)
        #expect(out.count == 1)
        #expect(out.first?.contains(#""decision":"allow""#) == true)
    }
}

@Suite(.serialized) struct AuditDaemonCoreTests {
    @Test func anEndedSessionLetsGoOfItsModelAndMostOfItsRing() throws {
        let (d, path) = try daemon(in: try tempDir()) { _ in ("/bin/sh", ["-c", "yes a | head -c 900000; echo END"]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        _ = c.waitEvent(timeout: 10) { if case .sessionUpserted(let x) = $0 { return x.id == s.id && x.state == .exited }; return false }
        let (ringBytes, hasModel) = d.queue.sync { (d.live[s.id]?.ring.count ?? -1, d.live[s.id]?.model != nil) }
        #expect(ringBytes > 0 && ringBytes <= Daemon.endedRingBytes)
        #expect(!hasModel)
        // An attach still replays the end of the output, then closes.
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = String(decoding: att.readBytes { String(decoding: $0, as: UTF8.self).contains("END") }, as: UTF8.self)
        #expect(out.contains("END"))
    }

    @Test func aHelloThatDoesNotSubscribeGetsNoSnapshotAndNoEvents() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let quiet = try TestClient(path: path)
        quiet.send(.hello(ClientHello(client: .cli, clientVersion: "t", subscribe: false)), id: "h")
        #expect(replyFor(quiet, "h")?.ok == true)
        let other = try TestClient(path: path)
        _ = snapshot(other)
        other.send(.upsertProject(Project(name: "P", kind: .other, rootPath: "/tmp")), id: "p")
        _ = replyFor(other, "p")
        let seen = quiet.waitEvent(timeout: 1) { e in
            switch e {
            case .snapshot, .projectUpserted: return true
            default: return false
            }
        }
        #expect(seen == nil)
        #expect(d.queue.sync { d.connections.values.filter(\.subscribed).count } == 1)
    }

    @Test func toolCallPermissionMatrix() throws {
        let dir = try tempDir()
        let (d, _) = try daemon(in: dir)
        defer { d.stop() }
        let macToken = try String(contentsOf: dir.appending(path: "mac.token"), encoding: .utf8)
        func problem(_ kind: ClientKind, sid: SessionID?, tool: String = "sim_list",
                     sessionToken: String? = nil, macToken: String? = nil) -> String? {
            let c = Connection(fd: -1, writer: FDWriter(fd: -1, queue: d.queue))
            c.kind = kind; c.sessionToken = sessionToken; c.macToken = macToken
            return d.queue.sync { d.toolTokenProblem(c, sessionID: sid, toolName: tool) }
        }
        let sid = "some-session"
        let token = d.sessionToken(for: sid)
        // The Mac app: with no token (until enforceMac) or a valid one; never a wrong one.
        #expect(problem(.mac, sid: nil, tool: "store_credentials") == nil)
        #expect(problem(.mac, sid: nil, tool: "device_viewing", macToken: macToken) == nil)
        #expect(problem(.mac, sid: nil, macToken: "00") != nil)
        // No session id: a plain CLI only.
        #expect(problem(.cli, sid: nil) == nil)
        #expect(problem(.cli, sid: nil, sessionToken: token) != nil)
        #expect(problem(.ios, sid: nil) != nil)
        #expect(problem(.hook, sid: nil) != nil)
        // App-only tools: never from anything but the Mac app, token or not.
        #expect(problem(.cli, sid: nil, tool: "store_credentials") != nil)
        #expect(problem(.cli, sid: sid, tool: "device_viewing", sessionToken: token) != nil)
        // A session id needs that session's token.
        #expect(problem(.cli, sid: sid, sessionToken: token) == nil)
        #expect(problem(.cli, sid: sid, sessionToken: d.sessionToken(for: "other")) != nil)
        #expect(problem(.cli, sid: sid) != nil)
        #expect(problem(.ios, sid: sid, sessionToken: token) == nil)
    }

    @Test func aRemovedSessionsTokenStopsWorking() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        let token = d.sessionToken(for: s.id)
        let bridge = Connection(fd: -1, writer: FDWriter(fd: -1, queue: d.queue))
        bridge.sessionToken = token
        #expect(d.queue.sync { d.toolTokenProblem(bridge, sessionID: s.id, toolName: "sim_list") } == nil)
        c.send(.removeSession(id: s.id), id: "rm")
        #expect(replyFor(c, "rm")?.ok == true)
        #expect(d.queue.sync { d.toolTokenProblem(bridge, sessionID: s.id, toolName: "sim_list") } != nil)
    }

    @Test func aToolCallIsCancelledWhenItsConnectionCloses() throws {
        let router = SlowRouter()
        let (d, path) = try daemon(in: try tempDir(), tools: router)
        defer { d.stop() }
        do {
            let c = try TestClient(path: path)
            c.send(.callTool(sessionID: nil, name: "slow", argumentsJSON: "{}"), id: "t")
            #expect(replyFor(c, "t")?.ok == true)
            #expect(router.waitStarted())
        }   // the client closes here
        #expect(router.waitCancelled())
    }

    @Test func aRestartTheGovernorWouldHoldLeavesTheAgentRunning() throws {
        let gov = SwitchGovernor()
        let (d, path) = try daemon(in: try tempDir(), governor: gov)
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        gov.hold.withLock { $0 = true }
        c.send(.restartSession(id: s.id, whenIdle: false), id: "r")
        let r = try #require(replyFor(c, "r"))
        #expect(!r.ok)
        #expect(r.error?.contains("held") == true)
        Thread.sleep(forTimeInterval: 1.5)   // past stopGrace: nothing was terminated
        #expect(d.queue.sync { d.live[s.id].map { !$0.exited } } == true)
        #expect(d.queue.sync { d.sessions[s.id]?.restartPending } == true)
    }
}

final class SwitchGovernor: ResourceGovernor, @unchecked Sendable {
    let hold = Mutex(false)
    func snapshot() async -> SystemSnapshot? { nil }
    func admitAgentStart() async -> AdmissionVerdict {
        hold.withLock { $0 } ? AdmissionVerdict(level: .hold, reasons: ["RAM is low"]) : AdmissionVerdict(level: .go)
    }
    func setPolicy(_ policy: AdmissionPolicy) {}
}

final class SlowRouter: ToolRouter, @unchecked Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let cancelled = DispatchSemaphore(value: 0)
    func call(sessionID: SessionID?, name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String) {
        started.signal()
        try? await Task.sleep(for: .seconds(30))
        if Task.isCancelled { cancelled.signal() }
        return (true, "[]")
    }
    func waitStarted() -> Bool { started.wait(timeout: .now() + 5) == .success }
    func waitCancelled() -> Bool { cancelled.wait(timeout: .now() + 5) == .success }
}

/// A Mac app client: subscribed, so origin approvals have someone to ask.
private func macApp(_ path: String) throws -> TestClient {
    let m = try TestClient(path: path)
    m.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
    _ = m.waitEvent { if case .snapshot = $0 { return true }; return false }
    return m
}

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

/// Runs the async approval on a detached task and hands back a way to wait for its answer.
private func approve(_ d: Daemon, _ sid: SessionID?, _ origins: [String], timeout: TimeInterval = 30) -> () -> Bool? {
    let result = Box<Bool?>(nil)
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        result.set(await d.approveBrowserOrigins(sessionID: sid, origins: origins, timeout: timeout))
        sem.signal()
    }
    return { sem.wait(timeout: .now() + 10) == .success ? result.get() : nil }
}

@Suite(.serialized) struct AuditDaemonWiringTests {
    private func raised(_ c: TestClient) -> Attention? {
        if case .attentionRaised(let a) = c.waitEvent({ if case .attentionRaised = $0 { return true }; return false }) { return a }
        return nil
    }

    @Test func anOriginApprovalAsksTheOwnerAndOnlyAllowSaysYes() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        let mac = try macApp(path)
        // Allow.
        let first = approve(d, s.id, ["https://example.com"])
        let a = try #require(raised(mac))
        #expect(a.sessionID == s.id && a.kind == .permission)
        #expect(a.title.contains("https://example.com"))
        #expect(a.allowOption?.role == .allow && a.denyOption?.role == .deny)
        mac.send(.answer(attentionID: a.id, version: a.version, optionID: try #require(a.allowOption?.id), text: nil), id: "yes")
        #expect(replyFor(mac, "yes")?.ok == true)
        #expect(first() == true)
        // Deny.
        let second = approve(d, s.id, ["https://other.test"])
        let b = try #require(raised(mac))
        mac.send(.answer(attentionID: b.id, version: b.version, optionID: try #require(b.denyOption?.id), text: nil), id: "no")
        #expect(replyFor(mac, "no")?.ok == true)
        #expect(second() == false)
        // No answer in time.
        let third = approve(d, s.id, ["https://slow.test"], timeout: 0.3)
        #expect(third() == false)
    }

    @Test func anOriginApprovalWithNobodyToAskIsANo() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        #expect(approve(d, s.id, ["https://example.com"])() == false)      // no Mac app connected
        _ = try macApp(path)
        #expect(approve(d, nil, ["https://example.com"])() == false)       // no session
        #expect(approve(d, "gone", ["https://example.com"])() == false)    // unknown session
    }

    @Test func aPhoneGatewayAloneCanAnswerAnOriginApproval() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        // The gateway subscribes as an iOS client while a paired phone is attached or reachable by push.
        let phone = try TestClient(path: path)
        phone.send(.hello(ClientHello(client: .ios, clientVersion: "gateway")))
        _ = phone.waitEvent { if case .snapshot = $0 { return true }; return false }
        let pending = approve(d, s.id, ["https://example.com"])
        let a = try #require(raised(phone))
        #expect(a.risk == .high)   // still never from the lock screen
        phone.send(.answer(attentionID: a.id, version: a.version, optionID: try #require(a.allowOption?.id), text: nil), id: "yes")
        #expect(replyFor(phone, "yes")?.ok == true)
        #expect(pending() == true)
    }

    @Test func removingTheSessionRefusesItsPendingApproval() throws {
        let (d, path) = try daemon(in: try tempDir())
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))
        let mac = try macApp(path)
        let pending = approve(d, s.id, ["https://example.com"])
        _ = try #require(raised(mac))
        c.send(.removeSession(id: s.id), id: "rm")
        #expect(pending() == false)
    }

    @Test func underscoreArgumentsAreStrippedFromAgentsButNotTheApp() throws {
        #expect(Daemon.withoutPrivateArguments(#"{"url":"x","_viewer":true}"#) == #"{"url":"x"}"#)
        #expect(Daemon.withoutPrivateArguments(#"{"\u005fviewer":true}"#) == "{}")
        #expect(Daemon.withoutPrivateArguments(#"{"a_b":1}"#) == #"{"a_b":1}"#)
        let router = RecordingRouter()
        let (d, path) = try daemon(in: try tempDir(), tools: router)
        defer { d.stop() }
        let agent = try TestClient(path: path)
        agent.send(.callTool(sessionID: nil, name: "sim_list", argumentsJSON: #"{"_viewer":true,"x":1}"#), id: "a")
        _ = agent.waitEvent { if case .toolResult(let rid, _, _) = $0 { return rid == "a" }; return false }
        let mac = try macApp(path)
        mac.send(.callTool(sessionID: nil, name: "sim_list", argumentsJSON: #"{"_viewer":true}"#), id: "m")
        _ = mac.waitEvent { if case .toolResult(let rid, _, _) = $0 { return rid == "m" }; return false }
        let seen = router.seen.withLock { $0 }
        #expect(seen.count == 2)
        #expect(seen.first.map { !$0.contains("_viewer") && $0.contains("\"x\"") } == true)
        #expect(seen.last?.contains("_viewer") == true)
    }

    @Test func retentionCountsOnlyRunningSessionsAsLive() {
        let running = LiveSession(id: "run", pid: 1, master: -1, writer: FDWriter(fd: -1, queue: .main))
        let ended = LiveSession(id: "end", pid: 2, master: -1, writer: FDWriter(fd: -1, queue: .main))
        ended.exited = true
        let ids = Retention.runningIDs(["run": running, "end": ended])
        #expect(ids == ["run"])
        let old = Date(timeIntervalSinceNow: -400 * 24 * 3600)
        let s = Session(id: "end", projectID: "p", harnessID: "generic", title: "t", cwd: "/tmp", state: .exited, updatedAt: old)
        #expect(Retention.expiredTranscripts([s], liveIDs: ids, now: .now, maxAge: 60) == ["end"])
    }

    @Test func theMacAppClosingClearsItsDeviceViews() throws {
        let fired = Mutex(0)
        let (d, path) = try daemon(in: try tempDir(), configure: { $0.macAppDisconnected = { fired.withLock { $0 += 1 } } })
        defer { d.stop() }
        do { let cli = try TestClient(path: path); _ = snapshot(cli) }   // a plain client closing: no
        do { _ = try macApp(path) }                                       // the app closing: yes
        let deadline = Date().addingTimeInterval(3)
        while fired.withLock({ $0 }) == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        Thread.sleep(forTimeInterval: 0.2)
        #expect(fired.withLock { $0 } == 1)
    }

    @Test func anUnusableStateFileIsToldToTheOwner() throws {
        let dir = try tempDir()
        try Data("not json".utf8).write(to: dir.appending(path: "state.json"))
        let told = Box<String?>(nil)
        let (d, _) = try daemon(in: dir, configure: { $0.notifyOwner = { _, body in told.set(body) } })
        d.stop()
        let body = try #require(told.get())
        #expect(body.contains("state.json.bad-"))
        #expect(body.contains("Nothing will be saved until the daemon restarts"))
        #expect(!body.contains("\u{2014}"))
    }
}

final class RecordingRouter: ToolRouter, @unchecked Sendable {
    let seen = Mutex<[String]>([])
    func call(sessionID: SessionID?, name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String) {
        seen.withLock { $0.append(argumentsJSON) }
        return (true, "[]")
    }
}
