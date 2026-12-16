import Foundation
import JoinerProtocol

// Failure handling for chat sessions.
//
// A failed chat session is an ended session with a card. Its state is `exited`, never `error`, because
// resume (Retry), the terminal handoff and the cut-off logic at load all expect an ended session to be
// `exited`. The card is an `Attention` of kind `error` with `failure` filled. Cards are not saved: after a
// daemon restart the session is an ordinary ended session whose last message says what went wrong.
//
//   did not start   the process exits before any output, or the driver gives up while starting
//   not logged in   one card per account ("auth-<account>"), covering every session waiting on it
//   model refused   the model the session names is not available with this login
//   stopped         mid-turn: restarted once with a note to the agent; a second time inside ten
//                   minutes raises a card. While idle: ended with the reason, no card.

/// Which failures are a login or a model problem, from the words the CLIs use. The strings were collected
/// by running each CLI with an empty config directory (Dec 9, 2026: Claude Code 2.1.341, codex-cli 0.175.0,
/// agy 1.5.27), which fails before any model call and reads nobody's credentials. The model strings could
/// not be collected that way (a CLI without a login fails on the login first); those are the CLIs'
/// documented messages.
enum ChatFailureClassifier {
    /// Lowercased substrings, by harness. `"*"` applies to every harness.
    static let auth: [HarnessID: [String]] = [
        // Collected: `result` "Not logged in · Please run /login", `api_error` "no_credential",
        // and the assistant line's `error` "authentication_failed".
        "claude": ["not logged in", "please run /login", "no_credential", "authentication_failed",
                   "invalid api key", "oauth token has expired", "oauth token revoked", "authentication_error"],
        // Collected: "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header".
        "codex": ["401 unauthorized", "missing bearer", "codex login", "token_expired", "refresh_token"],
        // Collected: JSON-RPC error -32000 "Authentication required" on `session/new` (ACPDriver reports it).
        "agy": ["authentication required", "not authenticated"],
        "opencode": ["authentication required", "providerautherror", "unauthorized"],
        "opencode2": ["authentication required", "providerautherror", "unauthorized"],
        "gemini": ["authentication required", "not authenticated"],
        "*": ["not logged in", "authentication required"],
    ]

    static let model: [HarnessID: [String]] = [
        // "There's an issue with the selected model (x). It may not exist or you may not have access to it."
        "claude": ["issue with the selected model", "may not exist or you may not have access"],
        // "The 'x' model is not supported when using Codex with a ChatGPT account." and the API's 404.
        "codex": ["model is not supported", "does not exist or you do not have access", "model_not_found",
                  "unsupported model"],
        "opencode": ["model not found", "providermodelnotfounderror"],
        "opencode2": ["model not found", "providermodelnotfounderror"],
        "*": ["model_not_found"],
    ]

    /// Nil when the text is not one of these: an ordinary error. An ACP agent that doesn't know a model
    /// falls back to its default and says so ("has no model called"); that is not a failure.
    static func classify(_ text: String, harness: HarnessID) -> ChatFailureKind? {
        let t = text.lowercased()
        guard !t.isEmpty else { return nil }
        func any(_ table: [HarnessID: [String]]) -> Bool {
            ((table[harness] ?? []) + (table["*"] ?? [])).contains { t.contains($0) }
        }
        if any(auth) { return .auth }
        if any(model) { return .model }
        return nil
    }
}

extension Daemon {
    // MARK: Detecting

    /// The driver's process exited on its own (a stop or a handoff detaches the driver first, so it never
    /// lands here).
    func chatDriverExited(_ sid: SessionID, code: Int32) {
        guard let st = chat.sessions[sid], var s = sessions[sid], s.state != .exited else { return }
        let tail = st.driver?.stderrTail ?? ""
        if let kind = ChatFailureClassifier.classify(tail, harness: s.harnessID) {
            chatFail(sid, kind: kind, message: tail, detail: tail)
            return
        }
        guard st.hasStarted else {
            chatFail(sid, kind: .startFailed, message: code == 0 ? "It exited before it answered." : "Exited with code \(code)",
                     detail: tail)
            return
        }
        guard st.turnActive else {
            // Idle: nothing was lost. The session ends with the reason, and Resume brings it back.
            for (id, card) in chat.cards where card.sessionID == sid { chat.cards[id] = nil; resolveAttention(id, by: .hook) }
            chatEnded(&s, stopped: false, message: code == 0 ? "The agent exited." : "Exited with code \(code)")
            return
        }
        let now = Date()
        let recent = chat.lastAutoRestart[sid].map { now.timeIntervalSince($0) < chat.autoRestartWindow } ?? false
        guard canResumeConversation(s), !recent else {
            chatFail(sid, kind: .crashed, message: code == 0 ? "It stopped in the middle of a turn." : "Exited with code \(code)",
                     detail: tail)
            return
        }
        chat.lastAutoRestart[sid] = now
        for (id, card) in chat.cards where card.sessionID == sid { chat.cards[id] = nil; resolveAttention(id, by: .hook) }
        chatEnded(&s, stopped: false, message: Self.restartedNote)
        log("session \(sid.prefix(8)): stopped mid-turn (code \(code)); restarting it once")
        chatRestartAfterCrash(sid, at: now, tail: tail)
    }

