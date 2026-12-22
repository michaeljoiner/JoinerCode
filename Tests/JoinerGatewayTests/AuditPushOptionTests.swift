import Testing
import Foundation
import CryptoKit
import JoinerProtocol
import JoinerRemoteKit
@testable import JoinerGateway

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "jcpush\(UInt32.random(in: 0..<10_000_000))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private actor Sent {
    var requests: [URLRequest] = []
    func add(_ r: URLRequest) { requests.append(r) }
}

/// Builds the push the Mac sends for `attention` and opens it as the phone would.
private func pushContent(for attention: Attention) async throws -> PushContent {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
        .write(to: dir.appending(path: "apns.json"))
    try P256.Signing.PrivateKey().pemRepresentation.write(to: dir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)
    let pushKey = Data(repeating: 3, count: 32)
    var d = StoredDevice(id: "d1", name: "Phone", publicKey: Data([1]), pairedAt: .now, pushKey: pushKey)
    d.pushToken = "aabb"
    let device = d
    let sent = Sent()
    let n = PushNotifier(directory: dir, send: { r in await sent.add(r); return (200, Data()) }, log: { _ in },
                         devices: { [device] }, invalidToken: { _ in })
    await n.handle(.attentionRaised(attention))
    let body = try #require(await sent.requests.first?.httpBody)
    let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    return try #require(RemotePush.open(obj, pushKey: pushKey))
}

private func permission(_ options: [AttentionOption]) -> Attention {
    Attention(sessionID: "s", kind: .permission, title: "Allow Bash?", detail: "rm -rf build", options: options)
}

@Suite struct AuditPushOptionTests {
    @Test func rolesGiveBothIDs() async throws {
        // Deny listed first and marked primary: position and primacy must not matter once roles exist.
        let c = try await pushContent(for: permission([
            AttentionOption(id: "n", label: "No", keystrokes: "3", isPrimary: true, role: .deny),
            AttentionOption(id: "y", label: "Yes", keystrokes: "1", role: .allow),
            AttentionOption(id: "a", label: "Always", keystrokes: "2", role: .allowAlways),
        ]))
        #expect(c.allowOptionID == "y")
        #expect(c.denyOptionID == "n")
    }

    @Test func unclearOptionsGiveNeither() async throws {
        // Roles present but none is Allow or Deny, and labels that only look like answers.
        let c = try await pushContent(for: permission([
            AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true, role: .other),
            AttentionOption(id: "2", label: "No", keystrokes: "2", role: .other),
        ]))
        #expect(c.allowOptionID == nil)
        #expect(c.denyOptionID == nil)
        // No roles, no primary, no recognised deny id: nothing is guessed from labels or order.
        let c2 = try await pushContent(for: permission([
            AttentionOption(id: "first", label: "Allow", keystrokes: "1"),
            AttentionOption(id: "second", label: "Deny", keystrokes: "2"),
        ]))
        #expect(c2.allowOptionID == nil)
        #expect(c2.denyOptionID == nil)
    }

    @Test func aDenyOptionIsNeverTheAllowID() async throws {
        let c = try await pushContent(for: permission([
            AttentionOption(id: "n", label: "No", keystrokes: "\u{1b}", isPrimary: true, role: .deny),
        ]))
        #expect(c.allowOptionID == nil)
        #expect(c.denyOptionID == "n")
    }

    @Test func questionsHaveNoAllowOrDeny() async throws {
        let q = Attention(sessionID: "s", kind: .question, title: "Which one?", options: [
            AttentionOption(id: "1", label: "A", keystrokes: "1", isPrimary: true, role: .allow),
        ])
        let c = try await pushContent(for: q)
        #expect(c.allowOptionID == nil && c.denyOptionID == nil)
    }
}

@Suite struct AuditDeviceFileProblemTests {
    private func gateway(_ dir: URL) -> Gateway {
        var cfg = GatewayConfiguration()
        cfg.port = 0
        cfg.directory = dir
        cfg.keyStore = InMemoryDeviceKeyStore()
        cfg.tailnetFactory = nil
        return Gateway(configuration: cfg)
    }

