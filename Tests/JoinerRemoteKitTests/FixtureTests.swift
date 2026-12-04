import Testing
import Foundation
import CryptoKit
@testable import JoinerRemoteKit
import JoinerProtocol

// Checks the shared fixtures in Tests/Fixtures against what the Swift code writes today.
// Regenerate them with:
//   JOINER_WRITE_FIXTURES=1 scripts/with-build-lock.sh xcrun swift test --filter FixtureTests
// then run the same command without the variable to confirm, and commit the changed files.

enum FixturePaths {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures")
    static let wire = root.appending(path: "wire.tsv")
    static let noise = root.appending(path: "noise")
    static var writing: Bool { ProcessInfo.processInfo.environment["JOINER_WRITE_FIXTURES"] == "1" }

    /// Writes `content` when regenerating; otherwise reports whether the file on disk matches.
    static func check(_ url: URL, _ content: String) throws -> Bool {
        if writing {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url, options: .atomic)
            return true
        }
        let onDisk = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return onDisk == content
    }
}

@Suite(.serialized) struct FixtureTests {
    static func tsv() -> String {
        WireFixtures.lines.map { $0.name + "\t" + $0.value + "\n" }.joined()
    }

    @Test func wireFileIsCurrent() throws {
        let fresh = Self.tsv()
        let current = try FixturePaths.check(FixturePaths.wire, fresh)
        #expect(current, "Tests/Fixtures/wire.tsv is stale. Regenerate it with JOINER_WRITE_FIXTURES=1 (see FixtureTests.swift).")
    }

