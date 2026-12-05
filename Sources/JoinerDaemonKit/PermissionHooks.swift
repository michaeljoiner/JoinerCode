import Foundation
import Darwin
import JoinerProtocol
import JoinerCore

// Approvals, questions and MCP forms through the harness's own hook, instead of keys typed at a menu.
//
// Claude Code runs a blocking PermissionRequest hook (and Elicitation, for an MCP server's form) while
// its dialog is on screen, and takes whichever answers first: the hook's output or the keyboard.
// `joiner hook` forwards the hook here and waits. The daemon raises a card for it, an ordinary
// attention that the Mac and the phones answer with `.answer`, and holds the hook's connection:
//   - an answer to the card goes out on that connection and the hook prints Claude's decision;
//   - an answer in the terminal shows up as PostToolUse or PermissionDenied for the same call, as
//     ElicitationResult, as the turn ending, or as OSC 7501 leaving `blocked`: the card goes and the hook
//     is released with nothing to print;
//   - the hook process going away (Claude's own timeout, a kill) clears the card, and the screen is
//     read again in case the dialog is still up.
// Nothing here denies on its own. Every path that isn't an explicit answer leaves the dialog as it is.
//
// Held requests are saved with the daemon's state. The connection a hook waits on can't outlive the
// daemon, so what a restarted daemon finds saved is lost: no card comes back, and the agent is told
// when it is resumed (`restartNote`).

/// One hook the daemon holds open, with the card that answers it.
struct HeldRequest {
    var key: HeldRequestKey
    var event: String
    var attentionID: AttentionID
    var connection: Connection
    /// The hook's JSON, parsed again when the answer is built.
    var payload: Data
    var createdAt: Date
    /// The `joiner hook` process on the other end.
    var hookPID: Int32?
    /// AskUserQuestion: the questions and the answers so far.
    var questions: ClaudeQuestionFlow?
    /// An MCP server's form.
    var form: ElicitationCard?

    var record: HeldRequestRecord {
        HeldRequestRecord(key: key, event: event, createdAt: createdAt, hookPID: hookPID)
    }
}

struct PermissionHub {
    /// Held requests by the card that answers them.
    var held: [AttentionID: HeldRequest] = [:]
    /// What the last daemon held when it went away, by session, until the agent is told.
    var lost: [SessionID: [HeldRequestRecord]] = [:]

    /// A session's held requests, oldest first.
    func requests(in sid: SessionID) -> [HeldRequest] {
        held.values.filter { $0.key.sessionID == sid }.sorted { $0.createdAt < $1.createdAt }
    }

    func covers(_ sid: SessionID) -> Bool { held.values.contains { $0.key.sessionID == sid } }

    /// What to save: nil when nothing is held.
    var records: [HeldRequestRecord]? {
        held.isEmpty ? nil : held.values.map(\.record).sorted { $0.createdAt < $1.createdAt }
    }
}

extension Daemon {
    static let heldHookEvents = HeldHook.events
    /// How long OSC 7501 must stay off `blocked` before the prompts it showed count as answered. A
    /// second dialog queued behind the first puts the status back to `blocked` well inside this.
    static let heldSettle: TimeInterval = 0.4

    // MARK: Holding

