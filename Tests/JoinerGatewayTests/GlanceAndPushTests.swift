import Testing
import Foundation
import CryptoKit
import JoinerProtocol
@testable import JoinerGateway

@Suite struct ClientCompatibilityTests {
    @Test func versionsBeforeOnePointOneDontKnowReady() {
        #expect(ClientCompatibility(appVersion: "0.1.0").needsRewrite)
        #expect(ClientCompatibility(appVersion: "1.0").needsRewrite)
        #expect(ClientCompatibility(appVersion: "1.0.9").needsRewrite)
        #expect(ClientCompatibility(appVersion: "").needsRewrite)
        #expect(ClientCompatibility(appVersion: "garbage").needsRewrite)
        #expect(!ClientCompatibility(appVersion: "1.1").needsRewrite)
        #expect(!ClientCompatibility(appVersion: "1.1.0").needsRewrite)
        #expect(!ClientCompatibility(appVersion: "1.10").needsRewrite)
        #expect(!ClientCompatibility(appVersion: "2.0.3").needsRewrite)
        #expect(!ClientCompatibility.current.needsRewrite)
    }

    @Test func readyBecomesStartingInSessionsAndSnapshots() throws {
        var ready = Session(projectID: "p", harnessID: "claude", title: "t", cwd: "/", state: .ready)
        let working = Session(projectID: "p", harnessID: "claude", title: "w", cwd: "/", state: .working)
        guard case .sessionUpserted(let s)? = ClientCompatibility.legacy(.sessionUpserted(ready)) else { Issue.record("no rewrite"); return }
        #expect(s.state == .starting && s.id == ready.id)
        #expect(ClientCompatibility.legacy(.sessionUpserted(working)) == nil)
        ready.state = .ready
        let full = FullState(projects: [], accounts: [], sessions: [working, ready], attention: [], harnesses: [], system: nil, policy: .default)
        guard case .snapshot(let rewritten)? = ClientCompatibility.legacy(.snapshot(full)) else { Issue.record("no rewrite"); return }
        #expect(rewritten.sessions.map(\.state) == [.working, .starting])
        #expect(ClientCompatibility.legacy(.snapshot(FullState(projects: [], accounts: [], sessions: [working], attention: [], harnesses: [],
                                                               system: nil, policy: .default))) == nil)
    }

    @Test func replayRingServesRewrittenFramesToOldBuilds() {
        var ring = ReplayRing(capacity: 10)
        ring.record(seq: 1, data: Data("new1".utf8), legacy: Data("old1".utf8), isSystem: false)
        ring.record(seq: 2, data: Data("same".utf8), isSystem: false)
        #expect(ring.frames(after: 0).map { String(decoding: $0, as: UTF8.self) } == ["new1", "same"])
        #expect(ring.frames(after: 0, legacy: true).map { String(decoding: $0, as: UTF8.self) } == ["old1", "same"])
    }
}

@Suite struct GlanceSnapshotTests {
    @Test func buildsNeedsYouAndRunningLists() {
        let p = Project(id: "p", name: "Proj", kind: .other, rootPath: "/")
        let a = Session(id: "a", projectID: "p", harnessID: "claude", title: "A", cwd: "/", state: .needsInput)
        let b = Session(id: "b", projectID: "p", harnessID: "claude", title: "B", cwd: "/", state: .working, activity: "Building")
        let c = Session(id: "c", projectID: "p", harnessID: "claude", title: "C", cwd: "/", state: .done)
        let att = Attention(id: "x", sessionID: "a", kind: .permission, title: "Run tests?")
        let g = GlanceSnapshot.make(sessions: [a, b, c], attention: [att], projects: [p], system: nil, macName: "Mac", live: true)
        #expect(g.needsYouCount == 1 && g.needsYou.first?.line == "Run tests?" && g.needsYou.first?.project == "Proj")
        #expect(g.runningCount == 1 && g.running.first?.line == "Building")
        #expect(g.paired && g.live)
    }

