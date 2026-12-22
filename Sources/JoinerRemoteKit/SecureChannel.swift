import Foundation
import CryptoKit

/// Handshake modes, sent as the first byte of the first handshake frame and bound into the prologue.
public enum ChannelMode: UInt8, Sendable {
    case normal = 1
    case pairing = 2

    public var pattern: NoisePattern { self == .normal ? .ik : .ikPsk2 }
    public func prologue() -> Data { Data("JoinerCode/1".utf8) + Data([rawValue]) }
}

/// An established Noise transport on a `ByteStream`: 4-byte big-endian length prefix, one
/// ChaChaPoly record per frame (at most 65535 bytes), logical messages fragmented across records.
public actor SecureChannel {
    public static let maxRecord = 65535
    /// Bytes of a message per record sent. Receivers take any record up to `maxRecord`; smaller ones
    /// let a slow link show progress (`lastRecordAt`) every few kilobytes instead of every 64 KB.
    static let maxChunk = 16 * 1024
    public static let maxMessage = 16 * 1024 * 1024

    private let connection: any ByteStream
    private var sendState: NoiseCipherState
    private var receiveState: NoiseCipherState
    public nonisolated let handshakeHash: Data
    public nonisolated let remoteStatic: Data
    private nonisolated let recordClock = Locked<ContinuousClock.Instant?>(nil)

    /// When the last record arrived, whole message or not. A big reply on a slow link takes many
    /// seconds to finish; its records still prove the link is alive.
    public nonisolated var lastRecordAt: ContinuousClock.Instant? { recordClock.withLock { $0 } }

    public init(connection: any ByteStream, split: NoiseSplit) {
        self.connection = connection
        sendState = split.send
        receiveState = split.receive
        handshakeHash = split.handshakeHash
        remoteStatic = split.remoteStatic
    }

    // MARK: Plain handshake framing

    static func writeRaw(_ connection: any ByteStream, _ body: Data) async throws {
        guard body.count <= maxRecord else { throw RemoteError.frameTooLarge }
        var len = UInt32(body.count).bigEndian
        let header = withUnsafeBytes(of: &len) { Data($0) }
        try await connection.write(header + body)
    }

    static func readRaw(_ connection: any ByteStream) async throws -> Data {
        let header = try await connection.readExactly(4)
        let n = header.reduce(0) { ($0 << 8) | Int($1) }
        guard n <= maxRecord else { throw RemoteError.frameTooLarge }
        return try await connection.readExactly(n)
    }

    public nonisolated var connectionHost: String? { connection.remoteHost }

    // MARK: Client handshakes

    /// Initiator side. Sends the mode byte and message 1, reads message 2.
    public static func connect(_ connection: any ByteStream, mode: ChannelMode, staticKey: Curve25519.KeyAgreement.PrivateKey,
                               macPublicKey: Data, psk: Data? = nil, payload: Data = Data(),
                               ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil,
                               timeout: Duration = .seconds(10)) async throws -> SecureChannel {
        let guardTask = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { connection.cancel() }
        }
        defer { guardTask.cancel() }
        var hs = try NoiseHandshake(pattern: mode.pattern, initiator: true, prologue: mode.prologue(), staticKey: staticKey,
                                    remoteStatic: macPublicKey, psk: psk, ephemeral: ephemeral)
        let m1 = try hs.writeMessage(payload: payload)
        try await writeRaw(connection, Data([mode.rawValue]) + m1)
        let m2: Data
        do { m2 = try await readRaw(connection) } catch { throw RemoteError.handshakeFailed }
        do { _ = try hs.readMessage(m2) } catch { throw RemoteError.handshakeFailed }
        return SecureChannel(connection: connection, split: try hs.split())
    }

    // MARK: Server handshake

    /// Responder side in two steps so the gateway can look at the initiator's key before answering.
    public struct Pending: Sendable {
        var handshake: NoiseHandshake
        public let mode: ChannelMode
        public let remoteStatic: Data
        public let payload: Data
        let connection: any ByteStream

        /// Writes message 2 and returns the established channel.
        public func accept() async throws -> SecureChannel {
            var hs = handshake
            let m2 = try hs.writeMessage()
            try await SecureChannel.writeRaw(connection, m2)
            return SecureChannel(connection: connection, split: try hs.split())
        }
    }

    /// Reads the mode byte and message 1. `psk` is asked for only in pairing mode and may return
    /// nil to refuse (no open offer), in which case this throws before reading the message.
    public static func accept(_ connection: any ByteStream, staticKey: Curve25519.KeyAgreement.PrivateKey,
                              psk: @Sendable (ChannelMode) async -> Data?,
                              timeout: Duration = .seconds(10)) async throws -> Pending {
        let guardTask = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { connection.cancel() }
        }
        defer { guardTask.cancel() }
        let first = try await readRaw(connection)
        guard let modeByte = first.first, let mode = ChannelMode(rawValue: modeByte) else { throw RemoteError.badFrame }
        var key: Data?
        if mode == .pairing {
            key = await psk(mode)
            if key == nil { throw RemoteError.pairingRejected("no open offer") }
        }
        var hs = try NoiseHandshake(pattern: mode.pattern, initiator: false, prologue: mode.prologue(), staticKey: staticKey, psk: key)
        let payload: Data
        do { payload = try hs.readMessage(Data(first.dropFirst())) } catch { throw RemoteError.handshakeFailed }
        guard let rs = hs.remoteStaticKey else { throw RemoteError.handshakeFailed }
        return Pending(handshake: hs, mode: mode, remoteStatic: rs, payload: payload, connection: connection)
    }

    // MARK: Transport

    /// Sends one logical message. Records are queued on the connection in order, so concurrent
    /// callers never reorder nonces and bytes.
    public func send(_ message: Data) async throws {
        guard message.count <= Self.maxMessage else { throw RemoteError.frameTooLarge }
        var offset = 0
        // One buffer for every record of the message (length, ciphertext, tag), written once.
        var out = Data()
        out.reserveCapacity(message.count + (message.count / Self.maxChunk + 1) * 24)
        var record = Data()
        repeat {
            let end = min(offset + Self.maxChunk, message.count)
            let more = end < message.count
            record.removeAll(keepingCapacity: true)
            record.append(more ? 1 : 0)
            record.append(message[offset..<end])
            let ct = try sendState.encrypt(ad: Data(), record)
            var len = UInt32(ct.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(ct)
            offset = end
        } while offset < message.count
        try await connection.write(out)
    }

    public func send(_ frame: RemoteFrame) async throws {
        try await send(try frame.encode())
    }

    /// Reads and reassembles the next logical message.
    public func receive() async throws -> Data {
        var assembled = Data()
        while true {
            let ct = try await Self.readRaw(connection)
            let record = try receiveState.decrypt(ad: Data(), ct)
            recordClock.withLock { $0 = .now }
            guard let flag = record.first else { throw RemoteError.badFrame }
            assembled += record.dropFirst()
            guard assembled.count <= Self.maxMessage else { throw RemoteError.frameTooLarge }
            if flag == 0 { return assembled }
        }
    }

    public func receiveFrame() async throws -> RemoteFrame {
        try RemoteFrame.decode(try await receive())
    }

    public nonisolated func close() { connection.cancel() }
}
