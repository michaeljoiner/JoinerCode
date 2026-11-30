import Foundation

// Remote devices (the iPhone app): pairing, the device table and the risk hint the phone uses for
// lock-screen approvals. The secure channel itself lives in JoinerRemoteKit; these are only the
// types the Mac app and the daemon exchange about it.

public typealias DeviceID = String

/// A paired phone (or watch), as shown in the Mac app's Settings > Devices.
public struct DeviceInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: DeviceID
    public var name: String
    /// "iPhone17,1" and the like, when the device reported it.
    public var model: String?
    public var pairedAt: Date
    public var lastSeenAt: Date?
    /// Tailscale address it last connected from.
    public var lastAddress: String?
    /// When true the device may watch but not act (no answers, messages or session control).
    public var readOnly: Bool
    /// The device registered for notifications.
    public var pushEnabled: Bool
    /// Currently connected.
    public var online: Bool

    public init(id: DeviceID, name: String, model: String? = nil, pairedAt: Date = .now, lastSeenAt: Date? = nil,
                lastAddress: String? = nil, readOnly: Bool = false, pushEnabled: Bool = false, online: Bool = false) {
        self.id = id; self.name = name; self.model = model; self.pairedAt = pairedAt; self.lastSeenAt = lastSeenAt
        self.lastAddress = lastAddress; self.readOnly = readOnly; self.pushEnabled = pushEnabled; self.online = online
    }
}

/// A one-time pairing offer for the Mac app to show as a QR code. `qrPayload` carries the pairing
/// secret: show it only in the QR, never log it or put it in a URL.
public struct PairingOffer: Codable, Sendable, Hashable {
    public var qrPayload: String
    public var expiresAt: Date
    /// Addresses the phone will try (Tailscale MagicDNS name and 100.x address).
    public var hosts: [String]
    public var port: UInt16
    /// Short fingerprint of the Mac's static key, for display.
    public var macFingerprint: String
    /// False when no Tailscale address was found; the offer then only works on this Mac (tests).
    public var reachableRemotely: Bool

    public init(qrPayload: String, expiresAt: Date, hosts: [String], port: UInt16, macFingerprint: String,
                reachableRemotely: Bool) {
        self.qrPayload = qrPayload; self.expiresAt = expiresAt; self.hosts = hosts; self.port = port
        self.macFingerprint = macFingerprint; self.reachableRemotely = reachableRemotely
    }
}

/// A phone that scanned the QR and is waiting for the owner to confirm on the Mac. Both screens
/// show `code`; the pairing only completes after `.confirmPairing(accept: true)`.
public struct PairingRequest: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var deviceName: String
    public var model: String?
    /// Six digits derived from the handshake.
    public var code: String
    public var createdAt: Date

    public init(id: String, deviceName: String, model: String? = nil, code: String, createdAt: Date = .now) {
        self.id = id; self.deviceName = deviceName; self.model = model; self.code = code; self.createdAt = createdAt
    }
}

/// How risky approving an attention is, for the phone's lock-screen policy. `low`: read-only work,
/// tests, and builds that write only inside the project. Everything else is `high` and needs
/// Face ID before Allow. Nil means unknown, treated as high.
public enum AttentionRisk: String, Codable, Sendable {
    case low, high
}

/// State of the Mac's own tailnet node (the daemon embeds Tailscale; the Tailscale app is not needed).
/// `loginURL` is a one-time sign-in link: show it only to the owner, never log it.
public struct RemoteNetworkStatus: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable { case starting, needsLogin, running, failed }
    public var state: State
    public var loginURL: String?
    /// MagicDNS name, e.g. "joinercode-mac.tail1234.ts.net".
    public var dnsName: String?
    /// Tailnet addresses (100.x first).
    public var addresses: [String]
    public var message: String?
    /// Set when the paired devices file could not be read, whatever `state` is. Shown as is.
    public var deviceFileProblem: String?

    public init(state: State, loginURL: String? = nil, dnsName: String? = nil, addresses: [String] = [], message: String? = nil,
                deviceFileProblem: String? = nil) {
        self.state = state; self.loginURL = loginURL; self.dnsName = dnsName; self.addresses = addresses; self.message = message
        self.deviceFileProblem = deviceFileProblem
    }
}