    @Test func aDamagedTableIsReportedWithTheCopysPath() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not json".utf8).write(to: dir.appending(path: "devices.json"))
        let problem = try #require(await gateway(dir).deviceFileProblem)
        #expect(problem.hasPrefix("The paired devices file could not be read. A copy was kept at \(dir.path)"))
        #expect(problem.contains("devices.json.unreadable-"))
        #expect(problem.hasSuffix("Pair your phones again."))
    }

    @Test func anUnreadableTableIsReported() async throws {
        let dir = try tempDir()
        defer { chmod(dir.appending(path: "devices.json").path, 0o600); try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "devices.json")
        try Data("[]".utf8).write(to: file)
        chmod(file.path, 0)
        let problem = try #require(await gateway(dir).deviceFileProblem)
        #expect(problem.contains("Pairing changes are not saved until it can be read."))
    }

    @Test func aHealthyOrMissingTableReportsNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await gateway(dir).deviceFileProblem == nil)
        try Data("[]".utf8).write(to: dir.appending(path: "devices.json"))
        #expect(await gateway(dir).deviceFileProblem == nil)
    }
}

@Suite(.serialized) @MainActor
struct AuditDeviceFileProblemLiveTests {
    /// The Devices panel learns about a damaged table from the network status, and the row goes away
    /// once a phone pairs again.
    @Test func theProblemIsPublishedAndClearsAfterPairing() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        // Paired once, so the restart below reopens a port that was really in use.
        _ = try await rig.pair(name: "Before", keys: InMemoryDeviceKeyStore())
        #expect(await rig.gateway.networkStatus().deviceFileProblem == nil)
        try Data("not json".utf8).write(to: rig.gatewayDir.appending(path: "devices.json"))
        try await rig.restartGateway()
        let status = await rig.gateway.networkStatus()
        #expect(status.deviceFileProblem?.contains("Pair your phones again.") == true)
        #expect(await waitFor { rig.mac.remoteNetwork?.deviceFileProblem != nil })
        // The rig's daemon still routes Mac commands to the gateway it started with, so pair through
        // the restarted gateway directly.
        let offer = try await rig.gateway.createPairingOffer()
        let payload = try #require(PairingPayload(qrString: offer.qrPayload))
        let session = try await PairingSession.start(payload, deviceName: "After", model: nil, keys: InMemoryDeviceKeyStore())
        #expect(await waitFor { rig.mac.pairingRequests.contains { $0.deviceName == "After" } })
        let request = try #require(rig.mac.pairingRequests.first { $0.deviceName == "After" })
        try await rig.gateway.confirmPairing(requestID: request.id, accept: true)
        _ = try await session.result()
        #expect(await rig.gateway.networkStatus().deviceFileProblem == nil)
        #expect(await waitFor { rig.mac.remoteNetwork != nil && rig.mac.remoteNetwork?.deviceFileProblem == nil })
    }
}

/// Proposals that wait on the owner (agent spawns above all) reach the phone as pushes.
@Suite struct ProposalPushTests {
    private func notifier() throws -> (PushNotifier, Sent, Data, URL) {
        let dir = try tempDir()
        try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
            .write(to: dir.appending(path: "apns.json"))
        try P256.Signing.PrivateKey().pemRepresentation.write(to: dir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)
        let pushKey = Data(repeating: 5, count: 32)
        var d = StoredDevice(id: "d1", name: "Phone", publicKey: Data([1]), pairedAt: .now, pushKey: pushKey)
        d.pushToken = "aabb"
        let device = d
        let sent = Sent()
        let n = PushNotifier(directory: dir, send: { r in await sent.add(r); return (200, Data()) }, log: { _ in },
                             devices: { [device] }, invalidToken: { _ in })
        return (n, sent, pushKey, dir)
    }

