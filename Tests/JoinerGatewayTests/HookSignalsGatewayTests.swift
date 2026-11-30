import Testing
import Foundation
import Darwin
import CryptoKit
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit
import JoinerDaemonKit
@testable import JoinerGateway

/// One hook as `joiner hook` sends it to the rig's daemon. `held`: the header carries the payload's
/// length and the socket stays open (a PermissionRequest waiting for its answer); the caller closes it.
@discardableResult
private func hook(_ socket: URL, _ event: String, _ sid: String, _ payload: String, held: Bool = false) throws -> Int32? {
    let fd = try UnixSocket.connect(path: socket.path)
    let body = Data(payload.utf8)
    var message = Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\",\"prompts\":1\(held ? ",\"ack\":1,\"bytes\":\(body.count)" : "")}\n".utf8)
    message.append(body)
    UnixSocket.writeAll(fd, message)
    if held { return fd }
    shutdown(fd, SHUT_WR)
    close(fd)
    return nil
}

@MainActor
private func claudeSession(_ rig: Rig) async throws -> String {
    let json = try #require(try await rig.mac.request(.newSession(NewSessionRequest(projectID: rig.project.id, harnessID: "claude"))))
    struct R: Decodable { var sessionID: String }
    return try JSONDecoder().decode(R.self, from: Data(json.utf8)).sessionID
}

