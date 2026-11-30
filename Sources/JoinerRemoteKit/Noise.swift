import Foundation
import CryptoKit

// Noise protocol framework (revision 34) for the two handshakes JoinerCode uses, built on CryptoKit only:
//   Noise_IK_25519_ChaChaPoly_SHA256       normal connections, the phone knows the Mac's static key
//   Noise_IKpsk2_25519_ChaChaPoly_SHA256   pairing, with the 32-byte pairing secret as the PSK

public enum NoiseError: Error, Sendable, Equatable {
    case malformedMessage
    case decryptFailed
    case nonceExhausted
    case wrongState
    case missingKey
    case badKey
}

public enum NoisePattern: Sendable, Equatable {
    case ik
    case ikPsk2

    public var protocolName: String {
        switch self {
        case .ik: "Noise_IK_25519_ChaChaPoly_SHA256"
        case .ikPsk2: "Noise_IKpsk2_25519_ChaChaPoly_SHA256"
        }
    }

    var usesPSK: Bool { self == .ikPsk2 }

    enum Token { case e, s, ee, es, se, ss, psk }

    /// Message patterns after the pre-message `<- s`. Even indexes are written by the initiator.
    var messages: [[Token]] {
        switch self {
        case .ik: [[.e, .es, .s, .ss], [.e, .ee, .se]]
        case .ikPsk2: [[.e, .es, .s, .ss], [.e, .ee, .se, .psk]]
        }
    }
}

struct NoiseCipherState: Sendable {
    private var key: SymmetricKey?
    private(set) var nonce: UInt64 = 0

    init(key: SymmetricKey? = nil) { self.key = key }

    var hasKey: Bool { key != nil }

    mutating func setKey(_ k: SymmetricKey) { key = k; nonce = 0 }

    private func makeNonce() throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: nonce.littleEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    mutating func encrypt(ad: Data, _ plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        guard nonce != UInt64.max else { throw NoiseError.nonceExhausted }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: makeNonce(), authenticating: ad)
        nonce += 1
        return box.ciphertext + box.tag
    }

    mutating func decrypt(ad: Data, _ ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce != UInt64.max else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= 16 else { throw NoiseError.decryptFailed }
        let body = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: makeNonce(), ciphertext: body, tag: tag)
            let out = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonce += 1
            return out
        } catch {
            throw NoiseError.decryptFailed
        }
    }
}

struct NoiseSymmetricState: Sendable {
    private(set) var ck: Data
    private(set) var h: Data
    var cipher = NoiseCipherState()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        if name.count <= 32 {
            h = name + Data(count: 32 - name.count)
        } else {
            h = Data(SHA256.hash(data: name))
        }
        ck = h
    }

    private static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Noise HKDF with three outputs (callers use the first two or three).
    private static func hkdf(_ ck: Data, _ ikm: Data) -> (Data, Data, Data) {
        let temp = hmac(ck, ikm)
        let o1 = hmac(temp, Data([0x01]))
        let o2 = hmac(temp, o1 + Data([0x02]))
        let o3 = hmac(temp, o2 + Data([0x03]))
        return (o1, o2, o3)
    }

    mutating func mixHash(_ data: Data) {
        h = Data(SHA256.hash(data: h + data))
    }

    mutating func mixKey(_ ikm: Data) {
        let (c, k, _) = Self.hkdf(ck, ikm)
        ck = c
        cipher.setKey(SymmetricKey(data: k))
    }

    mutating func mixKeyAndHash(_ ikm: Data) {
        let (c, t, k) = Self.hkdf(ck, ikm)
        ck = c
        mixHash(t)
        cipher.setKey(SymmetricKey(data: k))
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ct = try cipher.encrypt(ad: h, plaintext)
        mixHash(ct)
        return ct
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let pt = try cipher.decrypt(ad: h, ciphertext)
        mixHash(ciphertext)
        return pt
    }

    func split() -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2, _) = Self.hkdf(ck, Data())
        return (NoiseCipherState(key: SymmetricKey(data: k1)), NoiseCipherState(key: SymmetricKey(data: k2)))
    }
}

/// The two transport cipher states and the handshake hash once a handshake completes.
public struct NoiseSplit: Sendable {
    var send: NoiseCipherState
    var receive: NoiseCipherState
    /// Handshake hash: identical on both ends, used for the pairing code.
    public let handshakeHash: Data
    public let remoteStatic: Data
}

/// One handshake. Not thread safe: drive it from a single task.
public struct NoiseHandshake: Sendable {
    public let pattern: NoisePattern
    public let isInitiator: Bool
    private var symmetric: NoiseSymmetricState
    private let s: Curve25519.KeyAgreement.PrivateKey
    private var e: Curve25519.KeyAgreement.PrivateKey?
    private var rs: Curve25519.KeyAgreement.PublicKey?
    private var re: Curve25519.KeyAgreement.PublicKey?
    private let psk: Data?
    private var index = 0
    private let fixedEphemeral: Curve25519.KeyAgreement.PrivateKey?