    /// A held hook's payload is here in full. `halfClosed`: the sender shut its write half (it reads
    /// one answer and can't be seen leaving), so reading stops; otherwise the connection closing is
    /// the hook process going away.
    func beginHeldHook(_ c: Connection, halfClosed: Bool) {
        guard case .hook(let sid, let event) = c.mode else { closeConnection(c); return }
        c.hookEOF = true; c.hookApplied = true
        c.idleTimer?.cancel()
        if halfClosed { c.readSource?.suspend(); c.readSuspended = true }
        defer { HookJSON.forget() }
        let id = UUID().uuidString
        guard let s = sessions[sid], s.state != .exited, !c.hookTruncated,
              let obj = HookJSON.object(c.hookBuffer),
              let key = HeldRequestKey(event: event, payload: obj, sessionID: sid),
              let card = heldCard(event: event, payload: obj, sessionID: sid, id: id) else {
            // Nothing to show for it: the dialog in the terminal is the only way to answer.
            letGoHeldHook(c); return
        }
        // What every hook does: the conversation id, the activity clock, and delayed keys meant for
        // the screen before this prompt are dropped.
        _ = statusFilter(HookOutcome(), event: event, payload: c.hookBuffer, sessionID: sid)
        // The hook says exactly what is asked; a card read off the screen or raised from a status
        // report for the same prompt would be a second one.
        for a in attention.values where a.sessionID == sid && !isToolOwned(a.id) && (a.kind == .permission || a.kind == .question)
            && !isClaudeTrustCard(a) {
            resolveAttention(a.id, by: .hook)
        }
        promptSync[sid]?.card = nil; promptSync[sid]?.prompt = nil; promptSync[sid]?.waitCard = nil
        status.sessions[sid]?.blockedAttentionID = nil

        permissions.held[id] = HeldRequest(key: key, event: event, attentionID: id, connection: c, payload: c.hookBuffer,
                                           createdAt: card.attention.createdAt, hookPID: Self.peerPID(c.fd),
                                           questions: card.questions, form: card.form)
        // A request the last daemon lost and the agent asked again is not lost any more.
        permissions.lost[sid]?.removeAll { $0.key == key }
        raise(card.attention)
        if var cur = sessions[sid], cur.state != .exited {
            cur.state = .needsInput
            cur.lastMessage = card.attention.title
            commit(cur)
        }
        markDirty()
        log("session \(sid.prefix(8)): holding \(event) for \(key.tool)" + (key.agentID.isEmpty ? "" : " (subagent \(key.agentID.prefix(8)))"))
    }

    /// The card for a held hook: a question flow for AskUserQuestion, a form for an MCP server, an
    /// approval for any other tool.
    private func heldCard(event: String, payload obj: [String: Any], sessionID sid: SessionID,
                          id: AttentionID) -> (attention: Attention, questions: ClaudeQuestionFlow?, form: ElicitationCard?)? {
        let now = Date()
        if event == "Elicitation" {
            guard let form = ElicitationCard(payload: obj) else { return nil }
            return (form.attention(payload: obj, sessionID: sid, id: id, now: now), nil, form)
        }
        if obj["tool_name"] as? String == ReadableToolName.question {
            guard let flow = ClaudeQuestionFlow(toolInput: obj["tool_input"] as? [String: Any] ?? [:]) else { return nil }
            return (flow.attention(sessionID: sid, id: id, payload: obj, createdAt: now), flow, nil)
        }
        return PermissionCard.attention(payload: obj, sessionID: sid, id: id, now: now).map { ($0, nil, nil) }
    }

