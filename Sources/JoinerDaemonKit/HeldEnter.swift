import Foundation
import JoinerProtocol

/// The Enter after a pasted message, held while something other than the composer has the agent's
/// screen. Enter goes slightly after the paste so the TUI does not fold it into the paste. If a card
/// or menu opened in between, Enter would answer it, so it waits for the agent to be back at its
/// composer. If a person typed in the terminal meanwhile, they are editing the text, so it is dropped.
struct HeldEnter {
    /// How long a held Enter waits before the message counts as not delivered.
    static let holdLimit: TimeInterval = 120
    /// The session as it was right after the paste.
    var pasted: Daemon.KeyEpoch
    var pastedAt: Date
    /// Answer keys typed meanwhile: not before they have reached the menu they answer.
    var notBefore: Date = .distantPast
    var expiry: DispatchWorkItem

    /// What to do with the Enter now.
    enum Verdict: Equatable {
        case send
        /// Something has the screen: wait for the composer.
        case hold(String)
        /// A person typed: they are editing the message.
        case drop(String)
    }

    /// States in which the composer takes keys: turn boundaries don't matter, the text sits in the
    /// composer either way (found live: a message sent just as a turn ended lost its Enter).
    static let composerStates: Set<SessionState> = [.working, .done, .ready, .starting]

    /// `menuOnScreen`: a permission or question prompt is up (a held hook, or the program reports `blocked`).
    static func verdict(pasted: Daemon.KeyEpoch, now: Daemon.KeyEpoch, menuOnScreen: Bool) -> Verdict {
        let moved = now.changes(since: pasted)
        if now.typedAt != pasted.typedAt { return .drop("someone typed in the terminal: \(moved)") }
        if menuOnScreen { return .hold("a prompt is on screen; \(moved)") }
        // Notification cards (`.idle`) don't take keys; every other card stands for a prompt.
        if now.attention.values.contains(where: { $0 != .idle }) { return .hold("a card is open: \(moved)") }
        guard let state = now.state, composerStates.contains(state) else { return .hold("not at the composer: \(moved)") }
        return .send
    }
}

extension Daemon {
    /// The delay between a paste and its Enter.
    static let enterDelay: TimeInterval = 0.15
    static let enterKey = Data("\r".utf8)

    /// Pastes a message, then sends its Enter a moment later, or holds it (`HeldEnter`).
    func pasteThenEnter(_ paste: Data, into l: LiveSession) {
        let sid = l.id
        // An Enter still held for an earlier paste: this paste's Enter submits both.
        releaseHeldEnter(sid)
        if !l.exited { l.writer.write(paste) }
        let pasted = keyEpoch(sid)
        let pastedAt = Date()
        promptSync[sid, default: PromptSyncState()].ownKeysUntil = pastedAt.addingTimeInterval(Self.enterDelay + 0.5)
        queue.asyncAfter(deadline: .now() + Self.enterDelay) { [weak self] in
            self?.enterDue(sid, pasted: pasted, pastedAt: pastedAt)
        }
    }

    private func enterVerdict(_ sid: SessionID, pasted: KeyEpoch) -> HeldEnter.Verdict {
        let menu = permissions.covers(sid) || status.sessions[sid]?.oscBlocked == true
        return HeldEnter.verdict(pasted: pasted, now: keyEpoch(sid), menuOnScreen: menu)
    }

    private func enterDue(_ sid: SessionID, pasted: KeyEpoch, pastedAt: Date) {
        guard let l = live[sid], !l.exited else { return }
        switch enterVerdict(sid, pasted: pasted) {
        case .send:
            l.writer.write(Self.enterKey)
        case .drop(let why):
            log("session \(sid): dropped the Enter after a pasted message, \(why)")
        case .hold(let why):
            log("session \(sid): holding the Enter after a pasted message until the agent is back at its prompt (\(why))")
            releaseHeldEnter(sid)
            let expiry = DispatchWorkItem { [weak self] in self?.heldEnterExpired(sid, pastedAt: pastedAt) }
            status.sessions[sid, default: SessionStatusState()].heldEnter = HeldEnter(pasted: pasted, pastedAt: pastedAt, expiry: expiry)
            queue.asyncAfter(deadline: .now() + enterHoldLimit, execute: expiry)
        }
    }

    /// From the hook and status paths: sends a held Enter once the agent is back at its composer.
    func retryHeldEnter(_ sid: SessionID) {
        guard let held = status.sessions[sid]?.heldEnter, Date() >= held.notBefore else { return }
        guard let l = live[sid], !l.exited else { releaseHeldEnter(sid); return }
        switch enterVerdict(sid, pasted: held.pasted) {
        case .send:
            releaseHeldEnter(sid)
            l.writer.write(Self.enterKey)
            log("session \(sid): sent the held Enter, the agent is back at its prompt")
            watchDelivery(sid)
        case .drop(let why):
            releaseHeldEnter(sid)
            log("session \(sid): dropped the held Enter, \(why)")
        case .hold:
            break
        }
    }

    private func releaseHeldEnter(_ sid: SessionID) {
        status.sessions[sid]?.heldEnter?.expiry.cancel()
        status.sessions[sid]?.heldEnter = nil
    }

    private func heldEnterExpired(_ sid: SessionID, pastedAt: Date) {
        guard status.sessions[sid]?.heldEnter?.pastedAt == pastedAt else { return }
        status.sessions[sid]?.heldEnter = nil
        log("session \(sid): dropped the held Enter after \(Int(enterHoldLimit)) s, the agent never got back to its prompt")
        // Its message was followed from the moment it was typed (`followDelivery`, just after the paste).
        let lost = deliveries.expire(sessionID: sid, sentBy: pastedAt.addingTimeInterval(1),
                                     reason: DeliveryTracker.notTakenReason, now: Date())
        for d in lost { broadcast(.messageDelivery(d)) }
        if !lost.isEmpty { log("session \(sid.prefix(8)): \(lost.count) message(s) not delivered (Enter held too long)") }
    }
}
