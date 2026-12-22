import Testing
import Foundation
import CryptoKit
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit
import JoinerDaemonKit
@testable import JoinerGateway

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "jcaudit\(UInt32.random(in: 0..<10_000_000))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: Pure pieces

@Suite struct AuditGatewayUnitTests {
    @Test func resumeWithMaxSequenceDoesNotTrap() {
        let max = RemoteResume(runID: "r", seq: .max)
        #expect(!EventHub.canResume(max, runID: "r", floor: 1, next: 10))
        #expect(!EventHub.canResume(max, runID: "r", floor: .max, next: .max))
        #expect(EventHub.canResume(RemoteResume(runID: "r", seq: 0), runID: "r", floor: 1, next: 5))
        #expect(EventHub.canResume(RemoteResume(runID: "r", seq: 4), runID: "r", floor: 5, next: 9))
        #expect(!EventHub.canResume(RemoteResume(runID: "r", seq: 3), runID: "r", floor: 5, next: 9))
        #expect(!EventHub.canResume(RemoteResume(runID: "other", seq: 4), runID: "r", floor: 5, next: 9))
    }

    @Test func snapshotBecomesTheRingFloor() {
        var r = ReplayRing(capacity: 100)
        for i in 1...5 { r.record(seq: UInt64(i), data: Data("e\(i)".utf8), isSystem: false) }
        r.record(seq: 6, data: Data("snap".utf8), isSystem: false, isSnapshot: true)
        r.record(seq: 7, data: Data("e7".utf8), isSystem: false)
        #expect(r.count == 2)
        #expect(r.floor(next: 8) == 6)
        #expect(r.frames(after: 5).map { String(decoding: $0, as: UTF8.self) } == ["snap", "e7"])
    }

    @Test func ringIsCappedByBytesButKeepsTheNewest() {
        var r = ReplayRing(capacity: 1000, maxBytes: 100)
        for i in 1...10 { r.record(seq: UInt64(i), data: Data(repeating: 1, count: 30), isSystem: false) }
        #expect(r.bytes <= 100)
        #expect(r.count == 3)
        #expect(r.floor(next: 11) == 8)
        r.record(seq: 11, data: Data(repeating: 1, count: 500), isSystem: false)
        #expect(r.count == 1)
        #expect(r.floor(next: 12) == 11)
    }

    @Test func phoneMayRevokeOnlyItself() {
        #expect(AllowList.evaluate(.revokeDevice(id: "me"), readOnly: false, deviceID: "me") == .revokeSelf)
        #expect(AllowList.evaluate(.revokeDevice(id: "me"), readOnly: true, deviceID: "me") == .revokeSelf)
        #expect(AllowList.evaluate(.revokeDevice(id: "other"), readOnly: false, deviceID: "me") != .revokeSelf)
        #expect(AllowList.evaluate(.revokeDevice(id: nil), readOnly: false, deviceID: "me") != .revokeSelf)
        #expect(AllowList.evaluate(.revokeDevice(id: "me"), readOnly: false) != .revokeSelf)
        if case .refuse = AllowList.evaluate(.revokeDevice(id: nil), readOnly: false, deviceID: "me") {} else { Issue.record("nil not refused") }
    }

    @Test func insertionOrderExpiresOldestFirst() {
        var o = InsertionOrder()
        let t = Date()
        for i in 0..<10 { o.add("k\(i)", at: t.addingTimeInterval(Double(i))) }
        var dropped: [String] = []
        o.expire(before: t.addingTimeInterval(3)) { dropped.append($0) }
        #expect(dropped == ["k0", "k1", "k2"])
        o.expire(before: .distantPast, limit: 5) { dropped.append($0) }
        #expect(dropped.count == 5 && o.count == 5)
    }
}

// MARK: Key and device files

