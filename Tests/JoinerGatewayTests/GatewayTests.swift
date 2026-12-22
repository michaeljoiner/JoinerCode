import Testing
import Foundation
import CryptoKit
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit
import JoinerDaemonKit
@testable import JoinerGateway

@Suite(.serialized) @MainActor
struct GatewayTests {
    @Test func pairsAndSyncsState() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        #expect(paired.name == "Test Mac")
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected && phone.sessions.contains { $0.id == sid } })
        #expect(phone.projects.count == 1)
        // Device table reaches the Mac app, with the phone online.
        #expect(await waitFor { rig.mac.devices.first?.online == true })
        #expect(rig.mac.devices.first?.name == "Test iPhone")
        // The device file is private and holds no private keys.
        let file = rig.gatewayDir.appending(path: "devices.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        // Phones never see device or pairing events.
        #expect(phone.devices.isEmpty && phone.pairingRequests.isEmpty)
    }

    @Test func wrongPSKIsRejectedAndOnlyThatSourceBacksOff() async throws {
        let rig = try await Rig { $0.pairingSourceBackoff = 1.5 }
        defer { Task { await rig.shutdown() } }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        let good = try #require(PairingPayload(qrString: offer.qrPayload))
        let bad = PairingPayload(macName: good.macName, macPublicKey: good.macPublicKey, hosts: good.hosts, port: good.port,
                                 secret: Data(repeating: 1, count: 32), expiresAt: good.expiresAt)
        // A wrong key is rejected every time and never reaches the owner.
        for _ in 0..<3 {
            await #expect(throws: (any Error).self) {
                _ = try await PairingSession.start(bad, deviceName: "Evil", model: nil, keys: InMemoryDeviceKeyStore())
            }
        }
        #expect(rig.mac.pairingRequests.isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        // That address now waits, even with the real secret.
        await #expect(throws: (any Error).self) {
            _ = try await PairingSession.start(good, deviceName: "Too soon", model: nil, keys: InMemoryDeviceKeyStore())
        }
        #expect(rig.mac.pairingRequests.isEmpty)
        // No global lock: after the backoff the same, still open offer pairs.
        try await Task.sleep(for: .seconds(1.6))
        let session = try await PairingSession.start(good, deviceName: "Real", model: nil, keys: InMemoryDeviceKeyStore())
        #expect(await waitFor { !rig.mac.pairingRequests.isEmpty })
        let request = try #require(rig.mac.pairingRequests.first)
        _ = try await rig.mac.request(.confirmPairing(requestID: request.id, accept: true))
        _ = try await session.result()
        #expect(await waitFor { rig.mac.devices.count == 1 })
    }

    @Test func expiredAndReusedOffersAreRejected() async throws {
        let rig = try await Rig { $0.offerLifetime = 0.6 }
        defer { Task { await rig.shutdown() } }
        // Expired: the phone-side check would stop it first, so push the stated expiry out.
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        let real = try #require(PairingPayload(qrString: offer.qrPayload))
        let stretched = PairingPayload(macName: real.macName, macPublicKey: real.macPublicKey, hosts: real.hosts, port: real.port,
                                       secret: real.secret, expiresAt: Date().addingTimeInterval(600))
        try await Task.sleep(for: .milliseconds(800))
        await #expect(throws: (any Error).self) {
            _ = try await PairingSession.start(stretched, deviceName: "Slow", model: nil, keys: InMemoryDeviceKeyStore())
        }
        // A payload that is already expired never leaves the phone.
        await #expect(throws: RemoteError.self) {
            _ = try await PairingSession.start(real, deviceName: "Slow", model: nil, keys: InMemoryDeviceKeyStore())
        }
    }

    @Test func offerIsSingleUse() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        // Single use: a second phone with the same QR fails after the first completes.
        let offer2 = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        let payload2 = try #require(PairingPayload(qrString: offer2.qrPayload))
        let first = try await PairingSession.start(payload2, deviceName: "First", model: nil, keys: InMemoryDeviceKeyStore())
        #expect(await waitFor { !rig.mac.pairingRequests.isEmpty })
        await #expect(throws: (any Error).self) {
            _ = try await PairingSession.start(payload2, deviceName: "Second", model: nil, keys: InMemoryDeviceKeyStore())
        }
        let request = try #require(rig.mac.pairingRequests.first)
        _ = try await rig.mac.request(.confirmPairing(requestID: request.id, accept: true))
        _ = try await first.result()
        await #expect(throws: (any Error).self) {
            _ = try await PairingSession.start(payload2, deviceName: "Third", model: nil, keys: InMemoryDeviceKeyStore())
        }
        #expect(rig.mac.devices.count == 1)
    }

    @Test func declinedPairingTellsThePhone() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        let session = try await PairingSession.start(try #require(PairingPayload(qrString: offer.qrPayload)), deviceName: "P", model: nil,
                                                     keys: InMemoryDeviceKeyStore())
        #expect(await waitFor { !rig.mac.pairingRequests.isEmpty })
        let request = try #require(rig.mac.pairingRequests.first)
        _ = try await rig.mac.request(.confirmPairing(requestID: request.id, accept: false))
        await #expect(throws: RemoteError.self) { _ = try await session.result() }
        #expect(rig.mac.devices.isEmpty)
        #expect(await waitFor { rig.mac.pairingRequests.isEmpty })
    }

    @Test func revokedDeviceIsDroppedAndRejected() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let id = try #require(rig.mac.devices.first?.id)
        _ = try await rig.mac.request(.revokeDevice(id: id))
        #expect(await waitFor { !phone.connected })
        #expect(await waitFor { rig.mac.devices.isEmpty })
        // It stays out: new connections are refused before any command is parsed.
        let (_, again) = rig.connect(paired, keys: keys)
        try await Task.sleep(for: .seconds(1.5))
        #expect(!again.connected)
    }

    @Test func allowListRefusesAccountEdits() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected && !phone.projects.isEmpty })
        await #expect(throws: ClientStore.RequestError.self) {
            _ = try await phone.request(.upsertAccount(Account(harnessID: "claude", label: "Evil", configDir: "/tmp/x")))
        }
        await #expect(throws: ClientStore.RequestError.self) {
            _ = try await phone.request(.revokeDevice(id: nil))
        }
        await #expect(throws: ClientStore.RequestError.self) {
            _ = try await phone.request(.callTool(sessionID: nil, name: "sim_boot", argumentsJSON: "{}"))
        }
        #expect(rig.mac.accounts.allSatisfy { $0.label != "Evil" })
        // Allowed commands go through.
        let sid = try await rig.newSession()
        _ = try await phone.request(.renameSession(id: sid, title: "From phone"))
        #expect(await waitFor { rig.mac.session(sid)?.title == "From phone" })
    }

    @Test func readOnlyDeviceCannotAct() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        // Flip the stored flag the way a future Settings switch would, then reconnect.
        let file = rig.gatewayDir.appending(path: "devices.json")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"readOnly\" : false", with: "\"readOnly\" : true")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try await rig.restartGateway()
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let sid = try await rig.newSession()
        await #expect(throws: ClientStore.RequestError.self) {
            _ = try await phone.request(.renameSession(id: sid, title: "nope"))
        }
    }

    @Test func staleAnswerIsRejectedThroughTheProxy() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let a = Attention(sessionID: sid, kind: .permission, title: "Allow Bash?", detail: "swift test",
                          options: [AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true)])
        rig.daemon.apply(outcome: HookOutcome(newState: .needsInput, attention: a), to: sid)
        #expect(await waitFor { phone.attention.contains { $0.id == a.id } })
        // The daemon classified the risk and it reached the phone. Tests run project code an agent
        // can edit first, so `swift test` is high (audit F12).
        #expect(phone.attention.first?.risk == .high)
        do {
            _ = try await phone.request(.answer(attentionID: a.id, version: 99, optionID: "yes", text: nil))
            Issue.record("stale answer was accepted")
        } catch let e as ClientStore.RequestError {
            #expect(e.message.contains("stale"))
        }
        #expect(phone.attention.contains { $0.id == a.id })
        _ = try await phone.request(.answer(attentionID: a.id, version: 1, optionID: "yes", text: nil))
        #expect(await waitFor { phone.attention.isEmpty })
    }

    @Test func messageReservationsSurviveRestartAndExpire() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        var first = MessageReceipts(directory: dir)
        #expect(first.reserve("phone|1", now: now) == .forward)
        var next = MessageReceipts(directory: dir)
        #expect(next.reserve("phone|1", now: now) == .uncertain)
        #expect(next.reserve("tablet|1", now: now) == .forward)
        #expect(next.reserve("phone|1", now: now.addingTimeInterval(86_401)) == .forward)
        try Data("broken".utf8).write(to: dir.appending(path: "message-receipts.json"))
        var damaged = MessageReceipts(directory: dir)
        #expect(damaged.reserve("phone|2", now: now) == .unavailable)
    }

    @Test func messageReservationsEvictOldestAndReleaseUnsent() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        var receipts = MessageReceipts(directory: dir, capacity: 2)
        #expect(receipts.reserve("phone|1", now: now) == .forward)
        #expect(receipts.reserve("phone|2", now: now.addingTimeInterval(1)) == .forward)
        // Full: the oldest is forgotten rather than refusing the new message.
        #expect(receipts.reserve("phone|3", now: now.addingTimeInterval(2)) == .forward)
        #expect(receipts.reserve("phone|2", now: now.addingTimeInterval(3)) == .uncertain)
        #expect(receipts.reserve("phone|1", now: now.addingTimeInterval(3)) == .forward)
        // A send that never reached the daemon can be retried under the same ID.
        receipts.release("phone|3")
        var reopened = MessageReceipts(directory: dir, capacity: 2)
        #expect(reopened.reserve("phone|3", now: now.addingTimeInterval(4)) == .forward)
    }

    @Test func repeatedRequestIDIsNotRunTwice() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        try await transport.send(CommandEnvelope(requestID: "dup", command: .renameSession(id: sid, title: "First")))
        #expect(await waitFor { rig.mac.session(sid)?.title == "First" })
        try await transport.send(CommandEnvelope(requestID: "dup", command: .renameSession(id: sid, title: "Second")))
        try await Task.sleep(for: .milliseconds(400))
        #expect(rig.mac.session(sid)?.title == "First")
        // A new request id works.
        try await transport.send(CommandEnvelope(requestID: "other", command: .renameSession(id: sid, title: "Third")))
        #expect(await waitFor { rig.mac.session(sid)?.title == "Third" })
    }

    @Test func explicitRequestIDDistinguishesRetryFromDeliberateResend() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected && phone.sessions.contains { $0.id == sid } })

        // First send with an explicit requestID.
        _ = try await phone.request(.renameSession(id: sid, title: "First"), requestID: "req-same")
        #expect(await waitFor { rig.mac.session(sid)?.title == "First" })

        // Same-request retry reuses the requestID: gateway replays the cached outcome without re-running.
        _ = try await phone.request(.renameSession(id: sid, title: "ShouldNotOverwrite"), requestID: "req-same")
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.mac.session(sid)?.title == "First")

        // Deliberate resend omits requestID (mints a new id) and executes.
        _ = try await phone.request(.renameSession(id: sid, title: "Deliberate"))
        #expect(await waitFor { rig.mac.session(sid)?.title == "Deliberate" })

        // Ambiguous gateway receipt error is classified separately from definitive refusal.
        let ambiguous = ClientStore.RequestError(message: "This message may already have arrived. Check the terminal before sending again.")
        #expect(ReadableFeedMerge.deliveryReceiptUncertain(ambiguous))
        #expect(!ReadableFeedMerge.deliveryUncertain(ambiguous))
        let refused = ClientStore.RequestError(message: "The Mac couldn't record the request. Nothing was sent.")
        #expect(!ReadableFeedMerge.deliveryReceiptUncertain(refused))
    }

    @Test func reconnectReplaysMissedEventsWithoutASnapshot() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let transport = RemoteTransport(mac: paired, keys: keys)
        rig.transports.append(transport)
        let events = Collector<ServerEvent>()
        let states = Collector<Bool>()
        let t1 = Task { for await e in transport.events() { await events.add(e) } }
        let t2 = Task { for await s in transport.connectionStates() { await states.add(s) } }
        defer { t1.cancel(); t2.cancel() }
        func hasSnapshot(_ items: [ServerEvent]) -> Bool { items.contains { if case .snapshot = $0 { true } else { false } } }
        #expect(await waitFor { hasSnapshot(await events.items) })
        transport.stop()
        #expect(await waitFor { await states.items.last == false })
        // Changes while the phone is away.
        _ = try await rig.mac.request(.renameSession(id: sid, title: "While away"))
        #expect(await waitFor { rig.mac.session(sid)?.title == "While away" })
        let before = await events.items.count
        transport.start()
        #expect(await waitFor {
            await events.items.dropFirst(before).contains { if case .sessionUpserted(let s) = $0 { s.title == "While away" } else { false } }
        })
        #expect(!hasSnapshot(Array(await events.items.dropFirst(before))))
    }

    @Test func gapTooLargeFallsBackToASnapshot() async throws {
        let rig = try await Rig { $0.ringCapacity = 4 }
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let transport = RemoteTransport(mac: paired, keys: keys)
        rig.transports.append(transport)
        let events = Collector<ServerEvent>()
        let states = Collector<Bool>()
        let t1 = Task { for await e in transport.events() { await events.add(e) } }
        let t2 = Task { for await s in transport.connectionStates() { await states.add(s) } }
        defer { t1.cancel(); t2.cancel() }
        func snapshots(_ items: [ServerEvent]) -> Int { items.filter { if case .snapshot = $0 { true } else { false } }.count }
        #expect(await waitFor { snapshots(await events.items) >= 1 })
        try await Task.sleep(for: .milliseconds(300))
        let n0 = snapshots(await events.items)
        transport.stop()
        #expect(await waitFor { await states.items.last == false })
        for i in 0..<12 { _ = try await rig.mac.request(.renameSession(id: sid, title: "t\(i)")) }
        transport.start()
        #expect(await waitFor { snapshots(await events.items) > n0 })
    }

    @Test func terminalAttachStreamsOutput() async throws {
        let rig = try await Rig(script: "echo READY-MARKER; sleep 60")
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let collected = Collector<Data>()
        let task = Task { for await d in transport.attach(sessionID: sid) { await collected.add(d) } }
        defer { task.cancel() }
        #expect(await waitFor {
            let all = await collected.items.reduce(Data(), +)
            return String(decoding: all, as: UTF8.self).contains("READY-MARKER")
        })
    }

    @Test func pushSendsEncryptedPayloadsAndRemovals() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        // APNs configuration the Mac app would write.
        try FileManager.default.createDirectory(at: rig.gatewayDir, withIntermediateDirectories: true)
        let apnsKey = P256.Signing.PrivateKey()
        try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
            .write(to: rig.gatewayDir.appending(path: "apns.json"))
        try apnsKey.pemRepresentation.write(to: rig.gatewayDir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)

        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        try await transport.registerPush(token: Data(repeating: 0xAB, count: 32), environment: "development")
        #expect(await waitFor { rig.mac.devices.first?.pushEnabled == true })

        let a = Attention(sessionID: sid, kind: .permission, title: "Allow Bash?", detail: "swift test",
                          options: [AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true),
                                    AttentionOption(id: "no", label: "No", keystrokes: "\u{1b}")])
        rig.daemon.apply(outcome: HookOutcome(newState: .needsInput, attention: a), to: sid)
        #expect(await waitFor { rig.sent.withLock { !$0.isEmpty } })
        let req = try #require(rig.sent.withLock { $0.first })
        #expect(req.url?.host == "api.sandbox.push.apple.com")
        #expect(req.url?.path == "/3/device/" + String(repeating: "ab", count: 32))
        #expect(req.value(forHTTPHeaderField: "apns-topic") == "com.example.app")
        #expect(req.value(forHTTPHeaderField: "apns-push-type") == "alert")
        #expect(req.value(forHTTPHeaderField: "apns-collapse-id") == a.id)
        // The JWT verifies against the key in AuthKey.p8.
        let auth = try #require(req.value(forHTTPHeaderField: "authorization"))
        let jwt = auth.dropFirst("bearer ".count).split(separator: ".").map(String.init)
        #expect(jwt.count == 3)
        let sig = try #require(Data(base64URL: jwt[2]))
        #expect(apnsKey.publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: sig), for: Data((jwt[0] + "." + jwt[1]).utf8)))
        // The body has a generic alert and an encrypted blob only this phone can open.
        let body = try jsonObject(req.httpBody)
        let aps = try #require(body["aps"] as? [String: Any])
        #expect(aps["mutable-content"] as? Int == 1)
        #expect(aps["interruption-level"] as? String == "time-sensitive")
        #expect((aps["alert"] as? [String: String])?["body"] == "An agent needs you")
        let content = try #require(RemotePush.open(body, pushKey: paired.pushKey))
        #expect(content.category == "ATTENTION_PERMISSION")
        #expect(content.attentionID == a.id && content.attentionVersion == 1)
        #expect(content.body == "swift test" && content.risk == .high)
        #expect(content.options.map(\.id) == ["yes", "no"])
        // High risk still carries the Allow and Deny ids; the phone decides how much confirmation an
        // Allow needs from `risk`.
        #expect(content.allowOptionID == "yes" && content.denyOptionID == "no")
        #expect(content.title == "Proj needs you")
        #expect(RemotePush.open(body, pushKey: Data(repeating: 7, count: 32)) == nil)
        #expect(!String(decoding: req.httpBody ?? Data(), as: UTF8.self).contains("swift test"))

        // Resolving it sends a silent removal.
        _ = try await phone.request(.answer(attentionID: a.id, version: 1, optionID: "yes", text: nil))
        #expect(await waitFor { rig.sent.withLock { $0.count >= 2 } })
        let removal = try #require(rig.sent.withLock { $0.dropFirst().first })
        #expect(removal.value(forHTTPHeaderField: "apns-push-type") == "background")
        let rbody = try jsonObject(removal.httpBody)
        #expect(RemotePush.resolvedAttentionID(rbody) == a.id)
    }

    @Test func missingAPNsConfigSkipsPushQuietly() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        try await transport.registerPush(token: Data(repeating: 1, count: 32), environment: "development")
        #expect(await waitFor { rig.mac.devices.first?.pushEnabled == true })
        let a = Attention(sessionID: sid, kind: .permission, title: "Allow Bash?", detail: "ls")
        rig.daemon.apply(outcome: HookOutcome(newState: .needsInput, attention: a), to: sid)
        #expect(await waitFor { phone.attention.contains { $0.id == a.id } })
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.sent.withLock { $0.isEmpty })
    }

    /// A phone turning notifications off for one computer sends an empty token: the computer forgets
    /// that device's token and sends it nothing more. A real token turns it back on.
    @Test func emptyPushTokenForgetsTheDeviceToken() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        try await transport.registerPush(token: Data(repeating: 0xCD, count: 32), environment: "production")
        #expect(await waitFor { rig.mac.devices.first?.pushEnabled == true })
        try await transport.registerPush(token: Data(), environment: "production")
        #expect(await waitFor { rig.mac.devices.first?.pushEnabled == false })
        // Still paired and connected: only the token went.
        #expect(rig.mac.devices.count == 1)
        try await transport.registerPush(token: Data(repeating: 0xCD, count: 32), environment: "production")
        #expect(await waitFor { rig.mac.devices.first?.pushEnabled == true })
    }
}