    static let restartedNote = "The agent stopped and was restarted."

    /// One `resume`, then the agent hears what happened, as a cut-off run does after a daemon restart.
    private func chatRestartAfterCrash(_ sid: SessionID, at when: Date, tail: String) {
        resume(sid) { [weak self] problem in
            guard let self else { return }
            self.queue.async {
                if let problem {
                    self.log("session \(sid.prefix(8)): restart after a stop failed: \(problem)")
                    self.raiseFailureCard(sid, kind: .crashed, message: problem, detail: tail.isEmpty ? problem : tail)
                    return
                }
                guard let s = self.sessions[sid] else { return }
                if let src = self.readable.sources[sid] as? DriverTurnSource {
                    let row = ReadableTurn(id: "restart-" + UUID().uuidString, kind: .event, text: Self.restartedNote, at: Date())
                    src.queue.async { src.apply([row]) }
                }
                // Nothing to continue when the conversation could not be picked up again.
                if s.canResumeConversation == true {
                    let at = when.formatted(date: .omitted, time: .shortened)
                    let text = "Your process stopped unexpectedly around \(at) while you were working, and JoinerCode started it "
                        + "again. Shells, subagents and the tool call that was running were stopped. Check what was running "
                        + "and continue from where it stopped."
                    _ = self.deliver(text: text, to: sid, from: .system)
                }
                if var cur = self.sessions[sid], cur.state != .exited { cur.lastMessage = Self.restartedNote; self.commit(cur) }
            }
        }
    }

    /// Ends a chat session that can't go on and raises its failure card. In this order: the cleanup an
    /// exited process gets (state `exited`, the driver detached, its open cards resolved, held messages
    /// kept), then the card, since that cleanup resolves every card of the session.
    func chatFail(_ sid: SessionID, kind: ChatFailureKind, message: String, detail: String? = nil) {
        guard let st = chat.sessions[sid], var s = sessions[sid], s.state != .exited else { return }
        let tail = detail ?? st.driver?.stderrTail ?? ""
        log("session \(sid.prefix(8)): chat failed (\(kind.rawValue)): \(message.prefix(200))")
        if chatDrivers.isActive(sid) { chatDrivers.detach(sessionID: sid) }
        for (id, card) in chat.cards where card.sessionID == sid { chat.cards[id] = nil; resolveAttention(id, by: .hook) }
        let title = failureTitle(kind, s, message: message)
        chatEnded(&s, stopped: false, message: title)
        raiseFailureCard(sid, kind: kind, message: message, detail: tail.isEmpty ? message : tail)
    }

    // MARK: Cards

    private func harnessName(_ id: HarnessID) -> String {
        harnessInfos.first { $0.id == id }?.displayName ?? id
    }

    private func failureTitle(_ kind: ChatFailureKind, _ s: Session, message: String) -> String {
        switch kind {
        case .auth:
            let who = s.accountID.flatMap { accounts[$0]?.label }.flatMap { $0.isEmpty ? nil : $0 } ?? harnessName(s.harnessID)
            return "\(who) is not logged in"
        case .model:
            let model = s.model ?? s.metrics?.model
            return model.map { "\($0) is not available with this login" } ?? "This model is not available with this login"
        case .startFailed:
            return "\(harnessName(s.harnessID)) did not start"
        case .crashed:
            return "Stopped unexpectedly"
        }
    }