    /// The process on the other end of a local socket.
    static func peerPID(_ fd: Int32) -> Int32? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }

    /// Ends a hook with nothing to print, so Claude's dialog stays as it is.
    func letGoHeldHook(_ c: Connection) {
        guard !c.closed else { return }
        if let line = HeldAnswer.line(HeldAnswer.release) { c.writer.write(line) }
        closeAfterFlush(c)
    }

    // MARK: Answering

    /// Answers a held card. Returns false when `a` isn't one. The first answer wins: once it is on
    /// its way the card is gone, and a second one finds nothing to answer.
    func answerHeld(_ c: Connection, _ rid: String, _ a: Attention, optionID: String?, text: String?) -> Bool {
        guard var held = permissions.held[a.id] else { return false }
        let obj = (try? JSONSerialization.jsonObject(with: held.payload)) as? [String: Any] ?? [:]
        let answer: [String: Any]?
        if var flow = held.questions {
            switch flow.answer(optionID: optionID, text: text) {
            case nil:
                reply(c, rid, false, "unknown option"); return true
            case .ticked, .next:
                held.questions = flow
                permissions.held[a.id] = held
                let next = flow.attention(sessionID: a.sessionID, id: a.id, payload: obj, createdAt: a.createdAt)
                raise(next)
                if var s = sessions[a.sessionID], s.lastMessage != next.title { s.lastMessage = next.title; commit(s) }
                reply(c, rid, true); return true
            case .finished(let answers):
                let input = obj["tool_input"] as? [String: Any] ?? [:]
                answer = HeldAnswer.allow(updatedInput: ClaudeQuestionFlow.answeredInput(input, answers: answers))
            }
        } else if let form = held.form {
            answer = form.answer(optionID: optionID, text: text)
        } else if let optionID {
            answer = PermissionCard.answer(optionID: optionID, payload: obj)
        } else {
            // Typed text on an approval refuses it and tells the agent why.
            answer = text.flatMap { PermissionCard.answer(text: $0, payload: obj) }
        }
        guard let answer, let line = HeldAnswer.line(answer) else {
            reply(c, rid, false, optionID == nil ? "this prompt does not take that answer" : "unknown option"); return true
        }
        guard !held.connection.closed else {
            // The hook went away between the card and this answer: nothing took it.
            releaseHeld(a.id, why: "its hook is gone")
            reply(c, rid, false, "That prompt is no longer waiting. Check the agent's terminal."); return true
        }
        // Out of the table first: resolving the card below must not also release the hook.
        permissions.held[a.id] = nil
        held.connection.writer.write(line)
        closeAfterFlush(held.connection)
        resolveAttention(a.id, by: c.kind)
        settleAfterHeld(a.sessionID)
        markDirty()
        reply(c, rid, true)
        return true
    }

    // MARK: Releasing

    /// The prompt was answered somewhere else, or can no longer be answered here: the card goes and
    /// the hook, if it is still there, leaves with nothing to print.
    func releaseHeld(_ id: AttentionID, why: String) {
        guard let held = permissions.held[id] else { return }
        log("session \(held.key.sessionID.prefix(8)): released \(held.event) for \(held.key.tool): \(why)")
        resolveAttention(id, by: .hook)   // lets the hook go (see `resolveAttention`)
    }

    /// With no card left to answer, an agent that was waiting on the owner is working again.
    func settleAfterHeld(_ sid: SessionID) {
        guard var s = sessions[sid], s.state == .needsInput,
              !attention.values.contains(where: { $0.sessionID == sid && $0.kind != .idle }) else { return }
        s.state = .working
        commit(s)
    }

    /// A hook connection closed. If it was holding a request, the hook process is gone (Claude's own
    /// timeout, a kill): its card can't be answered any more. The dialog may still be up, so the
    /// screen is read again and the fallback card takes over if it is.
    func heldHookDropped(_ c: Connection) {
        guard let held = permissions.held.values.first(where: { $0.connection === c }) else { return }
        let sid = held.key.sessionID
        releaseHeld(held.attentionID, why: "its hook process went away")
        queue.asyncAfter(deadline: .now() + Self.promptQuiet) { [weak self] in self?.syncPrompt(sid) }
        // Once the screen's card has had its chance (the hook grace included): the agent must not be
        // left "needs you" with nothing to answer, or "working" behind a menu no reader knows.
        queue.asyncAfter(deadline: .now() + Self.promptQuiet + Self.promptHookGrace + 0.3) { [weak self] in
            self?.settleAfterDroppedHook(sid)
        }
    }

    func settleAfterDroppedHook(_ sid: SessionID) {
        guard var s = sessions[sid], s.state != .exited, !permissions.covers(sid),
              !attention.values.contains(where: { $0.sessionID == sid && $0.kind != .idle }) else { return }
        guard let read = screenPrompt(sid), read.prompt != nil || read.waiting else {
            settleAfterHeld(sid)
            return
        }
        // A menu the readers know gets its card from the sync (it may be waiting out the person's typing).
        if read.prompt != nil { syncPrompt(sid); return }
        let card = terminalWaitCard(sessionID: sid, createdAt: Date())
        promptSync[sid, default: PromptSyncState()].waitCard = card.id
        raise(card)
        s.state = .needsInput
        s.lastMessage = card.title
        commit(s)
    }

    /// Other hooks that end a held request: the call it was for ran or was refused, the form was
    /// answered, the agent's turn ended, or the session did. Called for every hook before it is applied.
    func heldHooksObserve(event: String, payload: Data, sessionID sid: SessionID) {
        let mine = permissions.requests(in: sid)
        guard !mine.isEmpty else { return }
        let obj = HookJSON.object(payload) ?? [:]
        var ended: [HeldRequest] = []
        switch event {
        case "PostToolUse", "PostToolUseFailure", "PermissionDenied", "ElicitationResult":
            guard let key = HeldRequestKey(event: event, payload: obj, sessionID: sid) else { return }
            if let exact = mine.first(where: { $0.key == key }) {
                ended = [exact]
            } else {
                // The input differs (an answer changed it). Only when one request can be meant.
                let same = mine.filter { $0.key.sameCall(as: key) }
                if same.count == 1 { ended = same }
            }
        case "Stop", "StopFailure":
            ended = mine.filter { $0.key.agentID.isEmpty }
        case "SubagentStop":
            guard let agent = obj["agent_id"] as? String, !agent.isEmpty else { return }
            ended = mine.filter { $0.key.agentID == agent }
        case "SessionEnd":
            ended = mine
        default:
            return
        }
        for h in ended { releaseHeld(h.attentionID, why: "\(event) arrived") }
        if !ended.isEmpty { settleAfterHeld(sid) }
    }

    /// OSC 7501 left `blocked`: no dialog is showing. If it stays that way for `heldSettle`, every
    /// request held before now was answered in the terminal.
    func heldPromptLeftScreen(_ sid: SessionID) {
        guard permissions.covers(sid) else { return }
        let cutoff = Date()
        queue.asyncAfter(deadline: .now() + Self.heldSettle) { [weak self] in
            guard let self, self.status.sessions[sid]?.oscBlocked == false else { return }
            let answered = self.permissions.requests(in: sid).filter { $0.createdAt <= cutoff }
            guard !answered.isEmpty else { return }
            for h in answered { self.releaseHeld(h.attentionID, why: "the prompt left the screen") }
            // The report was held back while a card was open (`applyProgramStatus`): it stands now.
            if !self.permissions.covers(sid), let last = self.status.sessions[sid]?.lastProgramStatus {
                self.applyProgramStatus(last, sessionID: sid)
            }
        }
    }

    /// While a hook holds one of the session's prompts, other reports must not put a second card next
    /// to it (Claude's late "needs your permission" notification) or show the agent as working or done.
    func heldFilter(_ outcome: HookOutcome, sessionID sid: SessionID) -> HookOutcome {
        guard permissions.covers(sid) else { return outcome }
        var o = outcome
        if o.attention?.kind == .permission || o.attention?.kind == .question { o.attention = nil }
        if o.newState == .working || o.newState == .done { o.newState = nil }
        return o
    }

    // MARK: After a restart

    /// What the last daemon held. The connections those hooks waited on went with it, so none can be
    /// answered: they are noted as lost, with whether the hook process is still around, and nothing is
    /// assumed about what the owner would have said.
    func loadHeldRequests(_ records: [HeldRequestRecord]?) {
        guard let records, !records.isEmpty else { return }
        for r in records {
            permissions.lost[r.key.sessionID, default: []].append(r)
            let alive = r.hookPID.map { kill($0, 0) == 0 } ?? false
            log("session \(r.key.sessionID.prefix(8)): the \(r.event) for \(r.key.tool) held before the restart is lost"
                + (alive ? " (its hook process \(r.hookPID ?? 0) is still running and will leave unanswered)" : " (its hook process is gone)"))
        }
        markDirty()
    }

    /// What a resumed agent is told about requests the restart left unanswered. Nil when there were none.
    static func lostRequestsNote(_ lost: [HeldRequestRecord]) -> String? {
        guard !lost.isEmpty else { return nil }
        let tools = lost.map { $0.key.tool.hasPrefix("mcp:") ? "a form from \($0.key.tool.dropFirst(4))" : $0.key.tool }
        let what = tools.count == 1 ? "A request for \(tools[0]) was" : "Requests for \(tools.joined(separator: ", ")) were"
        return "\(what) waiting on the user's answer and got none: nothing was allowed or denied. Ask again if you still need it."
    }
}