@Suite struct GatewayUnitTests {
    @Test func allowListTable() {
        func v(_ c: Command, ro: Bool = false) -> AllowList.Verdict { AllowList.evaluate(c, readOnly: ro) }
        #expect(v(.answer(attentionID: "a", version: 1, optionID: "x", text: nil)) == .forward)
        #expect(v(.message(sessionID: "s", text: "hi")) == .forward)
        #expect(v(.newSession(NewSessionRequest(projectID: "p", harnessID: "claude"))) == .forward)
        #expect(v(.resolveProposal(id: "p", approve: true)) == .forward)
        #expect(v(.sessionAction(sessionID: "s", action: .compact)) == .forward)
        #expect(v(.sessionAction(sessionID: "s", action: .fork)) == .forward)
        #expect(v(.sessionAction(sessionID: "s", action: .handOff)) == .forward)
        #expect(v(.sessionAction(sessionID: "s", action: .clear)) != .forward)
        #expect(v(.listChanges(sessionID: "s"), ro: true) == .forward)
        #expect(v(.readableTurns(sessionID: "s", after: nil), ro: true) == .forward)
        #expect(v(.readableTurns(sessionID: "s", after: "t1")) == .forward)
        #expect(v(.answer(attentionID: "a", version: 1, optionID: "x", text: nil), ro: true) != .forward)
        #expect(v(.upsertAccount(Account(harnessID: "claude", label: "x"))) != .forward)
        #expect(v(.removeProject(id: "p")) != .forward)
        #expect(v(.callTool(sessionID: nil, name: "x", argumentsJSON: "{}")) != .forward)
        // The only file a phone may write; the daemon checks the name and refuses commands, agents and skills.
        #expect(v(.writeInstructionFile(projectID: "p", path: "a", content: "b")) == .forward)
        #expect(v(.writeInstructionFile(projectID: "p", path: "a", content: "b"), ro: true) != .forward)
        #expect(v(.setAdmissionPolicy(.default)) != .forward)
        #expect(v(.sendInput(sessionID: "s", text: "x")) == .forward)
        #expect(v(.sendInput(sessionID: "s", text: "x"), ro: true) != .forward)
        #expect(v(.prAction(sessionID: "s", action: .merge)) != .forward)
        #expect(v(.createPairingOffer) != .forward)
        #expect(v(.revokeDevice(id: nil)) != .forward)
        #expect(v(.remoteNetworkStatus) != .forward)
        #expect(v(.hello(ClientHello(client: .ios, clientVersion: "1"))) == .local)
    }

