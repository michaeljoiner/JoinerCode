import Foundation

/// Who may drive which app: the owner's per-session approvals and one lease per app, so two agents never
/// type into the same app at once. Pure bookkeeping, owned by `CUEngine`.
///
/// Approvals last for the agent's session, as in Claude Code's own computer use. An owner's Stop takes the
/// lease and the approval away, so the agent has to ask again.
public struct CUControl: Sendable {
    public enum Decision: Sendable, Equatable { case allowed, denied, unasked }
    public enum Acquire: Sendable, Equatable {
        case acquired(fresh: Bool)
        case heldBy(session: String)
        case notApproved
    }

    public struct Lease: Sendable, Hashable {
        public var app: String
        public var appName: String
        public var session: String
        /// The status card shown while the lease is held, so Stop and release can take it down.
        public var cardID: String?
    }

    private var approvals: [String: [String: Bool]] = [:]
    public private(set) var leases: [String: Lease] = [:]

    public init() {}

    public func decision(session: String, app: String) -> Decision {
        switch approvals[session]?[app] {
        case true?: return .allowed
        case false?: return .denied
        case nil: return .unasked
        }
    }

    public mutating func record(session: String, app: String, allowed: Bool) {
        approvals[session, default: [:]][app] = allowed
    }

    /// Takes the app for `session`. Only a session the owner approved for the app gets it.
    public mutating func acquire(session: String, app: String, appName: String) -> Acquire {
        if let l = leases[app] {
            return l.session == session ? .acquired(fresh: false) : .heldBy(session: l.session)
        }
        guard decision(session: session, app: app) == .allowed else { return .notApproved }
        leases[app] = Lease(app: app, appName: appName, session: session)
        return .acquired(fresh: true)
    }

    public mutating func setCard(_ id: String?, app: String) { leases[app]?.cardID = id }

    public func lease(app: String) -> Lease? { leases[app] }

    /// Releases the session's lease on `app`, or all its leases when nil. The approval stays.
    @discardableResult
    public mutating func release(session: String, app: String? = nil) -> [Lease] {
        let mine = leases.values.filter { $0.session == session && (app == nil || $0.app == app) }
        for l in mine { leases[l.app] = nil }
        return mine
    }

    /// The owner's Stop: drops the lease and the approval for `app`, or for every app when nil.
    @discardableResult
    public mutating func stop(app: String? = nil) -> [Lease] {
        let hit = leases.values.filter { app == nil || $0.app == app }
        for l in hit {
            leases[l.app] = nil
            approvals[l.session]?[l.app] = nil
        }
        return hit
    }

    /// A session ended: everything it had goes.
    @discardableResult
    public mutating func sessionEnded(_ session: String) -> [Lease] {
        approvals[session] = nil
        return release(session: session)
    }
}