    @Test func pushPatchesAdjustCounts() {
        var g = GlanceSnapshot(paired: true, running: [GlanceAgent(id: "s", project: "P", title: "T", harnessID: "h", state: .working, since: .now)])
        g.noteNeedsYou(attentionID: "x", sessionID: "s", title: "P needs you", line: "Allow?")
        #expect(g.needsYouCount == 1 && g.runningCount == 0 && g.needsYou.first?.title == "T")
        g.noteNeedsYou(attentionID: "x", sessionID: "s", title: "P needs you", line: "Allow?")
        #expect(g.needsYouCount == 1)
        g.resolve(attentionID: "x")
        #expect(g.needsYouCount == 0)
        g.running = [GlanceAgent(id: "t", project: "", title: "", harnessID: "h", state: .working, since: .now)]; g.runningCount = 1
        g.noteFinished(sessionID: "t")
        #expect(g.runningCount == 0)
    }

    @Test func linesAreTrimmedToOne() {
        #expect(GlanceSnapshot.line("  first line\nsecond") == "first line")
        #expect(GlanceSnapshot.line("   ") == nil)
        #expect(GlanceSnapshot.line(String(repeating: "x", count: 300))?.count == GlanceSnapshot.maxLine)
    }

    @Test func sameContentIgnoresSaveTimeButNotCounts() {
        let a = GlanceSnapshot(savedAt: .now, paired: true)
        var b = a; b.savedAt = a.savedAt.addingTimeInterval(60)
        #expect(a.sameContent(as: b))
        b.needsYouCount = 2
        #expect(!a.sameContent(as: b))
    }
}

private actor Requests {
    var items: [URLRequest] = []
    func add(_ r: URLRequest) { items.append(r) }
}

/// Live Activities were removed. Paired-device files written before that still hold their tokens.
@Suite struct LiveActivityRemovalTests {
    /// A devices.json row as an older Mac wrote it, with a push-to-start token and an activity token.
    private func writeOldFile(in dir: URL) throws {
        let key = Data(repeating: 4, count: 32).base64EncodedString()
        let row = """
        [{"id":"d1","name":"Phone","publicKey":"AQ==","pairedAt":"2026-10-01T10:00:00Z","readOnly":false,
          "pushToken":"aabb","pushEnvironment":"development","pushKey":"\(key)",
          "activityStartToken":"ccdd","activityTokens":{"s":"eeff"},"activityEnvironment":"development"}]
        """
        try Data(row.utf8).write(to: dir.appending(path: "devices.json"))
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcla\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func oldRecordWithActivityTokensStillDecodesAndSavesWithoutThem() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeOldFile(in: dir)
        let store = DeviceStore(directory: dir)
        #expect(store.loadError == nil && store.setAside == nil)
        let d = try #require(store.device(id: "d1"))
        #expect(d.pushToken == "aabb" && d.pushKey.count == 32)
        try store.save()
        let saved = String(decoding: try Data(contentsOf: dir.appending(path: "devices.json")), as: UTF8.self)
        #expect(!saved.contains("activity"))
        #expect(saved.contains("aabb"))
    }

    @Test func gatewaySendsNoActivityPushEvenWithStoredTokens() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeOldFile(in: dir)
        try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
            .write(to: dir.appending(path: "apns.json"))
        try P256.Signing.PrivateKey().pemRepresentation.write(to: dir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)
        let devices = DeviceStore(directory: dir).devices
        let reqs = Requests()
        let n = PushNotifier(directory: dir, send: { r in await reqs.add(r); return (200, Data()) }, log: { _ in },
                             devices: { devices }, invalidToken: { _ in })
        var s = Session(id: "s", projectID: "p", harnessID: "claude", title: "T", cwd: "/", state: .starting)
        await n.handle(.projectUpserted(Project(id: "p", name: "Proj", kind: .other, rootPath: "/")))
        await n.handle(.sessionUpserted(s))
        s.state = .working
        await n.handle(.sessionUpserted(s))
        await n.handle(.attentionRaised(Attention(id: "a", sessionID: "s", kind: .question, title: "Which branch?")))
        s.state = .error
        await n.handle(.sessionUpserted(s))
        let sent = await reqs.items
        // Ordinary alerts still go to the notification token; nothing goes to the activity tokens.
        #expect(sent.contains { $0.value(forHTTPHeaderField: "apns-push-type") == "alert" })
        #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "apns-push-type") != "liveactivity" })
        #expect(sent.allSatisfy { $0.url?.path == "/3/device/aabb" })
    }
}
