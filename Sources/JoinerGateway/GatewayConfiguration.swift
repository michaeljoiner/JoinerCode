import Foundation
import JoinerProtocol
import JoinerRemoteKit

public struct GatewayConfiguration: Sendable {
    public var port: UInt16 = 7651
    public var daemonSocket: URL = JoinerWire.socketURL()
    /// Device table, APNs config and key live here.
    public var directory: URL = GatewayConfiguration.defaultDirectory()
    /// Where the Mac's static key lives. Nil means a 0600 file in `directory`: a Keychain item would
    /// prompt for access after every rebuild of the ad hoc signed daemon, and a background daemon
    /// can't answer that prompt. Tests inject an in-memory store.
    public var keyStore: (any DeviceKeyStore)?
    /// Nil asks the system for the computer name when an offer is made.
    public var macName: String?
    public var offerLifetime: TimeInterval = 120
    /// How long the owner has to confirm a pairing on the Mac.
    public var pairingConfirmTimeout: TimeInterval = 120
    /// Pairing attempts from one address that never prove the secret, within `pairingFailureWindow`,
    /// before that address may not try again for `pairingSourceBackoff`. Other addresses and the open
    /// offer are unaffected, so nobody can lock the owner out.
    public var maxPairingFailures = 3
    public var pairingFailureWindow: TimeInterval = 60
    public var pairingSourceBackoff: TimeInterval = 60
    /// No longer used: pairing has no global lock. Kept for source compatibility.
    public var pairingLockDuration: TimeInterval = 600
    /// Connections that haven't finished the handshake: how many one address may hold, and how long each gets.
    public var maxUnauthenticatedPerSource = 4
    public var preAuthTimeout: Duration = .seconds(5)
    public var includeLoopback = true
    /// Makes the Mac's tailnet node, given the config directory. The default embeds Tailscale in the
    /// daemon. Return nil for no tailnet (tests, loopback only).
    public var tailnetFactory: (@Sendable (URL, @escaping @Sendable (String) -> Void) -> (any TailnetNode)?)? = { dir, log in
        EmbeddedTailnet(directory: dir, log: log)
    }
    /// How long a pairing offer waits for the node to finish starting.
    public var tailnetSettleTimeout: Duration = .seconds(20)
    /// How long the daemon subscription stays open after the last phone leaves (and no push is set up),
    /// so a quick reconnect can replay missed events.
    public var hubLinger: Duration = .seconds(300)
    public var ringCapacity = 2000
    /// A phone link that sends nothing for this long is closed as half-open. Phones in the foreground
    /// ping every 20 seconds, so this leaves room for several lost pings on a slow relayed connection.
    public var linkIdleTimeout: Duration = .seconds(120)
    /// Replaces the real APNs HTTP call (tests).
    public var apnsSend: APNsSender?
    public var log: @Sendable (String) -> Void = { _ in }

    public init() {}

    public static func defaultDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/JoinerCode/remote")
    }
}