    @Test func namesAreUniqueAndValuesAreOneLine() {
        let lines = WireFixtures.lines
        #expect(Set(lines.map(\.name)).count == lines.count)
        for l in lines {
            #expect(!l.value.contains("\n") && !l.value.contains("\t"), "\(l.name) must fit on one line")
            #expect(!l.value.hasPrefix("ENCODE FAILED") && !l.value.hasPrefix("SEAL FAILED") && !l.value.hasPrefix("RENDER FAILED"),
                    "\(l.name): \(l.value)")
        }
    }

    @Test func everyCaseHasALine() {
        let commands = Set(WireFixtures.androidLines.compactMap(Self.commandCase) + WireFixtures.commandLines.map { CommandCase($0.1.command) })
        let missingCommands = CommandCase.allCases.filter { !commands.contains($0) }.map(\.rawValue)
        #expect(missingCommands.isEmpty, "Command cases with no fixture: \(missingCommands)")

        let events = Set(WireFixtures.androidLines.compactMap(Self.eventCase) + WireFixtures.eventLines.map { EventCase($0.1) })
        let missingEvents = EventCase.allCases.filter { !events.contains($0) }.map(\.rawValue)
        #expect(missingEvents.isEmpty, "ServerEvent cases with no fixture: \(missingEvents)")

        let remote = Set(WireFixtures.androidLines.compactMap(Self.remoteCase) + WireFixtures.remoteLines.map { RemoteCase($0.1) })
        let missingRemote = RemoteCase.allCases.filter { !remote.contains($0) }.map(\.rawValue)
        #expect(missingRemote.isEmpty, "RemoteMessage cases with no fixture: \(missingRemote)")
    }

    /// Models every client mirrors. Each needs a `model.<Type>` line (or the older name noted).
    @Test func everyTopLevelModelHasALine() {
        let names = Set(WireFixtures.lines.map(\.name))
        let required = ["HostInfo", "ClientHello", "FullState", "Project", "Session", "Attention", "Account", "HarnessInfo",
                        "SystemSnapshot", "AdmissionPolicy", "BoardTask", "Proposal", "FileClaim", "FileChange", "InstructionStack",
                        "LintFinding", "InstructionVersion", "TranscriptSummary", "TranscriptCheckpoint", "FolderListing",
                        "HarnessReleaseNotes", "AttachmentUpload", "DeviceInfo", "PairingOffer", "RemoteNetworkStatus", "UsageReport",
                        "ConversationSearchResult", "PushContent", "PairedMac", "BuildHost", "BuildHostsFile", "BuildHostHealth",
                        "BuildHostState", "RemoteJob", "BuildRouting", "BuildHostCheckStep", "BuildHostKey", "RemoteJobLogChunk", "AgentFile"]
        let missing = required.filter { !names.contains("model." + $0) }
        #expect(missing.isEmpty, "Models with no fixture: \(missing)")
        for older in ["page.full", "imageData", "filePreview", "pairing.qr", "pairing.code", "pairing.fingerprint", "push.sealed"] {
            #expect(names.contains(older))
        }
    }

    @Test func everyLineRoundTrips() throws {
        for l in WireFixtures.lines {
            let again = try l.reencode(l.value)
            #expect(again == l.value, "\(l.name) changed on decode and encode:\n\(l.value)\n\(again)")
        }
    }

    /// The 62 lines Android has checked keep their names, order and values.
    @Test func androidLinesAreKept() throws {
        let android = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Apps/Android/app/src/test/resources/fixtures.tsv")
        guard let text = try? String(contentsOf: android, encoding: .utf8) else { return }
        let old = text.split(separator: "\n").map { line -> (String, String) in
            let parts = line.split(separator: "\t", maxSplits: 1)
            return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        }
        let fresh = WireFixtures.androidLines.map { ($0.name, $0.value) }
        #expect(old.map(\.0) == fresh.map(\.0))
        for (o, f) in zip(old, fresh) where o.1 != f.1 {
            // The old push.sealed was made with a plain encoder, whose key order changes per run, so
            // compare what it decrypts to.
            if o.0 == "push.sealed", try Self.openPush(o.1) == Self.openPush(f.1) { continue }
            Issue.record("\(o.0) differs from the Android fixture:\n\(o.1)\n\(f.1)")
        }
    }

    static func openPush(_ sealed: String) throws -> NSDictionary {
        let box = try AES.GCM.SealedBox(combined: try #require(Data(base64Encoded: sealed)))
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: Data(repeating: 7, count: 32)))
        return try #require(try JSONSerialization.jsonObject(with: plain) as? NSDictionary)
    }

    @Test func oldFilesStillDecode() throws {
        // A QR code and a paired-mac.json from before `os` and `platform`.
        let oldQR = WireFixtures.androidLines.first { $0.name == "pairing.qr" }?.value ?? ""
        let p = try #require(PairingPayload(qrString: oldQR))
        #expect(p.os == nil)
        #expect(p.computerID == "630dcd2966c43366")
        let oldMac = #"{"deviceID":"dev1","hosts":["100.64.0.1"],"id":"630dcd2966c43366","macPublicKey":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=","name":"Mac mini","port":7651,"pushKey":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc="}"#
        let mac = try JSONDecoder().decode(PairedMac.self, from: Data(oldMac.utf8))
        #expect(mac.platform == nil && mac.resolvedPlatform == "mac")
        #expect(mac.id == PairingCode.computerID(publicKey: mac.macPublicKey))
        // A build host and its health from before `os`, `shell` and the new health fields.
        let oldHost = #"{"enabled":true,"hostname":"mini.local","name":"mini"}"#
        let h = try JSONDecoder().decode(BuildHost.self, from: Data(oldHost.utf8))
        #expect(h.os == nil && h.shell == nil)
        let oldHealth = #"{"checkedAt":"2026-11-07T21:20:00Z","name":"mini","reachable":true,"warnings":[]}"#
        let health = try JoinerWire.decoder.decode(BuildHostHealth.self, from: Data(oldHealth.utf8))
        #expect(health.tools == nil && health.cpuCount == nil)
        // A snapshot from before `host`, `buildHosts` and `remoteJobs`.
        let oldSnapshot = WireFixtures.androidLines.first { $0.name == "event.snapshot" }?.value ?? ""
        guard case .snapshot(let s) = try JoinerWire.decoder.decode(ServerEvent.self, from: Data(oldSnapshot.utf8)) else {
            Issue.record("not a snapshot"); return
        }
        #expect(s.host == nil && s.buildHosts == nil && s.remoteJobs == nil)
        #expect(s.projects.first?.buildRouting == nil)
    }

    @Test func unknownClientKindDecodesAsCLI() throws {
        let hello = #"{"client":"plan9","clientVersion":"1","wireVersion":1}"#
        #expect(try JoinerWire.decoder.decode(ClientHello.self, from: Data(hello.utf8)).client == .cli)
        let windows = #"{"client":"windows","clientVersion":"1","wireVersion":1}"#
        #expect(try JoinerWire.decoder.decode(ClientHello.self, from: Data(windows.utf8)).client == .windows)
    }

    @Test func pushComputerIDMatchesThePairedID() throws {
        let line = try #require(WireFixtures.lines.first { $0.name == "push.alertPayload" })
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.value.utf8)) as? [String: Any])
        let mac = try JSONDecoder().decode(PairedMac.self, from: Data(try #require(WireFixtures.lines.first { $0.name == "model.PairedMac" }).value.utf8))
        #expect(RemotePush.computerID(obj) == mac.id)
        #expect(RemotePush.open(obj, pushKey: mac.pushKey) == WireFixtures.pushContent)
        #expect(RemotePush.computerID(["e": "x"]) == nil)
    }

    // Older Android names that map to a case.
    static func commandCase(_ l: FixtureLine) -> CommandCase? {
        guard l.name.hasPrefix("command."),
              let env = try? JoinerWire.decoder.decode(CommandEnvelope.self, from: Data(l.value.utf8)) else { return nil }
        return CommandCase(env.command)
    }
    static func eventCase(_ l: FixtureLine) -> EventCase? {
        guard l.name.hasPrefix("event."), let e = try? JoinerWire.decoder.decode(ServerEvent.self, from: Data(l.value.utf8)) else { return nil }
        return EventCase(e)
    }
    static func remoteCase(_ l: FixtureLine) -> RemoteCase? {
        guard l.name.hasPrefix("remote."), let m = try? JoinerWire.decoder.decode(RemoteMessage.self, from: Data(l.value.utf8)) else { return nil }
        return RemoteCase(m)
    }

    // MARK: Noise

    @Test func noiseVectorsAreCurrent() async throws {
        let files = try await NoiseFixtures.files()
        for (name, content) in files {
            let current = try FixturePaths.check(FixturePaths.noise.appending(path: name), content)
            #expect(current, "Tests/Fixtures/noise/\(name) is stale. Regenerate with JOINER_WRITE_FIXTURES=1 (see FixtureTests.swift).")
        }
    }

    /// The transcripts carry the Python-made vectors' payloads, so they must match those byte for byte.
    @Test func noiseTranscriptsMatchTheIndependentVectors() throws {
        for (i, v) in vectors.enumerated() {
            let t = try NoiseFixtures.transcript(mode: i == 0 ? .normal : .pairing,
                                                 payload1: unhex(v.payload1), payload2: unhex(v.payload2))
            #expect(t.message1 == v.message1)
            #expect(t.message2 == v.message2)
            #expect(t.handshakeHash == v.handshakeHash)
            #expect(t.transport.map(\.ciphertext) == v.transport.flatMap { [$0.1, $0.3] })
        }
    }
}