    /// The card for a failed session, or the account's login card with this session added to it.
    func raiseFailureCard(_ sid: SessionID, kind: ChatFailureKind, message: String, detail: String) {
        guard let s = sessions[sid] else { return }
        let id: AttentionID
        if kind == .auth { id = "auth-" + (s.accountID ?? "default-\(s.harnessID)") } else { id = UUID().uuidString }
        var covered = (chat.failureSessions[id] ?? []).filter { $0 != sid && sessions[$0]?.state == .exited }
        covered.append(sid)
        var options = [AttentionOption(id: ChatFailure.retryOption, label: "Retry", keystrokes: "", isPrimary: true, role: .other)]
        let kindOfDriver = ChatDriverKind.forHarness(s.harnessID)
        if kind == .startFailed || kind == .crashed, let k = kindOfDriver, ChatDriverKind.canHandoffToTerminal(k, harness: s.harnessID) {
            options.append(AttentionOption(id: ChatFailure.terminalOption, label: "Open in Terminal", keystrokes: "", role: .other))
        }
        options.append(AttentionOption(id: ChatFailure.dismissOption, label: "Dismiss", keystrokes: "", role: .other))
        let cappedDetail = String(detail.trimmingCharacters(in: .whitespacesAndNewlines).suffix(StderrTail.limit))
        var a = Attention(id: id, sessionID: covered[0], kind: .error, title: failureTitle(kind, s, message: message),
                          detail: cappedDetail.isEmpty ? nil : cappedDetail, options: options,
                          createdAt: chat.failureCards[id]?.createdAt ?? Date(),
                          version: (attention[id]?.version ?? chat.failureCards[id]?.version ?? 0) + 1)
        a.failure = ChatFailure(kind: kind.rawValue, accountID: kind == .auth ? s.accountID : nil,
                                detail: a.detail)
        chat.failureSessions[id] = covered
        chat.failureCards[id] = a
        publishFailureCard(id)
    }

    /// Raises the card again for the sessions it covers now. A login card says how many are waiting.
    private func publishFailureCard(_ id: AttentionID) {
        guard var a = chat.failureCards[id], let covered = chat.failureSessions[id], let first = covered.first else { return }
        a.sessionID = first
        if a.failure?.kind == ChatFailure.auth {
            let waiting = covered.count == 1 ? "1 agent is waiting" : "\(covered.count) agents are waiting"
            a.detail = waiting
            a.failure?.detail = waiting
        }
        if let open = attention[id] { a.version = max(a.version, open.version + 1) }
        chat.failureCards[id] = a
        raise(a)
    }

    /// The session came back (any route: Retry, Resume, a handoff) or went away: it leaves every card
    /// that covers it, and a card that covers nothing more is resolved.
    func chatFailureSessionLeft(_ sid: SessionID) {
        for (id, covered) in chat.failureSessions where covered.contains(sid) {
            let rest = covered.filter { $0 != sid }
            if rest.isEmpty {
                chat.failureSessions[id] = nil
                chat.failureCards[id] = nil
                resolveAttention(id, by: .hook)
            } else {
                chat.failureSessions[id] = rest
                publishFailureCard(id)
            }
        }
    }

    // MARK: Answers

    /// Retry resumes every session the card covers; Open in Terminal resumes the session in a terminal
    /// (the `exited` branch of `handleHandoff`); Dismiss resolves the card and leaves the sessions ended.
    func answerFailureCard(_ c: Connection, _ rid: String, _ a: Attention, optionID: String?) {
        let covered = (chat.failureSessions[a.id] ?? [a.sessionID]).filter { sessions[$0]?.state == .exited }
        switch optionID {
        case ChatFailure.retryOption?:
            guard !covered.isEmpty else {
                dismissFailureCard(a.id, by: c.kind)
                reply(c, rid, true); return
            }
            log("failure card \(a.id.prefix(12)): retry \(covered.count) session(s)")
            if covered.count == 1, let only = covered.first {
                resume(only) { [weak self] problem in
                    guard let self else { return }
                    self.queue.async { self.reply(c, rid, problem == nil, problem) }
                }
                return
            }
            for sid in covered {
                resume(sid) { [weak self] problem in
                    guard let self, let problem else { return }
                    self.queue.async { self.log("session \(sid.prefix(8)): retry failed: \(problem)") }
                }
            }
            reply(c, rid, true)
        case ChatFailure.terminalOption?:
            guard let sid = covered.first, let s = sessions[sid] else { reply(c, rid, false, "That agent is no longer waiting."); return }
            guard let k = ChatDriverKind.forHarness(s.harnessID), ChatDriverKind.canHandoffToTerminal(k, harness: s.harnessID),
                  s.driverCapabilities?.canHandoffToTerminal != false else {
                reply(c, rid, false, "This agent can't be opened in a terminal."); return
            }
            resume(sid, inTerminal: true) { [weak self] problem in
                guard let self else { return }
                self.queue.async { self.reply(c, rid, problem == nil, problem) }
            }
        case ChatFailure.dismissOption?:
            dismissFailureCard(a.id, by: c.kind)
            reply(c, rid, true)
        default:
            reply(c, rid, false, "unknown option")
        }
    }

    private func dismissFailureCard(_ id: AttentionID, by kind: ClientKind) {
        chat.failureSessions[id] = nil
        chat.failureCards[id] = nil
        resolveAttention(id, by: kind)
    }
}
