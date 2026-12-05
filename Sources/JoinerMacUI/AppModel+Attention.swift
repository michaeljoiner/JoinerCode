import Foundation
import JoinerProtocol

// Which attention items the Mac shows as "needs you".
//
// A usage limit is information, not a demand: the daemon no longer raises an item for it (the state
// is `.rateLimited` and rows show the reset quietly), and items an older daemon still raises with
// kind `.limit` are not shown, counted or notified. What a limited or failed agent still raises (an
// error, a menu in the terminal) can be dismissed from the Overview, the project banner and the
// notification; the dismissal holds until the session's state changes.

extension AppModel {
    /// Shown and counted: not a limit notice, and not dismissed in the session's current state.
    nonisolated static func attentionShows(_ a: Attention, state: SessionState?,
                                           dismissed: [AttentionID: SessionState]) -> Bool {
        guard a.kind != .limit else { return false }
        guard let at = dismissed[a.id] else { return true }
        return at != state
    }

    /// Items that ask nothing the agent waits on: errors, limit notices, and anything on an agent
    /// that is held by its usage limit. Permission prompts and questions on a working agent are not.
    /// "Waiting on a prompt in the terminal" has nothing to answer here and is read off the screen, so
    /// it can be wrong: it can be dismissed too.
    nonisolated static func attentionDismissable(_ a: Attention, session: Session?) -> Bool {
        a.kind == .limit || a.kind == .error || a.isTerminalOnly
            || session?.state == .rateLimited || session?.usageLimit != nil
    }

    func attentionShows(_ a: Attention) -> Bool {
        Self.attentionShows(a, state: store.session(a.sessionID)?.state, dismissed: dismissedAttention)
    }

    /// The session's open item as the Mac shows it (nil when none, a limit notice or dismissed). What
    /// blocks the agent comes first: an idle note raised earlier must not hide a permission or
    /// question raised after it.
    func attention(for sessionID: SessionID) -> Attention? {
        Self.blockingFirst(store.attention.filter { $0.sessionID == sessionID && attentionShows($0) })
    }

    /// How many items the Mac shows for the session.
    func attentionCount(for sessionID: SessionID) -> Int {
        store.attention.count { $0.sessionID == sessionID && attentionShows($0) }
    }

    nonisolated static func blockingFirst(_ items: [Attention]) -> Attention? {
        items.first { $0.kind != .idle } ?? items.first
    }

    /// Every item the Mac shows, in the store's order.
    var visibleAttention: [Attention] { store.attention.filter(attentionShows) }

    func isDismissable(_ a: Attention) -> Bool { Self.attentionDismissable(a, session: store.session(a.sessionID)) }

    /// Hides the item until the session's state changes. Only for dismissable items.
    func dismiss(_ a: Attention) {
        guard isDismissable(a), let state = store.session(a.sessionID)?.state else { return }
        dismissedAttention[a.id] = state
        notifications.clear(a.id)
        rebuildRows()
        notifications.setBadge(attentionCount)
    }

    /// Text for a card that takes none of its own: typed into the agent's terminal as it is, then
    /// Return. The prompt on screen decides what it means.
    func typeIntoTerminal(_ a: Attention, text: String) {
        send(sequence: [.sendInput(sessionID: a.sessionID, text: text), .sendInput(sessionID: a.sessionID, text: "\r")])
    }

    /// Drops dismissals whose item went away or whose session moved to another state.
    func pruneDismissals() {
        if cardFocus != nil || !collapsedAttention.isEmpty {
            let open = Set(store.attention.map(\.id))
            if let f = cardFocus, !open.contains(f) { cardFocus = nil }
            if !collapsedAttention.isSubset(of: open) { collapsedAttention.formIntersection(open) }
        }
        guard !dismissedAttention.isEmpty else { return }
        let open = Set(store.attention.map(\.id))
        let kept = dismissedAttention.filter { id, state in
            open.contains(id) && store.attention.first(where: { $0.id == id }).flatMap { store.session($0.sessionID)?.state } == state
        }
        if kept.count != dismissedAttention.count { dismissedAttention = kept }
    }
}