// MARK: Noise fixtures

private final class Recorder: ByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var offset = 0
    func readExactly(_ n: Int) async throws -> Data {
        try lock.withLock {
            guard buffer.count - offset >= n else { throw RemoteError.connectionClosed }
            defer { offset += n }
            return buffer.subdata(in: offset..<(offset + n))
        }
    }
    func write(_ data: Data) async throws { lock.withLock { buffer.append(data) } }
    func take() -> Data { lock.withLock { defer { buffer = Data(); offset = 0 }; return buffer } }
    func cancel() {}
    var remoteHost: String? { nil }
}

enum NoiseFixtures {
    // The keys of NoiseVectorTests (checked against Python noiseprotocol).
    static let initiatorStatic = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    static let responderStatic = "292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748"
    static let initiatorEphemeral = "5152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f70"
    static let responderEphemeral = "797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f909192939495969798"
    static let psk = "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0"

    struct KeyPair: Codable { var `private`: String; var `public`: String }
    struct TransportMessage: Codable {
        /// "initiatorToResponder" (phone to computer) or "responderToInitiator".
        var direction: String
        var nonce: UInt64
        var plaintext: String
        /// ChaChaPoly ciphertext followed by the 16-byte tag, empty associated data.
        var ciphertext: String
    }
    struct Transcript: Codable {
        var `protocol`: String
        var mode: UInt8
        var prologue: String
        var initiatorStatic: KeyPair, responderStatic: KeyPair, initiatorEphemeral: KeyPair, responderEphemeral: KeyPair
        var psk: String?
        var payload1: String, message1: String
        /// Message 1 as sent on the socket: 4-byte big-endian length, the mode byte, then message 1.
        var frame1: String
        var payload2: String, message2: String
        /// Message 2 as sent: 4-byte big-endian length, then message 2.
        var frame2: String
        var handshakeHash: String
        /// Six digits both screens show (pairing only).
        var pairingCode: String?
        /// The id the phone keeps the responder under (`PairedMac.id`) and pushes carry as "c".
        var responderComputerID: String
        var transport: [TransportMessage]
    }

