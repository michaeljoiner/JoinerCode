import Testing
import Foundation
import CryptoKit
@testable import JoinerRemoteKit

/// A byte stream over fixed input that records what is written. Reads past the end throw, like a closed socket.
private final class TapeStream: ByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private let input: Data
    private var offset = 0
    private var written = Data()

    init(_ input: Data = Data()) { self.input = Data(input) }

    var output: Data { lock.withLock { written } }

    func readExactly(_ n: Int) async throws -> Data {
        try lock.withLock {
            guard input.count - offset >= n else { throw RemoteError.connectionClosed }
            let out = input.subdata(in: offset..<(offset + n))
            offset += n
            return out
        }
    }

    func write(_ data: Data) async throws { lock.withLock { written.append(data) } }
    func cancel() {}
    var remoteHost: String? { nil }
}

/// Both ends of a completed IK handshake.
private func splits() throws -> (phone: NoiseSplit, mac: NoiseSplit) {
    let phoneKey = Curve25519.KeyAgreement.PrivateKey()
    let macKey = Curve25519.KeyAgreement.PrivateKey()
    let prologue = ChannelMode.normal.prologue()
    var i = try NoiseHandshake(pattern: .ik, initiator: true, prologue: prologue, staticKey: phoneKey,
                               remoteStatic: macKey.publicKey.rawRepresentation)
    var r = try NoiseHandshake(pattern: .ik, initiator: false, prologue: prologue, staticKey: macKey)
    _ = try r.readMessage(try i.writeMessage())
    _ = try i.readMessage(try r.writeMessage())
    return (try i.split(), try r.split())
}

/// The bytes `messages` put on the wire, sent one after another from a fresh channel.
private func wire(_ split: NoiseSplit, _ messages: [Data]) async throws -> [Data] {
    let tape = TapeStream()
    let ch = SecureChannel(connection: tape, split: split)
    var out: [Data] = []
    for m in messages {
        let before = tape.output.count
        try await ch.send(m)
        out.append(Data(tape.output.dropFirst(before)))
    }
    return out
}

private func record(_ ciphertext: Data) -> Data {
    var len = UInt32(ciphertext.count).bigEndian
    return withUnsafeBytes(of: &len) { Data($0) } + ciphertext
}

