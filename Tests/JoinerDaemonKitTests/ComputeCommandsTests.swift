import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerDaemonKit

/// A provider with canned answers, standing in for the SSH-backed one.
private final class FakeCompute: BuildComputeProvider, @unchecked Sendable {
    let observer = Mutex<BuildComputeObserver?>(nil)
    let cancelled = Mutex<[String]>([])
    let host = BuildHost(name: "pc", hostname: "winpc")
    var job: RemoteJob { RemoteJob(id: "rj-1", host: "pc", label: "build", command: "dotnet build", cwd: ".", queuedAt: Date(timeIntervalSince1970: 1_700_000_000)) }

    func snapshot() -> (hosts: [BuildHostState], jobs: [RemoteJob]) { ([BuildHostState(host: host)], [job]) }
    func hostStates(refresh: Bool) async -> [BuildHostState] { [BuildHostState(host: host)] }
    func upsert(_ host: BuildHost) async throws {}
    func remove(name: String) async throws { throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "nope"]) }
    func test(name: String) async -> [BuildHostCheckStep] { [BuildHostCheckStep(id: "reach", title: "Reach", ok: true)] }
    func generateKey() async throws -> BuildHostKey { BuildHostKey(keyPath: "~/.ssh/k", publicKey: "ssh-ed25519 AAA") }
    func jobs(limit: Int?) -> [RemoteJob] { [job] }
    func log(jobID: String, fromByte: Int) -> RemoteJobLogChunk? {
        jobID == "rj-1" ? RemoteJobLogChunk(text: "line\n", nextByte: 5, done: false) : nil
    }
    func cancel(jobID: String) -> Bool { cancelled.withLock { $0.append(jobID) }; return jobID == "rj-1" }
    func cleanMirrors(name: String) async throws -> String { "Freed 1 KB on \(name)." }
    func observe(_ o: BuildComputeObserver?) { observer.withLock { $0 = o } }
}

@Suite(.serialized) struct ComputeCommandsTests {
    private func start(_ kind: ClientKind = .mac) throws -> (Daemon, String, TestClient, FakeCompute) {
        let fake = FakeCompute()
        ComputeHub.install(fake)
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: kind, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        return (d, path, c, fake)
    }

    private func request(_ c: TestClient, _ command: Command) -> (ok: Bool, error: String?, payload: String?) {
        let id = UUID().uuidString
        c.send(command, id: id)
        var out: (Bool, String?, String?) = (false, nil, nil)
        _ = c.waitEvent(timeout: 10) { e in
            guard case .reply(let rid, let ok, let error, let payload) = e, rid == id else { return false }
            out = (ok, error, payload); return true
        }
        return out
    }

    @Test func answersTheReadCommands() throws {
        let (d, _, c, _) = try start()
        defer { d.stop(); ComputeHub.install(nil) }
        let hosts = request(c, .buildHosts(refresh: nil))
        #expect(hosts.ok && hosts.payload?.contains("\"pc\"") == true)
        #expect(request(c, .remoteJobs(limit: nil)).payload?.contains("rj-1") == true)
        let log = request(c, .remoteJobLog(jobID: "rj-1", fromByte: nil))
        #expect(log.ok && log.payload?.contains("line") == true)
        #expect(!request(c, .remoteJobLog(jobID: "zzz", fromByte: 0)).ok)
        #expect(request(c, .testBuildHost(name: "pc")).ok)
        #expect(request(c, .generateBuildHostKey).payload?.contains("ssh-ed25519") == true)
        #expect(request(c, .cleanBuildHostMirrors(name: "pc")).payload?.contains("Freed") == true)
        #expect(request(c, .removeBuildHost(name: "pc")).error?.contains("nope") == true)
    }