    static func pair(_ hex: String) throws -> KeyPair {
        KeyPair(private: hex, public: try key(hex).publicKey.rawRepresentation.hex)
    }

    static func transcript(mode: ChannelMode, payload1: Data, payload2: Data) throws -> Transcript {
        let prologue = mode.prologue()
        let usePSK = mode == .pairing ? unhex(psk) : nil
        let sr = try key(responderStatic)
        var ini = try NoiseHandshake(pattern: mode.pattern, initiator: true, prologue: prologue, staticKey: key(initiatorStatic),
                                     remoteStatic: sr.publicKey.rawRepresentation, psk: usePSK, ephemeral: key(initiatorEphemeral))
        var res = try NoiseHandshake(pattern: mode.pattern, initiator: false, prologue: prologue, staticKey: sr, psk: usePSK,
                                     ephemeral: key(responderEphemeral))
        let m1 = try ini.writeMessage(payload: payload1)
        _ = try res.readMessage(m1)
        let m2 = try res.writeMessage(payload: payload2)
        _ = try ini.readMessage(m2)
        var a = try ini.split(), b = try res.split()
        var transport: [TransportMessage] = []
        for n in 0..<2 {
            let p1 = Data("phone->mac \(n)".utf8)
            transport.append(TransportMessage(direction: "initiatorToResponder", nonce: UInt64(n), plaintext: p1.hex,
                                              ciphertext: try a.send.encrypt(ad: Data(), p1).hex))
            let p2 = Data("mac->phone \(n)".utf8)
            transport.append(TransportMessage(direction: "responderToInitiator", nonce: UInt64(n), plaintext: p2.hex,
                                              ciphertext: try b.send.encrypt(ad: Data(), p2).hex))
        }
        return Transcript(protocol: mode.pattern.protocolName, mode: mode.rawValue, prologue: prologue.hex,
                          initiatorStatic: try pair(initiatorStatic), responderStatic: try pair(responderStatic),
                          initiatorEphemeral: try pair(initiatorEphemeral), responderEphemeral: try pair(responderEphemeral),
                          psk: usePSK?.hex, payload1: payload1.hex, message1: m1.hex,
                          frame1: (lengthPrefix(1 + m1.count) + Data([mode.rawValue]) + m1).hex,
                          payload2: payload2.hex, message2: m2.hex, frame2: (lengthPrefix(m2.count) + m2).hex,
                          handshakeHash: ini.handshakeHash.hex,
                          pairingCode: mode == .pairing ? PairingCode.code(handshakeHash: ini.handshakeHash) : nil,
                          responderComputerID: PairingCode.computerID(publicKey: sr.publicKey.rawRepresentation),
                          transport: transport)
    }

    static func lengthPrefix(_ n: Int) -> Data {
        var len = UInt32(n).bigEndian
        return withUnsafeBytes(of: &len) { Data($0) }
    }

    struct FrameSample: Codable {
        var name: String
        /// "initiatorToResponder" (phone to computer) or "responderToInitiator".
        var direction: String
        /// Nonce of the record's cipher state for this direction.
        var nonce: UInt64
        /// The inner frame: 0x01 + JSON `RemoteMessage`, or 0x02 + id length + session id + bytes.
        var frame: String
        /// The record plaintext: a flag byte (0 = last record of the message) then the frame (or a chunk of it).
        var record: String
        /// What goes on the socket: 4-byte big-endian length of the ciphertext, then ciphertext and tag.
        var wire: String
    }
    struct FrameFile: Codable {
        var note: String
        /// The IK handshake these records follow (same keys as ik.json, empty payloads, as the phone sends).
        var handshake: Transcript
        var samples: [FrameSample]
    }