    @Test func eventsFilteredAndSanitized() {
        #expect(AllowList.hidden(.toolRequest(requestID: "r", sessionID: nil, name: "n", argumentsJSON: "{}")))
        #expect(AllowList.hidden(.devices([])))
        #expect(AllowList.hidden(.remoteSims([])))
        #expect(AllowList.hidden(.remoteNetwork(RemoteNetworkStatus(state: .running))))
        #expect(AllowList.hidden(.pairingResolved(id: "x")))
        #expect(!AllowList.hidden(.attentionResolved(id: "a", by: .ios)))
        #expect(!AllowList.hidden(.turnsChanged(sessionID: "s")))
        guard case .accountUpserted(let a) = AllowList.sanitize(.accountUpserted(Account(harnessID: "claude", label: "L", configDir: "/Users/x/.claude-a"))) else {
            Issue.record("wrong event"); return
        }
        #expect(a.configDir == nil)
    }

    @Test func snapshotsLeaveOutWhatPhonesDontShow() {
        func task(_ id: String, _ status: TaskStatus) -> BoardTask {
            BoardTask(id: id, projectID: "p", number: 1, title: id, body: "long", status: status, note: "report", handoff: "long")
        }
        var s = Session(projectID: "p", harnessID: "claude", accountID: "a", title: "T", cwd: "/tmp")
        s.taskID = "used"
        var closed = Proposal(projectID: "p", sessionID: "s", kind: .notice, title: "old", body: "")
        closed.state = .approved
        let open = Proposal(projectID: "p", sessionID: "s", kind: .notice, title: "new", body: "")
        let full = FullState(sessions: [s], tasks: [task("used", .done), task("old", .done), task("todo", .pending)], proposals: [closed, open])
        guard case .snapshot(let out) = AllowList.sanitize(.snapshot(full)) else { Issue.record("wrong event"); return }
        #expect(out.tasks?.map(\.id) == ["used", "todo"])
        for t in out.tasks ?? [] {
            #expect(t.body.isEmpty)
            #expect(t.handoff == nil)
            #expect(t.note == "report")
        }
        #expect(out.proposals?.map(\.title) == ["new"])
        guard case .taskUpserted(let t) = AllowList.sanitize(.taskUpserted(task("x", .done))) else { Issue.record("wrong event"); return }
        #expect(t.body.isEmpty)
        #expect(t.handoff == nil)
    }