    @Test func hostEditsAndRoutingAreForTheMacApp() throws {
        let (d, path, mac, _) = try start()
        defer { d.stop(); ComputeHub.install(nil) }
        let phone = try TestClient(path: path)
        phone.send(.hello(ClientHello(client: .ios, clientVersion: "t")))
        _ = phone.waitEvent { if case .snapshot = $0 { return true }; return false }
        #expect(!request(phone, .upsertBuildHost(host: BuildHost(name: "x", hostname: "x"))).ok)
        #expect(!request(phone, .generateBuildHostKey).ok)
        #expect(request(phone, .remoteJobs(limit: 5)).ok)          // reading is fine from a phone
        #expect(request(mac, .upsertBuildHost(host: BuildHost(name: "x", hostname: "x"))).ok)
    }

    @Test func routingIsPerProjectAndReachesTheGate() throws {
        let (d, _, c, _) = try start()
        defer { d.stop(); ComputeHub.install(nil) }
        let p = Project(name: "P", kind: .other, rootPath: "/tmp")
        #expect(request(c, .upsertProject(p)).ok)
        #expect(request(c, .setBuildRouting(projectID: p.id, routing: BuildRouting(mode: .always, host: "pc"))).error?.contains("No build computer") != true)
        let bad = request(c, .setBuildRouting(projectID: p.id, routing: BuildRouting(mode: .prefer, host: "nope")))
        #expect(!bad.ok && bad.error?.contains("nope") == true)
        #expect(request(c, .setBuildRouting(projectID: ProjectID(), routing: nil)).error == "no such project")
        #expect(request(c, .setBuildRouting(projectID: p.id, routing: BuildRouting(mode: .prefer, host: "pc"))).ok)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        let state = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        guard case .snapshot(let snap)? = state else { Issue.record("no snapshot"); return }
        #expect(snap.projects.first { $0.id == p.id }?.buildRouting == BuildRouting(mode: .prefer, host: "pc"))
        #expect(snap.buildHosts?.first?.host.name == "pc")
        #expect(snap.remoteJobs?.first?.id == "rj-1")
        #expect(ComputeHub.routing(forSession: SessionID()) == .default)
    }

    @Test func outputGoesOnlyToWatchersAndStatusToEveryone() throws {
        let (d, path, watcher, fake) = try start()
        defer { d.stop(); ComputeHub.install(nil) }
        let other = try TestClient(path: path)
        other.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = other.waitEvent { if case .snapshot = $0 { return true }; return false }
        #expect(request(watcher, .watchRemoteJob(jobID: "rj-1", on: true)).ok)
        let obs = try #require(fake.observer.withLock { $0 })
        obs.jobOutput("rj-1", Data("hello ✅\n".utf8))
        obs.jobChanged(fake.job)
        let got = watcher.waitEvent { if case .remoteJobOutput = $0 { return true }; return false }
        guard case .remoteJobOutput(let id, let base64)? = got else { Issue.record("watcher got no output"); return }
        // Base64 on the wire, like wire.tsv and the Windows daemon; it decodes back to the exact bytes.
        #expect(id == "rj-1" && Data(base64Encoded: base64) == Data("hello ✅\n".utf8))
        // The other connection sees the job change, never the output.
        var sawOutput = false
        _ = other.waitEvent(timeout: 1) { e in
            if case .remoteJobOutput = e { sawOutput = true }
            if case .remoteJobUpserted = e { return true }
            return false
        }
        #expect(!sawOutput)
        // Stop watching: the next output is not delivered.
        #expect(request(watcher, .watchRemoteJob(jobID: "rj-1", on: false)).ok)
        obs.jobOutput("rj-1", Data("more\n".utf8))
        var late = false
        _ = watcher.waitEvent(timeout: 0.7) { if case .remoteJobOutput = $0 { late = true }; return false }
        #expect(!late)
        #expect(request(watcher, .cancelRemoteJob(jobID: "rj-1")).ok)
        #expect(!request(watcher, .cancelRemoteJob(jobID: "gone")).ok)
    }

    @Test func withoutAProviderTheCommandsSayWhy() throws {
        ComputeHub.install(nil)
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let r = request(c, .buildHosts(refresh: nil))
        #expect(!r.ok && r.error?.contains("not set up") == true)
    }
}