    /// - Parameters:
    ///   - remoteStatic: the responder's static public key; required for the initiator (IK pre-message).
    ///   - psk: 32 bytes, required for `.ikPsk2`.
    ///   - ephemeral: fixed ephemeral key, for test vectors only.
    public init(pattern: NoisePattern, initiator: Bool, prologue: Data, staticKey: Curve25519.KeyAgreement.PrivateKey,
                remoteStatic: Data? = nil, psk: Data? = nil, ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil) throws {
        self.pattern = pattern
        isInitiator = initiator
        s = staticKey
        fixedEphemeral = ephemeral
        if pattern.usesPSK {
            guard let psk, psk.count == 32 else { throw NoiseError.missingKey }
        }
        self.psk = psk
        symmetric = NoiseSymmetricState(protocolName: pattern.protocolName)
        symmetric.mixHash(prologue)
        if initiator {
            guard let remoteStatic, let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteStatic) else {
                throw NoiseError.missingKey
            }
            rs = key
            symmetric.mixHash(remoteStatic)
        } else {
            symmetric.mixHash(staticKey.publicKey.rawRepresentation)
        }
    }

    public var isComplete: Bool { index >= pattern.messages.count }
    public var handshakeHash: Data { symmetric.h }
    public var remoteStaticKey: Data? { rs?.rawRepresentation }

    private static func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        do {
            let secret = try priv.sharedSecretFromKeyAgreement(with: pub)
            return secret.withUnsafeBytes { Data($0) }
        } catch { throw NoiseError.badKey }
    }

    private var myTurn: Bool { (index % 2 == 0) == isInitiator }

    public mutating func writeMessage(payload: Data = Data()) throws -> Data {
        guard !isComplete, myTurn else { throw NoiseError.wrongState }
        var out = Data()
        for token in pattern.messages[index] {
            switch token {
            case .e:
                let key = fixedEphemeral ?? Curve25519.KeyAgreement.PrivateKey()
                e = key
                let pub = key.publicKey.rawRepresentation
                out += pub
                symmetric.mixHash(pub)
                if pattern.usesPSK { symmetric.mixKey(pub) }
            case .s:
                out += try symmetric.encryptAndHash(s.publicKey.rawRepresentation)
            case .ee:
                guard let e, let re else { throw NoiseError.missingKey }
                symmetric.mixKey(try Self.dh(e, re))
            case .es:
                if isInitiator {
                    guard let e, let rs else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(e, rs))
                } else {
                    guard let re else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(s, re))
                }
            case .se:
                if isInitiator {
                    guard let re else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(s, re))
                } else {
                    guard let e, let rs else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(e, rs))
                }
            case .ss:
                guard let rs else { throw NoiseError.missingKey }
                symmetric.mixKey(try Self.dh(s, rs))
            case .psk:
                guard let psk else { throw NoiseError.missingKey }
                symmetric.mixKeyAndHash(psk)
            }
        }
        out += try symmetric.encryptAndHash(payload)
        index += 1
        return out
    }

    public mutating func readMessage(_ message: Data) throws -> Data {
        guard !isComplete, !myTurn else { throw NoiseError.wrongState }
        var rest = Data(message)
        func take(_ n: Int) throws -> Data {
            guard rest.count >= n else { throw NoiseError.malformedMessage }
            let d = Data(rest.prefix(n))
            rest = Data(rest.dropFirst(n))
            return d
        }
        for token in pattern.messages[index] {
            switch token {
            case .e:
                let raw = try take(32)
                guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw) else { throw NoiseError.badKey }
                re = key
                symmetric.mixHash(raw)
                if pattern.usesPSK { symmetric.mixKey(raw) }
            case .s:
                let raw = try take(symmetric.cipher.hasKey ? 48 : 32)
                let plain = try symmetric.decryptAndHash(raw)
                guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: plain) else { throw NoiseError.badKey }
                rs = key
            case .ee:
                guard let e, let re else { throw NoiseError.missingKey }
                symmetric.mixKey(try Self.dh(e, re))
            case .es:
                if isInitiator {
                    guard let e, let rs else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(e, rs))
                } else {
                    guard let re else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(s, re))
                }
            case .se:
                if isInitiator {
                    guard let re else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(s, re))
                } else {
                    guard let e, let rs else { throw NoiseError.missingKey }
                    symmetric.mixKey(try Self.dh(e, rs))
                }
            case .ss:
                guard let rs else { throw NoiseError.missingKey }
                symmetric.mixKey(try Self.dh(s, rs))
            case .psk:
                guard let psk else { throw NoiseError.missingKey }
                symmetric.mixKeyAndHash(psk)
            }
        }
        let payload = try symmetric.decryptAndHash(rest)
        index += 1
        return payload
    }

    /// Call once `isComplete`.
    public func split() throws -> NoiseSplit {
        guard isComplete, let rs else { throw NoiseError.wrongState }
        let (c1, c2) = symmetric.split()
        return NoiseSplit(send: isInitiator ? c1 : c2, receive: isInitiator ? c2 : c1,
                          handshakeHash: symmetric.h, remoteStatic: rs.rawRepresentation)
    }
}