@Suite struct AuditStoreFileTests {
    @Test func unreadableDeviceTableIsNeverSavedOver() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "devices.json")
        let original = Data("[{\"secret\":1}]".utf8)
        try original.write(to: file)
        chmod(file.path, 0)
        defer { chmod(file.path, 0o600) }
        var store = DeviceStore(directory: dir)
        #expect(store.loadError != nil)
        #expect(store.devices.isEmpty)
        #expect(throws: DeviceStoreError.self) { try store.save() }
        chmod(file.path, 0o600)
        #expect(try Data(contentsOf: file) == original)
        // Once it can be read again, it loads.
        let readable = store.reloadIfUnreadable()
        #expect(readable)
    }

    @Test func damagedDeviceTableIsCopiedAsideAndGoodRowsKept() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var good = DeviceStore(directory: dir)
        good.upsert(StoredDevice(id: "a", name: "A", publicKey: Data([1]), pairedAt: Date(timeIntervalSince1970: 0), pushKey: Data([2])))
        try good.save()
        let file = dir.appending(path: "devices.json")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "]", with: ", {\"id\": 5}]", options: .backwards, range: text.range(of: "]", options: .backwards))
        try text.write(to: file, atomically: true, encoding: .utf8)
        let store = DeviceStore(directory: dir)
        #expect(store.loadError == nil)
        #expect(store.devices.map(\.id) == ["a"])
        let copy = try #require(store.setAside)
        #expect(try String(contentsOf: copy, encoding: .utf8) == text)

        try Data("not json".utf8).write(to: file)
        let broken = DeviceStore(directory: dir)
        #expect(broken.devices.isEmpty && broken.setAside != nil)
    }

    @Test func missingDeviceTableIsEmpty() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeviceStore(directory: dir)
        #expect(store.loadError == nil && store.devices.isEmpty && store.setAside == nil)
    }

    @Test func macKeyIsMadeOnlyWhenMissing() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "mac-static.key")
        let ks = FileDeviceKeyStore(url: url)
        let k1 = try ks.loadOrCreateDeviceKey()
        #expect(try ks.loadOrCreateDeviceKey().rawRepresentation == k1.rawRepresentation)
        // Unreadable: throws, file untouched.
        chmod(url.path, 0)
        #expect(throws: (any Error).self) { _ = try ks.loadOrCreateDeviceKey() }
        chmod(url.path, 0o600)
        #expect(try Data(contentsOf: url) == k1.rawRepresentation)
        // Not a key: throws, file untouched.
        try Data([1, 2, 3]).write(to: url)
        #expect(throws: (any Error).self) { _ = try ks.loadOrCreateDeviceKey() }
        #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
    }
}

// MARK: Push

private actor Statuses {
    var queue: [Int]
    var requests: [URLRequest] = []
    init(_ q: [Int]) { queue = q }
    func next(_ r: URLRequest) -> Int {
        requests.append(r)
        return queue.isEmpty ? 200 : queue.removeFirst()
    }
}

@Suite struct AuditPushTests {
    let pushKey = Data(repeating: 7, count: 32)

    private func notifier(_ statuses: Statuses) throws -> PushNotifier {
        let dir = try tempDir()
        try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
            .write(to: dir.appending(path: "apns.json"))
        try P256.Signing.PrivateKey().pemRepresentation.write(to: dir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)
        var d = StoredDevice(id: "d1", name: "Phone", publicKey: Data([1]), pairedAt: .now, pushKey: pushKey)
        d.pushToken = "aabb"
        let device = d
        return PushNotifier(directory: dir, send: { r in (await statuses.next(r), Data()) }, log: { _ in },
                            devices: { [device] }, invalidToken: { _ in })
    }

    private func permission(_ options: [AttentionOption]) -> Attention {
        Attention(sessionID: "s", kind: .permission, title: "Allow Bash?", detail: "ls", options: options)
    }

    private func sealed(_ r: URLRequest?) throws -> PushContent {
        let body = try #require(r?.httpBody)
        let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try #require(RemotePush.open(obj, pushKey: pushKey))
    }

    @Test func allowAndDenyComeFromTheAttentionRoles() async throws {
        let s = Statuses([])
        let n = try notifier(s)
        let a = permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true, role: .allow),
                            AttentionOption(id: "2", label: "Yes, don't ask again", keystrokes: "2", role: .allowAlways),
                            AttentionOption(id: "3", label: "No", keystrokes: "3", role: .deny)])
        await n.handle(.attentionRaised(a))
        let c = try sealed(await s.requests.first)
        #expect(c.allowOptionID == "1")
        #expect(c.denyOptionID == "3")
    }

    @Test func unclearDenySendsNoDenyOption() async throws {
        let s = Statuses([])
        let n = try notifier(s)
        let a = permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true),
                            AttentionOption(id: "2", label: "Yes, don't ask again", keystrokes: "2")])
        await n.handle(.attentionRaised(a))
        let c = try sealed(await s.requests.first)
        #expect(c.allowOptionID == "1")
        #expect(c.denyOptionID == nil)
    }

    @Test func serverErrorIsRetried() async throws {
        let s = Statuses([503, 200])
        let n = try notifier(s)
        await n.handle(.attentionRaised(permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true)])))
        #expect(await s.requests.count == 2)
    }

    @Test func retriesStopAfterTwo() async throws {
        let s = Statuses([500, 500, 500, 500])
        let n = try notifier(s)
        await n.handle(.attentionRaised(permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true)])))
        #expect(await s.requests.count == 3)
    }

    @Test func forbiddenRetriesOnceAtOnceWithANewToken() async throws {
        let s = Statuses([403, 200])
        let n = try notifier(s)
        await n.handle(.attentionRaised(permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true)])))
        #expect(await s.requests.count == 2)
        let s2 = Statuses([403, 403, 200])
        let n2 = try notifier(s2)
        await n2.handle(.attentionRaised(permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true)])))
        #expect(await s2.requests.count == 2)
    }

    @Test func badRequestIsNotRetried() async throws {
        let s = Statuses([400])
        let n = try notifier(s)
        await n.handle(.attentionRaised(permission([AttentionOption(id: "1", label: "Yes", keystrokes: "1", isPrimary: true)])))
        #expect(await s.requests.count == 1)
    }
}