    /// Records sent through the real `SecureChannel` after an IK handshake with empty payloads.
    static func frames() async throws -> FrameFile {
        let hs = try transcript(mode: .normal, payload1: Data(), payload2: Data())
        // Fresh handshake for the channel's own cipher states.
        let prologue = ChannelMode.normal.prologue()
        let sr = try key(responderStatic)
        var ini = try NoiseHandshake(pattern: .ik, initiator: true, prologue: prologue, staticKey: key(initiatorStatic),
                                     remoteStatic: sr.publicKey.rawRepresentation, ephemeral: key(initiatorEphemeral))
        var res = try NoiseHandshake(pattern: .ik, initiator: false, prologue: prologue, staticKey: sr, ephemeral: key(responderEphemeral))
        _ = try res.readMessage(try ini.writeMessage())
        _ = try ini.readMessage(try res.writeMessage())
        let phoneTape = Recorder(), macTape = Recorder()
        let phone = SecureChannel(connection: phoneTape, split: try ini.split())
        let mac = SecureChannel(connection: macTape, split: try res.split())
        let t0 = WireFixtures.t0
        let sends: [(String, Bool, RemoteFrame)] = [
            ("json.hello", true, .message(.hello(RemoteHello(appVersion: "1.4.0", resume: RemoteResume(runID: "run1", seq: 7))))),
            ("json.welcome", false, .message(.welcome(RemoteWelcome(runID: "run1", resumed: true, readOnly: false)))),
            ("json.event", false, .message(.event(seq: 8, event: .turnMarker(TurnMarker(sessionID: "s1", kind: .start, at: t0))))),
            ("terminal.output", false, .terminal(sessionID: "s1", bytes: Data("\u{1b}[32mok\u{1b}[0m\r\n".utf8))),
            ("json.ping", true, .message(.ping(id: 1))),
            ("terminal.empty", false, .terminal(sessionID: "session-with-a-longer-id", bytes: Data())),
        ]
        var nonces = (phone: UInt64(0), mac: UInt64(0))
        var samples: [FrameSample] = []
        for (name, fromPhone, frame) in sends {
            let inner = try frame.encode()
            let wire: Data
            let nonce: UInt64
            if fromPhone {
                try await phone.send(frame); wire = phoneTape.take(); nonce = nonces.phone; nonces.phone += 1
            } else {
                try await mac.send(frame); wire = macTape.take(); nonce = nonces.mac; nonces.mac += 1
            }
            samples.append(FrameSample(name: name, direction: fromPhone ? "initiatorToResponder" : "responderToInitiator", nonce: nonce,
                                       frame: inner.hex, record: (Data([0]) + inner).hex, wire: wire.hex))
        }
        return FrameFile(note: "Records sent in order on one connection after the handshake. Each direction has its own nonce counter from 0.",
                         handshake: hs, samples: samples)
    }

    static func encode<T: Encodable>(_ v: T) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try e.encode(v), as: UTF8.self) + "\n"
    }

    /// File name to content.
    static func files() async throws -> [(String, String)] {
        let v = vectors
        let ik = try transcript(mode: .normal, payload1: unhex(v[0].payload1), payload2: unhex(v[0].payload2))
        let ikpsk2 = try transcript(mode: .pairing, payload1: unhex(v[1].payload1), payload2: unhex(v[1].payload2))
        // The pairing handshake as the phone really runs it: its name in message 1, nothing in message 2.
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        let info = try sorted.encode(PairingDeviceInfo(name: "Pixel 10", model: "Pixel 10 Pro"))
        let pairing = try transcript(mode: .pairing, payload1: info, payload2: Data())
        return [
            ("ik.json", try encode(ik)),
            ("ikpsk2.json", try encode(ikpsk2)),
            ("ikpsk2-pairing.json", try encode(pairing)),
            ("frames.json", try encode(try await frames())),
        ]
    }
}