    @Test func jwtIsES256() throws {
        let key = P256.Signing.PrivateKey()
        let token = try APNsJWT.make(keyPEM: key.pemRepresentation, keyID: "ABC", teamID: "TEAM", issuedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let parts = token.split(separator: ".").map(String.init)
        let header = try jsonObject(Data(base64URL: parts[0])) as? [String: String] ?? [:]
        #expect(header["alg"] == "ES256" && header["kid"] == "ABC")
        let claims = try jsonObject(Data(base64URL: parts[1]))
        #expect(claims["iss"] as? String == "TEAM" && claims["iat"] as? Int == 1_700_000_000)
    }
}

extension Data {
    init?(base64URL s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
}

/// A dialer whose streams can be turned into black holes: writes succeed, reads never return.
/// That is what a half-open socket looks like after a phone changes networks.
final class BlackholeDialer: RemoteDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var holed = false
    func blackhole() { lock.withLock { holed = true } }

    func connect(host: String, port: UInt16, timeout: Duration) async throws -> any ByteStream {
        let real = try await NetConnection.connect(host: host, port: port, timeout: timeout)
        return HoleStream(real: real, isHoled: { [self] in lock.withLock { holed } })
    }

    final class HoleStream: ByteStream, @unchecked Sendable {
        let real: NetConnection
        let isHoled: @Sendable () -> Bool
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Data, Error>?
        private var closed = false
        init(real: NetConnection, isHoled: @escaping @Sendable () -> Bool) { self.real = real; self.isHoled = isHoled }
        var remoteHost: String? { real.remoteHost }
        func readExactly(_ n: Int) async throws -> Data {
            guard isHoled() else { return try await real.readExactly(n) }
            return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
                let shut = lock.withLock { () -> Bool in
                    if closed { return true }
                    waiting = c
                    return false
                }
                if shut { c.resume(throwing: RemoteError.connectionClosed) }
            }
        }
        func write(_ data: Data) async throws {
            if isHoled() { return }
            try await real.write(data)
        }
        func cancel() {
            let c = lock.withLock { () -> CheckedContinuation<Data, Error>? in closed = true; let w = waiting; waiting = nil; return w }
            c?.resume(throwing: RemoteError.connectionClosed)
            real.cancel()
        }
    }
}