/// What phones get from the hook-driven state: terminal keys in, delivery and turn events out, and
/// pushes for cards a hook holds.
@MainActor
@Suite(.serialized) struct HookSignalsGatewayTests {
    @Test func terminalKeysFromAPhoneReachTheAgentOnceEach() async throws {
        let out = FileManager.default.temporaryDirectory.appending(path: "jcg-keys-\(UUID().uuidString.prefix(8)).txt")
        defer { try? FileManager.default.removeItem(at: out) }
        let logged = Box<[String]>([])
        let rig = try await Rig(script: "stty -echo; cat > '\(out.path)'") { cfg in
            cfg.log = { line in logged.withLock { $0.append(line) } }
        }
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await rig.newSession()
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })

        // A small burst, one command per key, with one key's request sent twice (a resend after a
        // dropped reply). Typing is not idempotent, so the repeat is answered and not typed again.
        _ = try await phone.request(.sendInput(sessionID: sid, text: "l"))
        try await transport.send(CommandEnvelope(requestID: "key-s", command: .sendInput(sessionID: sid, text: "s")))
        try await transport.send(CommandEnvelope(requestID: "key-s", command: .sendInput(sessionID: sid, text: "s")))
        _ = try await phone.request(.sendInput(sessionID: sid, text: "\n"))
        #expect(await waitFor { (try? String(contentsOf: out, encoding: .utf8)) == "ls\n" },
                "typed: \((try? String(contentsOf: out, encoding: .utf8)) ?? "nothing")")
        try await Task.sleep(for: .milliseconds(300))
        #expect((try? String(contentsOf: out, encoding: .utf8)) == "ls\n")
        // No log line per key.
        #expect(logged.withLock { $0.filter { $0.contains("sendInput") }.isEmpty })
    }

    @Test func aReadOnlyPhoneKnowsItUpFrontAndRefusedKeysGetAReasonNotATimeout() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let paired = try await rig.pair(keys: keys)
        let sid = try await rig.newSession()
        let (acting, phone1) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone1.connected })
        #expect(!acting.readOnly)
        // Keys for a session that isn't running: the daemon's refusal comes back as its own words.
        do {
            _ = try await phone1.request(.sendInput(sessionID: "no-such-session", text: "x"))
            Issue.record("keys for a missing session were accepted")
        } catch let e as ClientStore.RequestError {
            #expect(e.message == "session is not running")
        }

        // The Mac makes the device watch-only while it is connected: the open link hears it at once.
        let device = try #require(rig.mac.devices.first?.id)
        _ = try await rig.mac.request(.setDeviceReadOnly(id: device, readOnly: true))
        #expect(await waitFor { acting.readOnly }, "a connected phone learns it without sending anything")
        let asked = ContinuousClock.now
        do {
            _ = try await phone1.request(.sendInput(sessionID: sid, text: "x"))
            Issue.record("a read-only phone typed into a terminal")
        } catch let e as ClientStore.RequestError {
            #expect(e.message == "this device is read-only")
        }
        #expect(ContinuousClock.now - asked < .seconds(5), "the refusal is a reply, not a timeout")
        acting.stop()

        // A phone that connects later knows from its welcome, before anything is sent.
        let (watching, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        #expect(await waitFor { watching.readOnly })
        var states = watching.readOnlyStates().makeAsyncIterator()
        #expect(await states.next() == true)
        // And it is told when it may act again.
        _ = try await rig.mac.request(.setDeviceReadOnly(id: device, readOnly: false))
        #expect(await states.next() == false)
        #expect(!watching.readOnly)
    }

    @Test func deliveryStateAndTurnMarkersReachThePhone() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await claudeSession(rig)
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected && phone.session(sid) != nil })
        // The agent is at its prompt and its hooks are live.
        try hook(rig.socket, "Stop", sid, #"{"prompt_id":"p0"}"#)
        #expect(await waitFor { phone.session(sid)?.state == .done })

        let reply = try await phone.request(.message(sessionID: sid, text: "run the tests"))
        let id = try #require(ReadableFeedMerge.deliveryID(reply: reply))
        #expect(await waitFor { phone.deliveries[id]?.state == .sending })
        #expect(rig.mac.deliveries[id]?.text == "run the tests", "every client sees the message on its way, not only the sender")

        try hook(rig.socket, "UserPromptSubmit", sid, #"{"prompt_id":"p1","prompt":"run the tests"}"#)
        #expect(await waitFor { phone.deliveries[id]?.state == .delivered })
        #expect(phone.deliveries[id]?.promptID == "p1")
        try hook(rig.socket, "Stop", sid, #"{"prompt_id":"p1"}"#)
        #expect(await waitFor { phone.live(sid).turnMarkers.count == 3 })
        #expect(phone.live(sid).turnMarkers.map(\.kind) == [.end, .start, .end])
        #expect(phone.live(sid).turnMarkers.map(\.promptID) == ["p0", "p1", "p1"])
    }

    @Test func theGatewayPassesTheNewEventsOn() {
        let d = MessageDelivery(sessionID: "s", text: "hi")
        #expect(!AllowList.hidden(.messageDelivery(d)))
        #expect(!AllowList.hidden(.turnMarker(TurnMarker(sessionID: "s", kind: .start))))
        #expect(!AllowList.hidden(.agentNotification(AgentNotification(sessionID: "s", body: "Done"))))
        // Nothing in them needs rewriting for older builds, which skip events they don't know.
        #expect(ClientCompatibility.legacy(.messageDelivery(d)) == nil)
    }

    @Test func aHookCardsPushCarriesAllowAndDenyAndIsWithdrawnWhenAnsweredElsewhere() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        try FileManager.default.createDirectory(at: rig.gatewayDir, withIntermediateDirectories: true)
        try Data(#"{"keyID":"KEY1234567","teamID":"TEAM123456","topic":"com.example.app","environment":"development"}"#.utf8)
            .write(to: rig.gatewayDir.appending(path: "apns.json"))
        try P256.Signing.PrivateKey().pemRepresentation.write(to: rig.gatewayDir.appending(path: "AuthKey.p8"), atomically: true, encoding: .utf8)
        let keys = InMemoryDeviceKeyStore()
        let sid = try await claudeSession(rig)
        let paired = try await rig.pair(keys: keys)
        let (transport, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        try await transport.registerPush(token: Data(repeating: 0xAB, count: 32), environment: "development")
        #expect(await waitFor { rig.mac.devices.first?.pushEnabled == true })

        let request = #"{"prompt_id":"p1","tool_name":"Bash","tool_input":{"command":"npm test"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test"}],"behavior":"allow","destination":"session"}]}"#
        let held = try #require(try hook(rig.socket, "PermissionRequest", sid, request, held: true))
        defer { close(held) }
        #expect(await waitFor { phone.attention.contains { $0.request?.tool == "Bash" } })
        let card = try #require(phone.attention.first { $0.request?.tool == "Bash" })
        #expect(card.risk == .high && card.options.map(\.role) == [.allow, .allowAlways, .deny])

        #expect(await waitFor { rig.sent.withLock { !$0.isEmpty } })
        let push = try #require(rig.sent.withLock { $0.first })
        #expect(push.value(forHTTPHeaderField: "apns-collapse-id") == card.id)
        let content = try #require(RemotePush.open(try jsonObject(push.httpBody), pushKey: paired.pushKey))
        #expect(content.category == "ATTENTION_PERMISSION" && content.attentionID == card.id && content.attentionVersion == card.version)
        // The notification's Allow and Deny buttons answer with exactly these options.
        #expect(content.allowOptionID == "allow" && content.denyOptionID == "deny")
        #expect(content.options.map(\.id) == ["allow", "always", "deny"])
        #expect(content.risk == .high && content.body.hasPrefix("npm test"))

        // Answered at the keyboard: the card goes and the delivered notification is withdrawn.
        try hook(rig.socket, "PostToolUse", sid, #"{"prompt_id":"p1","tool_name":"Bash","tool_use_id":"t1","tool_input":{"command":"npm test"}}"#)
        #expect(await waitFor { phone.attention.isEmpty })
        #expect(await waitFor { rig.sent.withLock { $0.count >= 2 } })
        let removal = try #require(rig.sent.withLock { $0.dropFirst().first })
        #expect(removal.value(forHTTPHeaderField: "apns-push-type") == "background")
        #expect(RemotePush.resolvedAttentionID(try jsonObject(removal.httpBody)) == card.id)
    }

    @Test func aReadOnlyToolsCardIsLowRiskOnThePhone() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let keys = InMemoryDeviceKeyStore()
        let sid = try await claudeSession(rig)
        let paired = try await rig.pair(keys: keys)
        let (_, phone) = rig.connect(paired, keys: keys)
        #expect(await waitFor { phone.connected })
        let held = try #require(try hook(rig.socket, "PermissionRequest", sid, #"{"tool_name":"WebFetch","tool_input":{"url":"https://example.com/a"}}"#, held: true))
        defer { close(held) }
        #expect(await waitFor { phone.attention.contains { $0.request?.domain == "example.com" } })
        #expect(phone.attention.first?.risk == .low)
        // Answering from the phone goes back through the hook.
        let card = try #require(phone.attention.first)
        _ = try await phone.request(.answer(attentionID: card.id, version: card.version, optionID: "allow", text: nil))
        #expect(await waitFor { phone.attention.isEmpty })
        var buf = [UInt8](repeating: 0, count: 4096)
        var text = ""
        for _ in 0..<40 where !text.contains("permission") {
            var p = pollfd(fd: held, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 100) > 0 else { continue }
            let n = buf.withUnsafeMutableBytes { read(held, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            text += String(decoding: buf[0..<n], as: UTF8.self)
        }
        #expect(text.contains(#"{"permission":{"behavior":"allow"}}"#), "the hook got: \(text)")
    }
}
