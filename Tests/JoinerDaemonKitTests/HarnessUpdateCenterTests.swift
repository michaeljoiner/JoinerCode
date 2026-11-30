import Testing
import Foundation
import Darwin
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A catalog whose "claude" is one version behind until `update` runs. Nothing touches a real CLI.
final class FakeCatalog: HarnessCatalog, Sendable {
    private struct State { var installed = "1.0.0"; var auto = false; var calls = 0; var fail = false
                           var failText = "npm exited 1\nsecond line" }
    private let state = Mutex(State())

    func infos() -> [HarnessInfo] {
        let st = state.withLock { $0 }
        var i = HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "C", colorHex: "#000000", installed: true,
                            installedVersion: st.installed, latestVersion: "1.1.0", statusStrategy: .hooks, supportsAccounts: false)
        i.updateMethod = "npm"; i.autoUpdate = st.auto ? true : nil
        return [i]
    }
    func checkUpdates() async -> [HarnessInfo] { infos() }
    func update(_ id: HarnessID) async throws {
        let (fail, text) = state.withLock { s -> (Bool, String) in s.calls += 1; return (s.fail, s.failText) }
        if fail { throw DaemonError.message(text) }
        state.withLock { $0.installed = "1.1.0" }
    }
    func setAutoUpdate(_ id: HarnessID, enabled: Bool) -> [HarnessInfo] {
        state.withLock { $0.auto = enabled }
        return infos()
    }
    var calls: Int { state.withLock { $0.calls } }
    func failUpdates(_ text: String? = nil) { state.withLock { $0.fail = true; if let text { $0.failText = text } } }
}

private func makeUpdateDaemon(_ catalog: FakeCatalog) throws -> (Daemon, String) {
    let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sock = dir.appending(path: "s.sock")
    let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, harnesses: catalog,
                   configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                        loginPATH: "/usr/bin:/bin", stopGrace: 1))
    try d.start()
    return (d, sock.path)
}

private func waitHarness(_ c: TestClient, timeout: TimeInterval = 5, _ match: (HarnessInfo) -> Bool) -> HarnessInfo? {
    var found: HarnessInfo?
    _ = c.waitEvent(timeout: timeout) { e in
        if case .harnesses(let list) = e, let i = list.first(where: { $0.id == "claude" }), match(i) { found = i; return true }
        return false
    }
    return found
}

private func reply(_ c: TestClient, _ id: String, timeout: TimeInterval = 5) -> (ok: Bool, error: String?)? {
    var out: (Bool, String?)?
    _ = c.waitEvent(timeout: timeout) { e in
        if case .reply(let rid, let ok, let err, _) = e, rid == id { out = (ok, err); return true }
        return false
    }
    return out
}

@Suite(.serialized) struct HarnessUpdateCenterTests {
    @Test func updatesRightAwayWhenNoAgentIsWorking() throws {
        let catalog = FakeCatalog()
        let (d, path) = try makeUpdateDaemon(catalog)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        c.send(.updateHarness(id: "claude"), id: "u")
        let r = try #require(reply(c, "u"))
        #expect(r.ok)
        #expect(catalog.calls == 1)
    }

    @Test func queuesBehindAWorkingAgentThenRunsWhenItEnds() throws {
        let catalog = FakeCatalog()
        let (d, path) = try makeUpdateDaemon(catalog)
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c, harness: "claude"))
        // A permission prompt means the agent is mid-turn.
        let hook = try UnixSocket.connect(path: path)
        var msg = Data("{\"hook\":\"Notification\",\"session\":\"\(s.id)\"}\n".utf8)
        msg.append(Data(#"{"message":"Claude needs your permission to use Bash"}"#.utf8))
        UnixSocket.writeAll(hook, msg); shutdown(hook, SHUT_WR); defer { close(hook) }
        _ = c.waitEvent { if case .attentionRaised = $0 { return true }; return false }

        c.send(.updateHarness(id: "claude"), id: "u")
        let queued = try #require(waitHarness(c) { $0.updateState == .queued })
        #expect(queued.updateNote?.contains("1 working agent") == true)
        #expect(catalog.calls == 0)

        c.send(.stopSession(id: s.id))
        let done = waitHarness(c, timeout: 10) { $0.updateState == nil && $0.installedVersion == "1.1.0" }
        #expect(done != nil)
        #expect(catalog.calls == 1)
    }

    @Test func autoUpdateRunsOnceAndAFailedVersionIsNotRetried() throws {
        let catalog = FakeCatalog()
        catalog.failUpdates()
        let (d, path) = try makeUpdateDaemon(catalog)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        c.send(.setHarnessAutoUpdate(id: "claude", enabled: true), id: "a")
        let ack = try #require(reply(c, "a"))
        #expect(ack.ok)
        let failed = try #require(waitHarness(c) { $0.updateState == .failed })
        #expect(failed.updateNote == "npm exited 1")
        // Another version check with the same latest version must not try again.
        c.send(.checkHarnessUpdates, id: "chk")
        _ = reply(c, "chk")
        Thread.sleep(forTimeInterval: 0.5)
        #expect(catalog.calls == 1)
    }

    /// Antigravity answers "update already in progress" while its own updater runs: that is retried
    /// later, not recorded as a failure of the version.
    @Test func aBusyAutoUpdateIsRetriedLaterNotFailed() throws {
        let catalog = FakeCatalog()
        catalog.failUpdates("Update failed: Exit 1.\nError: update already in progress")
        let (d, path) = try makeUpdateDaemon(catalog)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        c.send(.setHarnessAutoUpdate(id: "claude", enabled: true), id: "a")
        _ = reply(c, "a")
        var retryAt: Date?
        for _ in 0..<50 where retryAt == nil {
            Thread.sleep(forTimeInterval: 0.1)
            retryAt = d.queue.sync { d.status.harnessUpdates.busyRetryAt["claude"] }
        }
        let at = try #require(retryAt)
        #expect(at.timeIntervalSinceNow > 14 * 60)
        d.queue.sync {
            #expect(d.status.harnessUpdates.failed["claude"] == nil)
            #expect(d.failedAutoUpdates()["claude"] == nil)
            #expect(d.harnessInfos.first?.updateState == nil)
        }
        // A version check while it waits does not start another attempt.
        c.send(.checkHarnessUpdates, id: "chk")
        _ = reply(c, "chk")
        Thread.sleep(forTimeInterval: 0.5)
        #expect(catalog.calls == 1)
        #expect(Daemon.isBusyUpdateFailure("An update is already running"))
        #expect(!Daemon.isBusyUpdateFailure("Cask 'codex' is not installed."))
    }

    @Test func autoUpdateStartsUpdateWhenIdle() throws {
        let catalog = FakeCatalog()
        let (d, path) = try makeUpdateDaemon(catalog)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        c.send(.setHarnessAutoUpdate(id: "claude", enabled: true), id: "a")
        _ = reply(c, "a")
        #expect(waitHarness(c) { $0.installedVersion == "1.1.0" && $0.updateState == nil } != nil)
        #expect(catalog.calls == 1)
    }
}

