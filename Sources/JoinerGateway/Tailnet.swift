import Foundation
import JoinerProtocol
import JoinerRemoteKit

/// The Mac's own node on the tailnet. The real one is `EmbeddedTailnet`; tests supply fakes.
public protocol TailnetNode: Sendable {
    /// Begins bringing the node up (idempotent). `onStatus` fires on every change; `onConnection`
    /// hands over each accepted connection to the gateway.
    func start(port: UInt16, onStatus: @escaping @Sendable (RemoteNetworkStatus) -> Void,
               onConnection: @escaping @Sendable (any ByteStream) -> Void)
    func stop()
    var status: RemoteNetworkStatus { get }
}

/// Pure pieces of the node's state tracking, kept apart from the C API so they can be tested.
enum TailnetParsing {
    /// What one line of the IPN notification bus can tell us.
    struct BusEvent: Equatable {
        var state: Int?
        var browseURL: String?
        var error: String?
    }

    static func busEvent(_ line: Data) -> BusEvent? {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        var e = BusEvent()
        e.state = obj["State"] as? Int
        if let u = obj["BrowseToURL"] as? String, !u.isEmpty { e.browseURL = u }
        if let m = obj["ErrMessage"] as? String, !m.isEmpty { e.error = m }
        return e
    }

    /// Own MagicDNS name (no trailing dot) and tailnet addresses from `tailscale_status_json`.
    static func selfInfo(_ json: Data) -> (dnsName: String?, addresses: [String]) {
        guard let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return (nil, []) }
        let me = obj["Self"] as? [String: Any]
        var name = me?["DNSName"] as? String
        if name?.hasSuffix(".") == true { name?.removeLast() }
        let ips = (me?["TailscaleIPs"] as? [String]) ?? (obj["TailscaleIPs"] as? [String]) ?? []
        return (name?.isEmpty == true ? nil : name, ips)
    }

    /// The Tailscale user this Mac's node belongs to, from `tailscale_status_json`.
    static func selfUserID(_ json: Data) -> Int64? {
        guard let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let me = obj["Self"] as? [String: Any] else { return nil }
        return (me["UserID"] as? NSNumber)?.int64Value
    }

    /// The user a connecting node belongs to, from the LocalAPI `whois` answer. A tagged device or a
    /// node shared in from someone else's tailnet reports a different user than this Mac's.
    static func whoisUserID(_ json: Data) -> Int64? {
        guard let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        if let id = ((obj["UserProfile"] as? [String: Any])?["ID"] as? NSNumber)?.int64Value { return id }
        return ((obj["Node"] as? [String: Any])?["User"] as? NSNumber)?.int64Value
    }

    /// Only devices signed in as the Mac's own Tailscale user may reach the gateway. Unknown on either
    /// side refuses: the Noise handshake would still stop a stranger, this keeps them off the port.
    static func admits(peer: Int64?, owner: Int64?) -> Bool {
        guard let peer, let owner else { return false }
        return peer == owner
    }

    /// Tracks bus events and produces the status the Mac app shows.
    struct Tracker: Equatable {
        var state: Int?
        var loginURL: String?
        var error: String?
        var dnsName: String?
        var addresses: [String] = []

        mutating func apply(_ e: BusEvent) {
            if let s = e.state {
                state = s
                if s != 2 { loginURL = nil }
            }
            if let u = e.browseURL { loginURL = u }
            if let m = e.error { error = m }
        }

        var status: RemoteNetworkStatus {
            switch state {
            case 2:
                return RemoteNetworkStatus(state: .needsLogin, loginURL: loginURL)
            case 6 where !addresses.isEmpty:
                return RemoteNetworkStatus(state: .running, dnsName: dnsName, addresses: addresses)
            case 3:
                return RemoteNetworkStatus(state: .failed, message: "This Mac needs approval in the Tailscale admin console.")
            default:
                if let error { return RemoteNetworkStatus(state: .starting, message: error) }
                return RemoteNetworkStatus(state: .starting)
            }
        }
    }

    /// Hosts a pairing offer lists: the MagicDNS name first, then the addresses (IPv4 before IPv6).
    static func offerHosts(_ s: RemoteNetworkStatus) -> [String] {
        guard s.state == .running else { return [] }
        let v4 = s.addresses.filter { !$0.contains(":") }
        return (s.dnsName.map { [$0] } ?? []) + v4
    }
}