    private func json(_ r: URLRequest) -> [String: Any]? {
        r.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    @Test func aSpawnProposalPushesOnceWithOneTapApproveAndIsTakenBack() async throws {
        let (n, sent, key, dir) = try notifier()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = Project(id: "p", name: "Kernel", kind: .other, rootPath: "/tmp/k")
        let coordinator = Session(id: "c", projectID: "p", harnessID: "claude", title: "Coordinator", cwd: "/tmp/k")
        let old = Proposal(projectID: "p", kind: .idea, title: "Start old", spawn: [SpawnRequest(harnessID: "claude", title: "old", prompt: "x")])
        await n.handle(.snapshot(FullState(projects: [project], sessions: [coordinator], proposals: [old])))
        #expect(await sent.requests.isEmpty)   // already open before: not news

        let p = Proposal(projectID: "p", sessionID: "c", kind: .idea, title: "Start ui", body: "Build the settings screen.\nMore.",
                         spawn: [SpawnRequest(harnessID: "claude", title: "ui", prompt: "Build the settings screen.")])
        await n.handle(.proposalUpserted(p))
        await n.handle(.proposalUpserted(p))   // the same open proposal again: no second push
        let first = try #require(await sent.requests.first)
        #expect(await sent.requests.count == 1)
        #expect(first.value(forHTTPHeaderField: "apns-collapse-id") == p.id)
        let firstBody = try #require(json(first))
        let c = try #require(RemotePush.open(firstBody, pushKey: key))
        #expect(c.category == PushContent.proposalCategory)
        #expect(c.proposalID == p.id && c.risk == .low && c.attentionID == nil)
        #expect(c.title == "Kernel: start ui?")
        #expect(c.body == "Coordinator asks: Start ui\nBuild the settings screen.")

        var done = p
        done.state = .approved
        await n.handle(.proposalUpserted(done))
        let last = await sent.requests.last
        #expect(last.flatMap(json)?["r"] as? String == p.id)
        #expect(await sent.requests.count == 2)
        await n.handle(.proposalRemoved(id: p.id))   // already taken back
        #expect(await sent.requests.count == 2)
        await n.handle(.proposalRemoved(id: old.id))  // known from the snapshot: taken back too
        let latest = await sent.requests.last
        #expect(latest.flatMap(json)?["r"] as? String == old.id)
    }

    @Test func aRequestSaysWhatWhyAndTheCommandAndAlertsOnce() async throws {
        var a = permission([AttentionOption(id: "y", label: "Allow", keystrokes: "", role: .allow)])
        a.request = AttentionRequest(tool: "Bash", command: "rm -rf build")
        a.request?.summary = "Delete the old build folder"
        a.request?.reason = "Its products are stale."
        let c = try await pushContent(for: a)
        #expect(c.body == "Delete the old build folder\nIts products are stale.\nrm -rf build")

        // No description: the usual title, then why, then the command. A long command stays within APNs' 4 KB.
        var b = a
        b.request?.summary = nil
        #expect(PushNotifier.attentionBody(b) == "Allow Bash?\nIts products are stale.\nrm -rf build")
        b.request?.command = String(repeating: "é界", count: 2000)
        #expect(PushNotifier.attentionBody(b).utf8.count < 1700)

        let (n, sent, _, dir) = try notifier()
        defer { try? FileManager.default.removeItem(at: dir) }
        await n.handle(.attentionRaised(a))
        await n.handle(.attentionRaised(a))
        a.version = 2
        await n.handle(.attentionRaised(a))
        let levels = await sent.requests.map { (json($0)?["aps"] as? [String: Any])?["interruption-level"] as? String }
        #expect(levels == ["time-sensitive", "passive"])
    }

    @Test func noticesDontPushAndShippingOpensTheApp() async throws {
        let (n, sent, key, dir) = try notifier()
        defer { try? FileManager.default.removeItem(at: dir) }
        await n.handle(.proposalUpserted(Proposal(projectID: "p", kind: .notice, title: "Heads up")))
        #expect(await sent.requests.isEmpty)
        await n.handle(.proposalUpserted(Proposal(projectID: "p", kind: .ship, title: "Ship the fix")))
        let ship = await sent.requests.first
        let body = try #require(ship.flatMap(json))
        let c = try #require(RemotePush.open(body, pushKey: key))
        #expect(c.category == PushContent.proposalOpenCategory && c.risk == .high)
    }

    @Test func olderPhonesStillDecodeTheContent() throws {
        // An older phone's PushContent has no proposalID; the new field is optional, the old shape decodes.
        let old = #"{"title":"t","body":"b","category":"DONE","options":[],"acceptsText":false}"#
        let c = try JSONDecoder().decode(PushContent.self, from: Data(old.utf8))
        #expect(c.proposalID == nil)
    }
}
