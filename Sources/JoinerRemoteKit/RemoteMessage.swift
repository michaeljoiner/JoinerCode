import Foundation
import JoinerProtocol

// Inner frames carried inside the encrypted channel. The first byte is the type:
//   0x01 JSON `RemoteMessage`
//   0x02 terminal bytes: one length byte, the session id (UTF-8), then the payload
//   0x03 either of the above, deflated (FramePacking.swift)

public struct RemoteResume: Codable, Sendable, Hashable {
    public var runID: String
    public var seq: UInt64
    public init(runID: String, seq: UInt64) { self.runID = runID; self.seq = seq }
}

public struct RemoteHello: Codable, Sendable {
    public var wireVersion: Int
    public var appVersion: String
    public var resume: RemoteResume?
    /// Frame encodings this phone can read besides the plain ones (`deflate`). Nil from older builds.
    public var accepts: [String]?
    /// Packed frames (`RemoteFrame.packed`).
    public static let deflate = "deflate"
    public init(wireVersion: Int = JoinerWire.version, appVersion: String, resume: RemoteResume? = nil, accepts: [String]? = nil) {
        self.wireVersion = wireVersion; self.appVersion = appVersion; self.resume = resume; self.accepts = accepts
    }
}

public struct RemoteWelcome: Codable, Sendable {
    public var wireVersion: Int
    /// Changes every time the Mac's gateway starts. Sequence numbers only mean something within a run.
    public var runID: String
    /// True when the events after the phone's last sequence follow; false when a fresh snapshot follows.
    public var resumed: Bool
    public var readOnly: Bool
    /// `DaemonFeature` strings from the Mac daemon's latest welcome, as the gateway saw it. Nil when the
    /// gateway has not seen one yet (a later welcome on the open link carries them) and from older Macs.
    public var features: [String]?
    public init(wireVersion: Int = JoinerWire.version, runID: String, resumed: Bool, readOnly: Bool, features: [String]? = nil) {
        self.wireVersion = wireVersion; self.runID = runID; self.resumed = resumed; self.readOnly = readOnly
        self.features = features
    }
}

public enum RemoteMessage: Codable, Sendable {
    case hello(RemoteHello)
    case welcome(RemoteWelcome)
    /// Mac to phone. `seq` 0 means unsequenced (replies): not replayed after a reconnect.
    case event(seq: UInt64, event: ServerEvent)
    case command(CommandEnvelope)
    case attach(sessionID: String)
    case detach(sessionID: String)
    case attachFailed(sessionID: String, reason: String)
    case registerPush(token: Data, environment: String)
    case pushRegistered
    case ping(id: UInt64)
    case pong(id: UInt64)
    /// Phone to Mac right after the pairing handshake; proves the phone knew the pairing secret.
    case pairingProof
    case pairingAccepted(deviceID: String, pushKey: Data)
    case pairingRejected(reason: String)
    case error(String)
}

public extension RemoteMessage {
    /// The reason in the `.error` the Mac sends, in place of a welcome, to a device key it doesn't know
    /// (never paired, or revoked). A phone can tell this apart from a timeout or a dropped connection.
    static let notPairedReason = "not paired"
}

/// The Mac refused to stream a session to this phone.
public struct RemoteAttachFailure: Sendable, Hashable {
    public var sessionID: String
    /// "limit" (too many terminals open on this phone), "ended", or another short reason from the Mac.
    public var reason: String
    public init(sessionID: String, reason: String) { self.sessionID = sessionID; self.reason = reason }
}

public enum RemoteFrame: Sendable {
    case message(RemoteMessage)
    case terminal(sessionID: String, bytes: Data)

    public static let jsonType: UInt8 = 0x01
    public static let terminalType: UInt8 = 0x02

    public func encode() throws -> Data {
        switch self {
        case .message(let m):
            return Data([Self.jsonType]) + (try JoinerWire.encoder.encode(m))
        case .terminal(let sid, let bytes):
            let id = Data(sid.utf8)
            guard id.count <= 255 else { throw RemoteError.badFrame }
            return Data([Self.terminalType, UInt8(id.count)]) + id + bytes
        }
    }

    public static func decode(_ data: Data) throws -> RemoteFrame {
        guard let type = data.first else { throw RemoteError.badFrame }
        let body = data.dropFirst()
        switch type {
        case jsonType:
            return .message(try JoinerWire.decoder.decode(RemoteMessage.self, from: Data(body)))
        case terminalType:
            guard let n = body.first.map(Int.init), body.count >= 1 + n else { throw RemoteError.badFrame }
            let idBytes = body.dropFirst().prefix(n)
            return .terminal(sessionID: String(decoding: idBytes, as: UTF8.self), bytes: Data(body.dropFirst(1 + n)))
        default:
            throw RemoteError.badFrame
        }
    }

    /// The sequence number of an event message whose body did not decode (for example an event case
    /// this build doesn't know). The receiver advances past it, so a replay never sends it again.
    public static func peekEventSeq(_ data: Data) -> UInt64? {
        struct Probe: Decodable { struct Event: Decodable { var seq: UInt64 }; var event: Event? }
        guard data.first == jsonType else { return nil }
        return (try? JoinerWire.decoder.decode(Probe.self, from: Data(data.dropFirst())))?.event?.seq
    }

    /// The request id of a command message whose command did not decode, so it can still be answered.
    public static func peekCommandRequestID(_ data: Data) -> String? {
        struct Probe: Decodable {
            struct Wrapped: Decodable { struct Envelope: Decodable { var requestID: String }; var _0: Envelope }
            var command: Wrapped?
        }
        guard data.first == jsonType else { return nil }
        return (try? JoinerWire.decoder.decode(Probe.self, from: Data(data.dropFirst())))?.command?._0.requestID
    }
}

public enum RemoteError: Error, Sendable, Equatable, CustomStringConvertible {
    case badFrame
    case frameTooLarge
    case connectionClosed
    case notConnected
    case timedOut
    case handshakeFailed
    case pairingRejected(String)
    case pairingExpired
    case invalidPayload
    case cancelled
    /// The Mac answered but doesn't know this device: it was revoked or never paired.
    case notPaired

    public var description: String {
        switch self {
        case .badFrame: "malformed frame"
        case .frameTooLarge: "frame too large"
        case .connectionClosed: "the Mac closed the connection"
        case .notConnected: "not connected to the Mac"
        case .timedOut: "timed out"
        case .handshakeFailed: "secure handshake failed"
        case .pairingRejected(let r): "pairing rejected: \(r)"
        case .pairingExpired: "the pairing code expired"
        case .invalidPayload: "not a JoinerCode pairing code"
        case .cancelled: "cancelled"
        case .notPaired: "this phone is no longer paired with the Mac"
        }
    }
}
