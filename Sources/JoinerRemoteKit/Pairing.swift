import Foundation
import CryptoKit
import JoinerProtocol

/// What the QR code carries: "JCPAIR1:" + base64url(JSON). Not a URL.
public struct PairingPayload: Sendable, Hashable {
    public let macName: String
    public let macPublicKey: Data
    public let hosts: [String]
    public let port: UInt16
    public let secret: Data
    public let expiresAt: Date
    /// What the computer runs (`HostInfo.mac`, `.windows`, `.linux`). Nil in codes from older Macs,
    /// and then it is a Mac.
    public let os: String?

    public static let prefix = "JCPAIR1:"

    public init(macName: String, macPublicKey: Data, hosts: [String], port: UInt16, secret: Data, expiresAt: Date,
                os: String? = nil) {
        self.macName = macName; self.macPublicKey = macPublicKey; self.hosts = hosts
        self.port = port; self.secret = secret; self.expiresAt = expiresAt; self.os = os
    }

    /// The id this computer gets once paired (`PairedMac.id`).
    public var computerID: String { PairingCode.computerID(publicKey: macPublicKey) }

    private struct Wire: Codable {
        var v: Int
        var name: String
        var key: Data
        var hosts: [String]
        var port: UInt16
        var secret: Data
        var exp: Int
        var os: String?
    }

    public init?(qrString: String) {
        let trimmed = qrString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.prefix),
              let raw = Data(base64URL: String(trimmed.dropFirst(Self.prefix.count))),
              let w = try? JSONDecoder().decode(Wire.self, from: raw),
              w.v == 1, w.key.count == 32, w.secret.count == 32, !w.hosts.isEmpty, w.port > 0
        else { return nil }
        self.init(macName: w.name, macPublicKey: w.key, hosts: w.hosts, port: w.port, secret: w.secret,
                  expiresAt: Date(timeIntervalSince1970: TimeInterval(w.exp)), os: w.os)
    }

    public var qrString: String {
        let w = Wire(v: 1, name: macName, key: macPublicKey, hosts: hosts, port: port, secret: secret,
                     exp: Int(expiresAt.timeIntervalSince1970), os: os)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? enc.encode(w)) ?? Data()
        return Self.prefix + data.base64URL
    }
}

/// Derivations both ends share.
public enum PairingCode {
    /// Six digits from the final handshake hash. Shown on both screens.
    public static func code(handshakeHash: Data) -> String {
        let digest = SHA256.hash(data: Data("JoinerCode pairing code".utf8) + handshakeHash)
        let v = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", v % 1_000_000)
    }

    /// Short display fingerprint of a static public key: four groups of four hex digits.
    public static func fingerprint(_ publicKey: Data) -> String {
        let hex = Data(SHA256.hash(data: publicKey)).prefix(8).hex
        return stride(from: 0, to: hex.count, by: 4).map { i in
            let a = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[a..<hex.index(a, offsetBy: 4)])
        }.joined(separator: " ")
    }

    /// The id a phone keeps a paired computer under (`PairedMac.id`): the fingerprint of its static
    /// public key without spaces, 16 lowercase hex digits. Pushes carry it in the clear (`"c"`), so
    /// both ends must make it here.
    public static func computerID(publicKey: Data) -> String {
        fingerprint(publicKey).replacingOccurrences(of: " ", with: "")
    }
}

/// Sent by the phone inside message 1 of the pairing handshake. Not trusted until the proof arrives.
public struct PairingDeviceInfo: Codable, Sendable {
    public var name: String
    public var model: String?
    public init(name: String, model: String?) { self.name = name; self.model = model }
}

public struct PairedMac: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public var name: String
    public let macPublicKey: Data
    public var hosts: [String]
    public var port: UInt16
    public let deviceID: DeviceID
    /// Key for opening push payloads (`RemotePush.open`).
    public let pushKey: Data
    /// What the computer runs (`HostInfo.mac`, `.windows`, `.linux`). Nil in records saved before this
    /// field, which are all Macs.
    public var platform: String?

    public init(id: String, name: String, macPublicKey: Data, hosts: [String], port: UInt16, deviceID: DeviceID, pushKey: Data,
                platform: String? = nil) {
        self.id = id; self.name = name; self.macPublicKey = macPublicKey; self.hosts = hosts
        self.port = port; self.deviceID = deviceID; self.pushKey = pushKey; self.platform = platform
    }

    /// `platform`, with a missing value read as a Mac.
    public var resolvedPlatform: String { platform ?? HostInfo.mac }
}

/// Phone side of pairing. `start` connects, runs the PSK handshake and sends the proof; `code` is then
/// ready to show. `result` waits for the owner to confirm on the Mac.
public final class PairingSession: Sendable {
    public let code: String
    private let channel: SecureChannel
    private let task: Task<PairedMac, any Error>

    private init(channel: SecureChannel, payload: PairingPayload) {
        self.channel = channel
        code = PairingCode.code(handshakeHash: channel.handshakeHash)
        task = Task {
            while true {
                guard case .message(let m) = try await channel.receiveFrame() else { continue }
                switch m {
                case .pairingAccepted(let deviceID, let pushKey):
                    channel.close()
                    return PairedMac(id: payload.computerID,
                                     name: payload.macName, macPublicKey: payload.macPublicKey, hosts: payload.hosts,
                                     port: payload.port, deviceID: deviceID, pushKey: pushKey, platform: payload.os)
                case .pairingRejected(let reason):
                    channel.close()
                    throw RemoteError.pairingRejected(reason)
                default:
                    continue
                }
            }
        }
    }

    public static func start(_ payload: PairingPayload, deviceName: String, model: String?, keys: DeviceKeyStore,
                             dialer: any RemoteDialer = DirectDialer()) async throws -> PairingSession {
        guard payload.expiresAt > Date() else { throw RemoteError.pairingExpired }
        let key = try keys.loadOrCreateDeviceKey()
        let info = try JSONEncoder().encode(PairingDeviceInfo(name: deviceName, model: model))
        var failure: Error = RemoteError.connectionClosed
        for host in payload.hosts {
            do {
                let conn = try await dialer.connect(host: host, port: payload.port, timeout: .seconds(8))
                do {
                    let channel = try await SecureChannel.connect(conn, mode: .pairing, staticKey: key,
                                                                  macPublicKey: payload.macPublicKey, psk: payload.secret, payload: info)
                    try await channel.send(.message(.pairingProof))
                    return PairingSession(channel: channel, payload: payload)
                } catch {
                    conn.cancel()
                    throw error
                }
            } catch {
                failure = error
            }
        }
        throw failure
    }

    public func result() async throws -> PairedMac {
        try await task.value
    }

    public func cancel() {
        task.cancel()
        channel.close()
    }
}