@MainActor
@Suite(.serialized) struct LinkSupervisionTests {
    @Test func idleLinkIsReapedByTheMacAndTheTransportComesBack() async throws {
        let rig = try await Rig { $0.linkIdleTimeout = .seconds(1) }
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let transport = RemoteTransport(mac: paired, keys: keys)   // background: sends no pings
        rig.transports.append(transport)
        let states = Collector<Bool>()
        let t = Task { for await s in transport.connectionStates() { await states.add(s) } }
        defer { t.cancel() }
        #expect(await waitFor { await states.items.last == true })
        let before = await states.items.count
        // Silent for longer than the idle timeout: the Mac drops it, the phone reconnects by itself.
        #expect(await waitFor(timeout: 10) { await states.items.dropFirst(before).contains(false) })
        #expect(await waitFor(timeout: 10) { await states.items.last == true })
    }

    @Test func aSilentSocketIsDetectedByTheProbeAndReplaced() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let dialer = BlackholeDialer()
        let transport = RemoteTransport(mac: paired, keys: keys, dialer: dialer)
        rig.transports.append(transport)
        let states = Collector<Bool>()
        let t = Task { for await s in transport.connectionStates() { await states.add(s) } }
        defer { t.cancel() }
        #expect(await waitFor { await states.items.last == true })
        let before = await states.items.count
        dialer.blackhole()                 // the socket now swallows everything, but never errors
        transport.setForeground(true)      // coming to the foreground probes the link (8 second deadline)
        // The stale socket must be closed by the deadline, not left "connected".
        #expect(await waitFor(timeout: 20) { await states.items.dropFirst(before).contains(false) })
    }

    @Test func aNewConnectionFromTheSamePhoneReplacesTheOldOne() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let first = RemoteTransport(mac: paired, keys: keys)
        rig.transports.append(first)
        let states = Collector<Bool>()
        let t = Task { for await s in first.connectionStates() { await states.add(s) } }
        defer { t.cancel() }
        #expect(await waitFor { await states.items.last == true })
        let before = await states.items.count
        // A second, raw connection with the same device key, as after a network change.
        let key = try keys.loadOrCreateDeviceKey()
        let conn = try await NetConnection.connect(host: "127.0.0.1", port: await rig.gateway.listeningPort)
        let ch = try await SecureChannel.connect(conn, mode: .normal, staticKey: key, macPublicKey: paired.macPublicKey)
        try await ch.send(.message(.hello(RemoteHello(appVersion: "test"))))
        guard case .message(.welcome) = try await ch.receiveFrame() else { Issue.record("no welcome"); return }
        #expect(await waitFor { await states.items.dropFirst(before).contains(false) })
        ch.close()
    }
}
