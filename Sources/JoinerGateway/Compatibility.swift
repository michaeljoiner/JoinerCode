import Foundation
import JoinerProtocol

/// What a connected phone build can decode, from the app version in its `RemoteHello`.
///
/// Phone builds before 1.1 decode `SessionState` strictly, so an event carrying a state they don't
/// know (`.ready`) fails to decode and the whole frame is lost: a snapshot with one ready agent
/// would leave the phone empty. For those builds the gateway rewrites such states to the nearest
/// one they know before sending. Newer builds decode unknown states themselves.
struct ClientCompatibility: Sendable, Equatable {
    /// First phone version that knows `SessionState.ready`.
    static let readyStateVersion = [1, 1]

    let knowsReadyState: Bool

    init(appVersion: String) {
        knowsReadyState = Self.compare(Self.parse(appVersion), Self.readyStateVersion) >= 0
    }

    /// Current builds; also what the Mac app and tests use when they don't care.
    static let current = ClientCompatibility(appVersion: "\(readyStateVersion[0]).\(readyStateVersion[1])")

    var needsRewrite: Bool { !knowsReadyState }

    /// "1.1.0" -> [1, 1, 0]. Stops at the first part that isn't a number ("1.2b3" -> [1]); an
    /// unreadable version ("0", "") counts as the oldest.
    static func parse(_ version: String) -> [Int] {
        var out: [Int] = []
        for part in version.split(separator: ".") {
            guard let n = Int(part.trimmingCharacters(in: .whitespaces)) else { break }
            out.append(n)
        }
        return out
    }

    static func compare(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// The event as an older build can decode it, or nil when it needs no change.
    static func legacy(_ event: ServerEvent) -> ServerEvent? {
        switch event {
        case .sessionUpserted(var s):
            guard let state = legacyState(s.state) else { return nil }
            s.state = state
            return .sessionUpserted(s)
        case .snapshot(var full):
            guard full.sessions.contains(where: { legacyState($0.state) != nil }) else { return nil }
            full.sessions = full.sessions.map { var s = $0; s.state = legacyState(s.state) ?? s.state; return s }
            return .snapshot(full)
        default:
            return nil
        }
    }

    /// States older builds don't know, mapped to the closest one they do.
    static func legacyState(_ state: SessionState) -> SessionState? {
        switch state {
        // Launched and waiting for its first prompt: before `.ready` existed this was `.starting`.
        case .ready: .starting
        default: nil
        }
    }
}