@Suite struct AuditSecureChannelTests {
    @Test func messagesOfEverySizeRoundTripInOrder() async throws {
        let (phone, mac) = try splits()
        let big = Data((0..<200_000).map { UInt8($0 % 251) })   // several records
        let messages = [Data(), Data("hi".utf8), big, Data(repeating: 7, count: SecureChannel.maxChunk)]
        let bytes = try await wire(phone, messages)
        #expect(bytes[2].count > big.count)   // framed and sealed, not sent in the clear
        let rx = SecureChannel(connection: TapeStream(bytes.reduce(Data(), +)), split: mac)
        for m in messages { #expect(try await rx.receive() == m) }
        await #expect(throws: RemoteError.connectionClosed) { _ = try await rx.receive() }
    }

    @Test func aReplayedRecordIsRejected() async throws {
        let (phone, mac) = try splits()
        let bytes = try await wire(phone, [Data("approve".utf8)])
        let rx = SecureChannel(connection: TapeStream(bytes[0] + bytes[0]), split: mac)
        #expect(try await rx.receive() == Data("approve".utf8))
        await #expect(throws: NoiseError.decryptFailed) { _ = try await rx.receive() }
    }

    @Test func reorderedRecordsAreRejected() async throws {
        let (phone, mac) = try splits()
        let bytes = try await wire(phone, [Data("one".utf8), Data("two".utf8)])
        let rx = SecureChannel(connection: TapeStream(bytes[1] + bytes[0]), split: mac)
        await #expect(throws: NoiseError.decryptFailed) { _ = try await rx.receive() }
    }

    @Test func aRecordForTheOtherDirectionIsRejected() async throws {
        let (phone, _) = try splits()
        let bytes = try await wire(phone, [Data("echo".utf8)])
        // The phone's own receive key never opens what the phone sent (no reflection).
        let rx = SecureChannel(connection: TapeStream(bytes[0]), split: phone)
        await #expect(throws: NoiseError.decryptFailed) { _ = try await rx.receive() }
    }

    @Test func aTamperedRecordFailsAndDoesNotMoveTheNonce() throws {
        let (phone, mac) = try splits()
        var send = phone.send, receive = mac.receive
        let ct = try send.encrypt(ad: Data(), Data("x".utf8))
        var bad = ct; bad[bad.startIndex] ^= 1
        #expect(throws: NoiseError.decryptFailed) { _ = try receive.decrypt(ad: Data(), bad) }
        #expect(throws: NoiseError.decryptFailed) { _ = try receive.decrypt(ad: Data(), Data(repeating: 0, count: 15)) }
        #expect(receive.nonce == 0)
        #expect(try receive.decrypt(ad: Data(), ct) == Data("x".utf8))
        #expect(receive.nonce == 1)
    }

    @Test func anOversizedLengthIsRefusedBeforeReading() async throws {
        let (_, mac) = try splits()
        let header = Data([0x00, 0x01, 0x00, 0x00])   // 65536 > maxRecord
        let rx = SecureChannel(connection: TapeStream(header + Data(repeating: 0, count: 70_000)), split: mac)
        await #expect(throws: RemoteError.frameTooLarge) { _ = try await rx.receive() }
    }

    @Test func aTruncatedRecordEndsTheChannel() async throws {
        let (phone, mac) = try splits()
        let bytes = try await wire(phone, [Data(repeating: 1, count: 100)])
        let rx = SecureChannel(connection: TapeStream(Data(bytes[0].prefix(60))), split: mac)
        await #expect(throws: RemoteError.connectionClosed) { _ = try await rx.receive() }
    }

    @Test func aRecordWithoutItsFlagByteIsABadFrame() async throws {
        let (phone, mac) = try splits()
        var send = phone.send
        let empty = try send.encrypt(ad: Data(), Data())
        let rx = SecureChannel(connection: TapeStream(record(empty)), split: mac)
        await #expect(throws: RemoteError.badFrame) { _ = try await rx.receive() }
    }

    @Test func messagesPastTheCapAreRefused() async throws {
        let (phone, mac) = try splits()
        let tx = SecureChannel(connection: TapeStream(), split: phone)
        await #expect(throws: RemoteError.frameTooLarge) { try await tx.send(Data(count: SecureChannel.maxMessage + 1)) }
        // A peer that never ends a message (continuation flag on every record) is cut off at the cap.
        var send = phone.send
        var stream = Data()
        let chunk = Data([1]) + Data(repeating: 0, count: SecureChannel.maxChunk)
        for _ in 0...(SecureChannel.maxMessage / SecureChannel.maxChunk) { stream += record(try send.encrypt(ad: Data(), chunk)) }
        let rx = SecureChannel(connection: TapeStream(stream), split: mac)
        await #expect(throws: RemoteError.frameTooLarge) { _ = try await rx.receive() }
    }

    @Test func malformedFramesThrowInsteadOfTrapping() {
        let samples: [Data] = [
            Data(), Data([0x09]), Data([RemoteFrame.jsonType]), Data([RemoteFrame.jsonType]) + Data("{".utf8),
            Data([RemoteFrame.terminalType]), Data([RemoteFrame.terminalType, 5, 0x41]),
        ]
        for s in samples { #expect(throws: (any Error).self) { _ = try RemoteFrame.decode(s) } }
        // An empty terminal payload and a 255-byte id are fine.
        if case .terminal(let sid, let bytes) = try? RemoteFrame.decode(Data([RemoteFrame.terminalType, 1, 0x41])) {
            #expect(sid == "A" && bytes.isEmpty)
        } else { Issue.record("terminal frame did not decode") }
        let id = String(repeating: "s", count: 255)
        #expect((try? RemoteFrame.terminal(sessionID: id, bytes: Data([1])).encode()) != nil)
        #expect((try? RemoteFrame.terminal(sessionID: id + "s", bytes: Data()).encode()) == nil)
    }

    @Test func anEventThisBuildCantReadStillYieldsItsSequence() {
        let future = Data([RemoteFrame.jsonType]) + Data(#"{"event":{"seq":42,"event":{"teleported":{"x":1}}}}"#.utf8)
        #expect((try? RemoteFrame.decode(future)) == nil)
        #expect(RemoteFrame.peekEventSeq(future) == 42)
        #expect(RemoteFrame.peekEventSeq(Data([RemoteFrame.jsonType]) + Data(#"{"event":{"seq":-1}}"#.utf8)) == nil)
        #expect(RemoteFrame.peekEventSeq(Data([RemoteFrame.terminalType, 0])) == nil)
        let cmd = Data([RemoteFrame.jsonType]) + Data(#"{"command":{"_0":{"requestID":"r1","command":{"teleport":{}}}}}"#.utf8)
        #expect(RemoteFrame.peekCommandRequestID(cmd) == "r1")
    }
}
