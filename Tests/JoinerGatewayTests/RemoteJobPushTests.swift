import Testing
import Foundation
import CryptoKit
import JoinerProtocol
import JoinerRemoteKit
@testable import JoinerGateway

/// A remote job that fails, or a long one that finishes, pushes to paired phones once.
@Suite struct RemoteJobPushTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func job(_ id: String, _ phase: RemoteJob.Phase, ran: TimeInterval = 60, session: SessionID? = "s1",
                     exit: Int? = nil, tail: String? = nil, error: String? = nil) -> RemoteJob {
        RemoteJob(id: id, host: "mini", projectID: "p1", sessionID: session, sessionTitle: "old title", label: "cargo build",
                  command: "cargo build", cwd: "/x", phase: phase, queuedAt: t0, startedAt: t0.addingTimeInterval(3),
                  endedAt: phase.isFinished ? t0.addingTimeInterval(3 + ran) : nil, exitCode: exit, error: error, tail: tail)
    }

    // MARK: Content

    @Test func failureSaysWhereAndWhy() throws {
        let c = try #require(PushNotifier.remoteJobContent(job("a", .failed, exit: 65, tail: "Compiling\nerror: no such module 'Foo'\n  \n"),
                                                           projectName: "atlas", agentName: "Release"))
        #expect(c.title == "Build failed on mini")
        #expect(c.body == "atlas · Release: cargo build failed (exit 65): error: no such module 'Foo'")
        #expect(c.category == "ERROR")
        #expect(c.sessionID == "s1" && c.threadID == "p1")
    }

    @Test func timeoutUsesTheErrorAndTheSavedTabTitle() throws {
        let c = try #require(PushNotifier.remoteJobContent(job("a", .timedOut, error: "no output for 30 minutes"),
                                                           projectName: nil, agentName: nil))
        #expect(c.body == "old title: cargo build timed out: no output for 30 minutes")
    }

    @Test func onlyLongSuccessesPush() throws {
        #expect(PushNotifier.remoteJobContent(job("a", .succeeded, ran: 299), projectName: "atlas", agentName: nil) == nil)
        let c = try #require(PushNotifier.remoteJobContent(job("a", .succeeded, ran: 314), projectName: "atlas", agentName: "Release"))
        #expect(c.title == "Build finished on mini" && c.category == "DONE")
        #expect(c.body == "atlas · Release: cargo build succeeded after 5m 14s")
        for p in [RemoteJob.Phase.queued, .syncing, .running, .pulling, .cancelled] {
            #expect(PushNotifier.remoteJobContent(job("a", p, ran: 900), projectName: nil, agentName: nil) == nil)
        }
    }

    @Test func collapseIDMatchesThePhonesAndStaysShort() {
        #expect(PushNotifier.remoteJobCollapseID("job1") == "remote-job-job1")
        #expect(PushNotifier.remoteJobCollapseID(String(repeating: "x", count: 100)).utf8.count == 64)
    }

    // MARK: Notifier

    @Test func pushesOnceWhenAJobEndsAndNeverForWhatTheSnapshotKnew() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcrj\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
            .write(to: dir.appending(path: "apns.json"))
        try P256.Signing.PrivateKey().pemRepresentation.write(to: dir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)
        let pushKey = Data(repeating: 7, count: 32)
        let device = StoredDevice(id: "d1", name: "Phone", publicKey: Data([1]), pairedAt: t0, pushToken: "aabb",
                                  pushEnvironment: "development", pushKey: pushKey)
        let sent = Sent()
        let n = PushNotifier(directory: dir, send: { r in await sent.add(r); return (200, Data()) }, log: { _ in },
                             devices: { [device] }, invalidToken: { _ in })

        let project = Project(id: "p1", name: "atlas", kind: .other, rootPath: "/x")
        let session = Session(id: "s1", projectID: "p1", harnessID: "claude", title: "Release", cwd: "/x", state: .working)
        await n.handle(.snapshot(FullState(projects: [project], sessions: [session],
                                           remoteJobs: [job("old", .failed, exit: 1), job("run", .running), job("long", .running)])))
        // Already failed before the gateway looked: no push, and a repeat of it says nothing either.
        await n.handle(.remoteJobUpserted(job: job("old", .failed, exit: 1)))
        await n.handle(.remoteJobUpserted(job: job("run", .pulling)))
        await n.handle(.remoteJobUpserted(job: job("run", .failed, exit: 2, tail: "error: boom")))
        await n.handle(.remoteJobUpserted(job: job("run", .failed, exit: 2, tail: "error: boom")))
        await n.handle(.remoteJobUpserted(job: job("long", .succeeded, ran: 600)))
        await n.handle(.remoteJobUpserted(job: job("quick", .succeeded, ran: 20)))
        await n.handle(.remoteJobUpserted(job: job("stop", .cancelled, ran: 900)))

        let requests = await sent.items
        #expect(requests.map { $0.value(forHTTPHeaderField: "apns-collapse-id") } == ["remote-job-run", "remote-job-long"])
        #expect(requests.map { $0.value(forHTTPHeaderField: "apns-priority") } == ["10", "5"])
        let contents = requests.compactMap { r -> PushContent? in
            guard let body = r.httpBody, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
            return RemotePush.open(json, pushKey: pushKey)
        }
        #expect(contents.map(\.title) == ["Build failed on mini", "Build finished on mini"])
        #expect(contents.first?.body == "atlas · Release: cargo build failed (exit 2): error: boom")
        #expect(contents.allSatisfy { $0.sessionID == "s1" })
    }
}

private actor Sent {
    var items: [URLRequest] = []
    func add(_ r: URLRequest) { items.append(r) }
}