// MARK: Through a real gateway

@Suite(.serialized) @MainActor
struct AuditGatewayLinkTests {
    /// Connects a raw secure channel as the paired phone and returns it after the welcome.
    private func raw(_ rig: Rig, _ paired: PairedMac, _ keys: DeviceKeyStore, resume: RemoteResume? = nil) async throws -> (SecureChannel, RemoteWelcome) {
        let conn = try await NetConnection.connect(host: "127.0.0.1", port: await rig.gateway.listeningPort)
        let ch = try await SecureChannel.connect(conn, mode: .normal, staticKey: try keys.loadOrCreateDeviceKey(), macPublicKey: paired.macPublicKey)
        try await ch.send(.message(.hello(RemoteHello(appVersion: "test", resume: resume))))
        guard case .message(.welcome(let w)) = try await ch.receiveFrame() else { throw RemoteError.badFrame }
        return (ch, w)
    }

    @Test func helloWithMaxResumeSequenceGetsASnapshot() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let (first, w) = try await raw(rig, paired, keys)
        first.close()
        let (second, w2) = try await raw(rig, paired, keys, resume: RemoteResume(runID: w.runID, seq: .max))
        #expect(!w2.resumed)
        second.close()
    }

    /// A phone back from sleep delivers the dials it gave up on first; they mustn't shut out the live one.
    @Test func abandonedDialsDontBlockTheNextOne() async throws {
        let rig = try await Rig { $0.preAuthTimeout = .seconds(60) }
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        var stale: [NetConnection] = []
        for _ in 0..<6 { stale.append(try await NetConnection.connect(host: "127.0.0.1", port: await rig.gateway.listeningPort)) }
        try await Task.sleep(for: .milliseconds(200))
        let (ch, _) = try await raw(rig, paired, keys)
        ch.close()
        for s in stale { s.cancel() }
    }

    /// Only a phone that asked gets deflated frames, and they hold the same snapshot.
    @Test func snapshotIsPackedOnlyForPhonesThatAsk() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        for i in 0..<40 {
            _ = try await rig.mac.request(.upsertProject(Project(name: "Project \(i)", kind: .other, rootPath: "/tmp/p\(i)")))
        }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        for accepts in [nil, [RemoteHello.deflate]] {
            let conn = try await NetConnection.connect(host: "127.0.0.1", port: await rig.gateway.listeningPort)
            let ch = try await SecureChannel.connect(conn, mode: .normal, staticKey: try keys.loadOrCreateDeviceKey(), macPublicKey: paired.macPublicKey)
            defer { ch.close() }
            try await ch.send(.message(.hello(RemoteHello(appVersion: "1.4.0", accepts: accepts))))
            var found = false
            while !found {
                let data = try await ch.receive()
                guard case .message(.event(_, .snapshot(let s))) = try RemoteFrame.decode(try RemoteFrame.unpacked(data)) else { continue }
                #expect(data.first == (accepts == nil ? RemoteFrame.jsonType : RemoteFrame.packedType))
                #expect(s.projects.count == 41)
                found = true
            }
        }
    }

    @Test func undecodableCommandIsAnsweredAndTheLinkSurvives() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let (ch, _) = try await raw(rig, paired, keys)
        defer { ch.close() }
        let future = Data([RemoteFrame.jsonType]) + Data(#"{"command":{"_0":{"requestID":"fut","command":{"teleport":{}}}}}"#.utf8)
        try await ch.send(future)
        try await ch.send(.message(.ping(id: 77)))
        var sawReply = false, sawPong = false
        while !(sawReply && sawPong) {
            switch try await ch.receiveFrame() {
            case .message(.event(_, .reply(let rid, let ok, _, _))) where rid == "fut": #expect(!ok); sawReply = true
            case .message(.pong(77)): sawPong = true
            default: break
            }
        }
    }

    @Test func revokedDeviceIsToldItIsNotPaired() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        // A second device keeps the listener up after the first is revoked.
        _ = try await rig.pair(name: "Other", keys: InMemoryDeviceKeyStore())
        #expect(await waitFor { rig.mac.pairingRequests.isEmpty })
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        #expect(await waitFor { rig.mac.devices.count == 2 })
        let id = try #require(rig.mac.devices.first { $0.name == "Test iPhone" }?.id)
        // The save fails (folder read-only), but the device is still refused at once.
        chmod(rig.gatewayDir.path, 0o500)
        await #expect(throws: GatewayError.self) { try await rig.gateway.revokeDevices(id) }
        chmod(rig.gatewayDir.path, 0o700)
        let (t, _) = rig.connect(paired, keys: keys)
        #expect(await waitFor { t.likelyRevoked })
    }

    @Test func readOnlyAppliesToAnOpenLinkAndTheDeviceCanStillUnpairItself() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let id = try #require(rig.mac.devices.first?.id)
        _ = try await phone.request(.renameSession(id: sid, title: "Before"))
        _ = try await rig.mac.request(.setDeviceReadOnly(id: id, readOnly: true))
        #expect(await waitFor { rig.mac.devices.first?.readOnly == true })
        await #expect(throws: ClientStore.RequestError.self) {
            _ = try await phone.request(.renameSession(id: sid, title: "nope"))
        }
        // Reads still pass.
        // Reads still pass the gateway. (This test daemon has no workspace, so it may answer with
        // its own error; it must not be the gateway's read-only refusal.)
        do { _ = try await phone.request(.listChanges(sessionID: sid)) } catch let e as ClientStore.RequestError {
            #expect(!"\(e)".contains("read-only"))
        }
        // Persisted.
        let text = try String(contentsOf: rig.gatewayDir.appending(path: "devices.json"), encoding: .utf8)
        #expect(text.contains("\"readOnly\" : true"))
        // Others can't be revoked from the phone, itself can.
        await #expect(throws: ClientStore.RequestError.self) { _ = try await phone.request(.revokeDevice(id: nil)) }
        _ = try await phone.request(.revokeDevice(id: id))
        #expect(await waitFor { rig.mac.devices.isEmpty })
    }

    @Test func fifthAttachIsRefusedWithAReason() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        var sids: [String] = []
        for _ in 0..<5 { sids.append(try await rig.newSession()) }
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let failures = Collector<RemoteAttachFailure>()
        let watch = Task { for await f in transport.attachFailures() { await failures.add(f) } }
        defer { watch.cancel() }
        var tasks: [Task<Void, Never>] = []
        for sid in sids {
            tasks.append(Task { for await _ in transport.attach(sessionID: sid) {} })
            try await Task.sleep(for: .milliseconds(100))
        }
        defer { tasks.forEach { $0.cancel() } }
        #expect(await waitFor { await failures.items.contains { $0.reason == "limit" } })
    }

    @Test func failedPairingAttemptsDontCloseTheOffer() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        let good = try #require(PairingPayload(qrString: offer.qrPayload))
        let bad = PairingPayload(macName: good.macName, macPublicKey: good.macPublicKey, hosts: good.hosts, port: good.port,
                                 secret: Data(repeating: 1, count: 32), expiresAt: good.expiresAt)
        await #expect(throws: (any Error).self) {
            _ = try await PairingSession.start(bad, deviceName: "Evil", model: nil, keys: InMemoryDeviceKeyStore())
        }
        try await Task.sleep(for: .milliseconds(300))
        // The same offer still pairs the real phone.
        let session = try await PairingSession.start(good, deviceName: "Real", model: nil, keys: InMemoryDeviceKeyStore())
        #expect(await waitFor { !rig.mac.pairingRequests.isEmpty })
        let request = try #require(rig.mac.pairingRequests.first)
        _ = try await rig.mac.request(.confirmPairing(requestID: request.id, accept: true))
        _ = try await session.result()
        #expect(await waitFor { rig.mac.devices.count == 1 })
    }
}