@Suite(.serialized) struct SessionTokenTests {
    private func toolReply(_ path: String, token: String?, client: ClientKind = .cli, session: String,
                           macToken: String? = nil) throws -> (ok: Bool, error: String?)? {
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: client, clientVersion: "t", sessionToken: token, macToken: macToken)))
        c.send(.callTool(sessionID: session, name: "no_such_tool", argumentsJSON: "{}"), id: "call")
        return reply(c, "call")
    }

    @Test func tokenIsStableAndPerSession() throws {
        let (d, _) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        #expect(d.sessionToken(for: "A") == d.sessionToken(for: "A"))
        #expect(d.sessionToken(for: "A") != d.sessionToken(for: "B"))
        #expect(d.sessionToken(for: "A").count == 64)
    }

    @Test func wrongTokenIsRefusedValidAndMacAreAccepted() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let sid = "SESSION-1"
        let valid = try #require(try toolReply(path, token: d.sessionToken(for: sid), session: sid))
        #expect(valid.ok)
        // Another session's token does not work for this one.
        let other = try #require(try toolReply(path, token: d.sessionToken(for: "SESSION-2"), session: sid))
        #expect(other.ok == false)
        #expect(other.error == "invalid session token")
        let junk = try #require(try toolReply(path, token: "zz", session: sid))
        #expect(junk.ok == false)
        // The Mac app acts as the user.
        let mac = try #require(try toolReply(path, token: nil, client: .mac, session: sid))
        #expect(mac.ok)
    }

    @Test func missingTokenIsRefusedForAnUnknownSession() throws {
        #expect(SessionTokens.enforce)
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let r = try #require(try toolReply(path, token: nil, session: "SESSION-1"))
        #expect(r.ok == false)
        #expect(r.error == "missing session token")
    }

    @Test func sessionsFromBeforeTokensAreGrandfathered() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "tokens-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = SessionTokens(keyURL: dir.appending(path: "session-token.key"))
        // The first enforcing daemon's start is kept: a later start doesn't move the cutoff.
        #expect(abs(first.enforcedSince.timeIntervalSinceNow) < 5)
        let again = SessionTokens(keyURL: dir.appending(path: "session-token.key"))
        #expect(again.enforcedSince == first.enforcedSince)
        let cutoff = again.enforcedSince
        #expect(SessionTokens.grandfathered(startedAt: cutoff.addingTimeInterval(-3600), cutoff: cutoff))
        #expect(!SessionTokens.grandfathered(startedAt: cutoff.addingTimeInterval(3600), cutoff: cutoff))
        #expect(!SessionTokens.grandfathered(startedAt: nil, cutoff: cutoff))
    }

    @Test func macClientTokenIsCheckedWhenPresent() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let file = URL(fileURLWithPath: path).deletingLastPathComponent().appending(path: "mac.token")
        let token = try String(contentsOf: file, encoding: .utf8)
        #expect(token.count == 64)
        let good = try #require(try toolReply(path, token: nil, client: .mac, session: "S", macToken: token))
        #expect(good.ok)
        let bad = try #require(try toolReply(path, token: nil, client: .mac, session: "S", macToken: String(repeating: "0", count: 64)))
        #expect(bad.error == "invalid client token")
        // An app from before the token existed is still trusted while `enforceMac` is off.
        #expect(!SessionTokens.enforceMac)
        let old = try #require(try toolReply(path, token: nil, client: .mac, session: "S"))
        #expect(old.ok)
    }

    @Test func aTokenHelloGetsNoSnapshot() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t", sessionToken: d.sessionToken(for: "S"))))
        #expect(c.waitEvent(timeout: 0.5) { if case .snapshot = $0 { return true }; return false } == nil)
    }
}
