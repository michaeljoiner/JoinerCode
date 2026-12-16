import Foundation
import JoinerProtocol

// Status that never sticks, live metrics, compaction events and message delivery.
// Everything here runs on the daemon queue; Daemon.swift calls in through small hooks.

/// Extra options for starting a session (fork, hand-off).
public struct LaunchOptions: Sendable, Equatable {
    /// Claude's own session id to resume.
    public var resumeSessionID: String?
    public var forkSession: Bool
    /// Run in this directory instead of the project root (a fork must use the original cwd).
    public var cwd: String?

    public init(resumeSessionID: String? = nil, forkSession: Bool = false, cwd: String? = nil) {
        self.resumeSessionID = resumeSessionID; self.forkSession = forkSession; self.cwd = cwd
    }
}

/// A launcher that understands `LaunchOptions`. Launchers without it get the options applied
/// to the default `claude` command line.
public protocol OptionLaunching: SessionLauncher {
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?,
                    options: LaunchOptions) throws -> LaunchSpec
}

/// A launcher that can hand a prompt to the harness through its own API (OpenCode `prompt_async`).
public protocol DirectPromptLauncher: SessionLauncher {
    func canSendPrompt(session: Session) -> Bool
    func sendPrompt(session: Session, text: String) async throws
}

/// A launcher that compacts a conversation through the harness's own API (OpenCode `summarize`)
/// instead of typing `/compact`.
public protocol CompactingLauncher: SessionLauncher {
    func canCompact(session: Session) -> Bool
    /// `conversationID` is the harness's own id when the daemon has seen it.
    func compact(session: Session, conversationID: String?) async throws
}

struct SessionStatusState {
    var scanner = ProgramStatusScanner()
    var sawOSC = false
    var lastOSCAt: Date?
    var hasWorked = false
    /// A fresh prompt is up (SessionStart hook or OSC idle) but nothing has run yet.
    var ready = false
    /// Status read off the screen (ScreenStatus.swift): the last state applied, the last read, and
    /// whether a read after output pauses is due.
    var screenStatus: ProgramStatus.State?
    var screenStatusReadAt = Date.distantPast
    var screenStatusScheduled = false
    var compaction = CompactionTracker()
    var lastActivityAt = Date()
    var lastGap: TimeInterval = 0
    var lastGapAt = Date.distantPast
    var delivery = DeliveryQueue()
    var lastBroadcast = Date.distantPast
    var broadcastScheduled = false
    /// Recent screen text (escape codes and spaces stripped) kept only while starting, for the trust prompt.
    var startupText = ""
    var trustHandled = false
    /// The "Trust this folder?" attention. Claude reaching its prompt answers it.
    var trustAttentionID: AttentionID?
    /// The attention the last OSC "blocked" raised. A newer "blocked" replaces it, so the card shows what
    /// the agent waits on now (agy reports "Sign in required" while it loads a saved login, then asks
    /// to trust the folder).
    var blockedAttentionID: AttentionID?
    /// Tool calls started and not yet finished; while any is open nothing is typed.
    var tools = InFlightTools()
    /// Moves on every main-agent hook that changes state or ends a turn. Part of `KeyEpoch`.
    var keyEpoch = 0
    /// When a message was last typed into the terminal and not yet acknowledged by a hook. A second
    /// one typed in that window would land in the same composer and merge with it.
    var typedAt = Date.distantPast
    /// The program answered OSC 7501's support probe, so its status reports are its own. Status codes
    /// before that (or from a program that never probes) could be any text printed to the terminal.
    var probeSeen = false
    /// The last OSC 7501 report said `blocked`: a dialog is on the agent's screen.
    var oscBlocked = false
    /// The last OSC 7501 report that carried a state, applied again once held prompts are let go.
    var lastProgramStatus: ProgramStatus?
    /// The session's hooks report permission prompts through a hook the daemon holds open (its
    /// `joiner hook` says so in every header), so prompts seen on the screen or in a status report are
    /// the fallback.
    var promptHooks = false
    /// The last desktop notification passed on, so a repeat is dropped.
    var lastNotification: (note: TerminalNotification, at: Date)?
    /// A pasted message's Enter, held while a card or prompt has the screen (HeldEnter.swift).
    var heldEnter: HeldEnter?

    mutating func touch(_ now: Date) {
        let gap = now.timeIntervalSince(lastActivityAt)
        if gap > 300 { lastGap = gap; lastGapAt = now }
        lastActivityAt = now
    }

    /// How long the session sat idle before this event, remembering a gap seen a moment ago
    /// (the prompt that triggered an auto compaction arrives first).
    func idleFor(_ now: Date) -> TimeInterval {
        max(now.timeIntervalSince(lastActivityAt), now.timeIntervalSince(lastGapAt) < 120 ? lastGap : 0)
    }
}

struct StatusHub {
    var sessions: [SessionID: SessionStatusState] = [:]
    /// The harness's own conversation id per session (Claude `session_id`, OpenCode `ses_…`), for resume and fork.
    var conversationIDs: [SessionID: String] = [:]
    var pendingLaunchOptions: LaunchOptions?
    /// Sessions waiting on admission to resume (a second request is a no-op).
    var resuming: Set<SessionID> = []
    /// Sessions to restart the next time they are idle (`.restartSession(whenIdle: true)`).
    var restartWhenIdle: Set<SessionID> = []
    /// Harness update center: queued, running and failed updates (see HarnessUpdateCenter.swift).
    var harnessUpdates = HarnessUpdateTracker()
    /// Sessions whose OSC 7501 probe answer and first status were logged (once per session).
    var probeLogged: Set<SessionID> = []
    var oscLogged: Set<SessionID> = []

    mutating func restoreClaudeSessionIDs(_ ids: [SessionID: String]) { conversationIDs = ids }

    func claudeSessionIDSnapshot<S: Sequence>(_ keep: S) -> [SessionID: String]? where S.Element == SessionID {
        let set = Set(keep)
        let out = conversationIDs.filter { set.contains($0.key) }
        return out.isEmpty ? nil : out
    }
}

extension Daemon {

    // MARK: PTY scan (OSC 7501)

    func statusScan(_ l: LiveSession, _ chunk: Data) {
        let found = status.sessions[l.id, default: SessionStatusState()].scanner.feed(chunk)
        for n in status.sessions[l.id]?.scanner.takeNotifications() ?? [] { agentNotified(n, sessionID: l.id) }
        trustScan(l, chunk)
        for f in found {
            // Answer the support probe ourselves: the daemon sees PTY output before any attached
            // terminal, and Claude never reports status unprompted (checked with 2.1.312: it sends
            // `OSC 7501 ; ?` at startup and reports nothing until a terminal answers it).
            if f.state == .probe {
                status.sessions[l.id, default: SessionStatusState()].probeSeen = true
                if !l.exited { l.writer.write(ProgramStatus.probeReply) }
                if status.probeLogged.insert(l.id).inserted {
                    log("session \(l.id): answered the OSC 7501 probe; status comes after the reply")
                }
                continue
            }
            guard acceptsProgramStatus(l.id) else { continue }
            applyProgramStatus(f, sessionID: l.id)
        }
    }

    /// Harnesses known to report OSC 7501 status without probing first. Everything else (Claude
    /// probes at startup; a shell tile never should report) needs the probe handshake.
    static let unprobedStatusHarnesses: Set<String> = ["agy"]

    func acceptsProgramStatus(_ sid: SessionID) -> Bool {
        if status.sessions[sid]?.probeSeen == true { return true }
        return sessions[sid].map { Self.unprobedStatusHarnesses.contains($0.harnessID) } ?? false
    }

    func applyProgramStatus(_ p: ProgramStatus, sessionID sid: SessionID) {
        guard var s = sessions[sid], s.state != .exited else { return }
        let now = Date()
        if status.oscLogged.insert(sid).inserted {
            log("session \(sid): first OSC 7501 status (state=\(p.state.rawValue))")
        }
        var st = status.sessions[sid, default: SessionStatusState()]
        st.sawOSC = true; st.lastOSCAt = now; st.touch(now)
        let wasBlocked = st.oscBlocked
        if p.state != .clear, p.state != .probe { st.oscBlocked = p.state == .blocked; st.lastProgramStatus = p }
        let open = attention.values.filter { $0.sessionID == sid }
        func resolveOwn() { for a in open where !isToolOwned(a.id) { resolveAttention(a.id, by: .hook) } }
        let before = s
        switch p.state {
        case .working:
            resolveOwn()
            s.state = .working; s.activity = p.message; st.hasWorked = true; st.ready = false
        case .blocked where st.promptHooks && p.kind != .auth:
            // The hook reports this prompt with its real choices. This report only gets a card of its
            // own if no hook has come once the grace has passed.
            s.state = .needsInput; s.activity = p.message
            if !permissions.covers(sid) { blockedFallbackSoon(p, sessionID: sid) }
        case .blocked:
            s.state = .needsInput; s.activity = p.message
            let next = blockedAttention(p, sessionID: sid)
            // A card screen sync took over carries the menu's own title and kind: the same prompt.
            if let prev = st.blockedAttentionID, open.count == 1, let a = open.first, a.id == prev,
               promptSync[sid]?.card != prev, a.title != next.title || a.kind != next.kind {
                resolveAttention(prev, by: .hook)
                raise(next); st.blockedAttentionID = next.id
            } else if open.isEmpty {
                raise(next); st.blockedAttentionID = next.id
            }
        case .done:
            resolveOwn()
            s.state = .done; s.activity = p.message; st.hasWorked = true; st.ready = false
            st.tools.reset()
        case .idle:
            st.tools.reset()
            // At its prompt, so whatever it reported being blocked on is over (agy says "Sign in
            // required" while it loads a saved login, then idle).
            if let b = st.blockedAttentionID {
                st.blockedAttentionID = nil
                if open.contains(where: { $0.id == b }) { resolveAttention(b, by: .hook) }
            }
            // Back at its prompt after a reported error (agy: a 401 mid-turn, then idle): it takes messages
            // again. The error stays readable on the session row; its card would hold every message.
            if s.state == .error {
                for a in open where a.kind == .error && !isToolOwned(a.id) { resolveAttention(a.id, by: .hook) }
                if st.hasWorked { s.state = .done } else { s.state = .ready; st.ready = true }
                if let m = s.activity { s.lastMessage = m }
                s.activity = nil
                break
            }
            if !st.hasWorked {
                // At its prompt before any work: Ready, and a trust question it showed is behind it.
                if settleFreshPrompt(&s, &st) { s.activity = nil }
                break
            }
            let blocking = attention.values.filter { $0.sessionID == sid && $0.kind != .idle }
            switch s.state {
            case .starting:
                s.state = .ready; s.activity = nil; st.ready = true
            case .working, .needsInput:
                if blocking.isEmpty {
                    resolveOwn(); s.state = .done; s.activity = nil
                } else { s.state = .needsInput }
            default: break
            }
        case .error where Self.errorIsUsageLimit(s, message: p.message):
            // Claude marks its terminal progress as failed when it stops on a usage limit. That is the
            // limit (quiet, no attention), not an error.
            s.state = .rateLimited; s.activity = p.message
        case .error:
            s.state = .error; s.activity = p.message
            if open.isEmpty {
                raise(Attention(sessionID: sid, kind: .error, title: p.message ?? "Agent reported an error"))
            }
        case .probe: break
        case .clear:
            s.activity = nil
        }
        status.sessions[sid] = st
        // A hook still holds a prompt: other reports don't show the agent as working or done meanwhile.
        if permissions.covers(sid), s.state == .working || s.state == .done { s.state = before.state }
        if s.state != before.state || s.activity != before.activity { commit(s) }
        // No dialog on screen any more: prompts answered at the keyboard let go of their hooks.
        if wasBlocked, !st.oscBlocked { heldPromptLeftScreen(sid) }
        retryHeldEnter(sid)
        flushDelivery(sid)
    }

    /// For a session whose hooks report prompts: the card for a `blocked` report, raised only if the
    /// report still stands after `promptHookGrace` and nothing else says what the agent waits on.
    private func blockedFallbackSoon(_ p: ProgramStatus, sessionID sid: SessionID) {
        queue.asyncAfter(deadline: .now() + Self.promptHookGrace) { [weak self] in
            guard let self, var st = self.status.sessions[sid], st.oscBlocked, !self.permissions.covers(sid),
                  let s = self.sessions[sid], s.state != .exited,
                  !self.attention.values.contains(where: { $0.sessionID == sid }) else { return }
            let card = self.blockedAttention(p, sessionID: sid)
            self.raise(card)
            st.blockedAttentionID = card.id
            self.status.sessions[sid] = st
        }
    }

    /// An error report from the terminal that is really the usage limit: the session already stopped on
    /// the limit, its account is held, or the message says so.
    static func errorIsUsageLimit(_ s: Session, message: String?) -> Bool {
        if s.state == .rateLimited || s.usageLimit != nil { return true }
        guard let m = message else { return false }
        return m.range(of: usageLimitPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Wording harnesses use when an account runs out: "rate limit", "usage limit", "You've hit your
    /// limit", "5-hour limit reached", "quota exceeded".
    static let usageLimitPattern = #"rate[- _]?limit|usage limit|hit your (\w+ )?limit|limit reached|quota (exceeded|exhausted)|too many requests"#

    /// States a session can be in at its first prompt: launching, behind the trust question,
    /// just answered it (`finishAnswer` marks that working), or after `/clear`.
    static let preWorkStates: Set<SessionState> = [.starting, .needsInput, .working, .done, .ready]

    /// The harness is at a fresh prompt with nothing run yet: resolves the trust question if it was
    /// open and, unless something else still blocks, shows the session as ready. Returns true when
    /// the state changed. The caller commits `s` and stores `st`.
    @discardableResult
    func settleFreshPrompt(_ s: inout Session, _ st: inout SessionStatusState) -> Bool {
        guard !st.hasWorked else { return false }
        if let t = st.trustAttentionID { st.trustAttentionID = nil; resolveAttention(t, by: .hook) }
        let blocked = attention.values.contains { $0.sessionID == s.id && $0.kind != .idle }
        guard !blocked, Self.preWorkStates.contains(s.state) else { return false }
        st.ready = true
        guard s.state != .ready else { return false }
        s.state = .ready
        return true
    }

    private func blockedAttention(_ p: ProgramStatus, sessionID: SessionID) -> Attention {
        switch p.kind ?? .permission {
        case .permission where sessions[sessionID]?.harnessID == "agy":
            // Antigravity's menus take arrows, not digits (a "1" or "2" picked "No, exit" on its folder
            // trust question), and "Approve plan" has no menu at all. No guessed keys: screen sync
            // (PromptSync.swift) gives this card the menu's real choices when one is on screen.
            return Attention(sessionID: sessionID, kind: .question, title: p.message ?? "Antigravity is waiting",
                             detail: "Antigravity is waiting on a prompt in its terminal.")
        case .permission:
            // No guessed keys: "1", "2" and Esc fit one kind of dialog, and a plan approval or a question
            // reported as `blocked` takes them as something else. Screen sync gives this card the menu's
            // real choices; until it can, the card says to look at the terminal.
            return Attention(sessionID: sessionID, kind: .permission, title: p.message ?? "Permission needed",
                             detail: "The agent is waiting on a prompt in its terminal.")
        case .question:
            return Attention(sessionID: sessionID, kind: .question, title: p.message ?? "Your agent has a question",
                             acceptsText: true)
        case .auth:
            return Attention(sessionID: sessionID, kind: .error, title: p.message ?? "Sign-in needed")
        }
    }

    func raise(_ a: Attention) {
        var a = a
        if a.risk == nil { a.risk = RiskClassifier.classify(a) }
        attention[a.id] = a
        broadcast(.attentionRaised(a))
    }

    // MARK: Hooks

    /// Called for every hook before its outcome is applied: records Claude's session id, metrics and
    /// compactions, and drops hook-derived working/done states that an OSC message just superseded.
    func statusFilter(_ outcome: HookOutcome, event: String, payload: Data, sessionID sid: SessionID) -> HookOutcome {
        guard let s = sessions[sid] else { return outcome }
        let now = Date()
        let obj = HookJSON.object(payload) ?? [:]
        if s.harnessID == "claude", let cid = obj["session_id"] as? String { noteConversationID(cid, for: sid) }
        status.sessions[sid, default: SessionStatusState()].touch(now)
        // Files a subagent writes count too, so this runs before the subagent check.
        noteAgentFileWrite(event: event, payload: payload, object: obj, sessionID: sid)
        // A subagent's own tool calls say nothing about the main agent's turn (the tracker in
        // Subagents.swift still gets them).
        if Self.isSubagentEvent(obj) { return subagentScoped(outcome, sessionID: sid) }
        if Self.turnEvents.contains(event) || outcome.attention != nil
            || (outcome.newState != nil && outcome.newState != s.state)
            || (outcome.resolvesAttention && attention.values.contains { $0.sessionID == sid }) {
            bumpKeyEpoch(sid)
        }
        if event == "UserPromptSubmit" || event == "Stop" { status.sessions[sid]?.typedAt = .distantPast }
        switch event {
        case "StatusLine":
            if let sample = StatusLineSample.parse(payload) {
                updateMetrics(sid) { m, st in
                    sample.apply(to: &m, now: now)
                    st.compaction.statusLine(metrics: &m, now: now)
                }
            }
        case "PreCompact":
            updateMetrics(sid) { m, st in
                st.compaction.preCompact(trigger: obj["trigger"] as? String, idleFor: st.idleFor(now), metrics: &m, now: now)
            }
        case "PostCompact":
            updateMetrics(sid) { m, st in st.compaction.compactFinished(metrics: &m, now: now) }
        case "SessionStart":
            let source = obj["source"] as? String
            if source == "compact" {
                updateMetrics(sid) { m, st in st.compaction.compactFinished(metrics: &m, now: now) }
            }
            status.sessions[sid, default: SessionStatusState()].tools.reset()
            // `/clear` starts a new conversation: the next prompt is a first prompt again.
            if source == "clear" { status.sessions[sid, default: SessionStatusState()].hasWorked = false }
        case "UserPromptSubmit":
            status.sessions[sid, default: SessionStatusState()].hasWorked = true
        case "PreToolUse":
            status.sessions[sid, default: SessionStatusState()].hasWorked = true
            status.sessions[sid, default: SessionStatusState()].tools.start(obj["tool_use_id"] as? String)
        case "PostToolUse", "PostToolUseFailure":
            status.sessions[sid, default: SessionStatusState()].hasWorked = true
            status.sessions[sid, default: SessionStatusState()].tools.finish(obj["tool_use_id"] as? String)
        case "Stop", "StopFailure", "SessionEnd":
            status.sessions[sid, default: SessionStatusState()].hasWorked = true
            status.sessions[sid, default: SessionStatusState()].tools.reset()
            if event == "Stop", let s = sessions[sid], !s.isCoordinator, s.projectID != Project.generalID {
                captureCheckpoint(for: s)
            }
        default: break
        }
        var o = outcome
        if let t = status.sessions[sid]?.lastOSCAt, now.timeIntervalSince(t) < 3,
           o.newState == .working || o.newState == .done {
            o.newState = nil
        }
        return o
    }

    /// Saves the files as they are after a turn. The turn number continues from the highest checkpoint the
    /// session already has (looked up once per daemon run), so a restart never overwrites earlier refs.
    func captureCheckpoint(for s: Session) {
        guard !s.isCoordinator, s.projectID != Project.generalID else { return }
        let sid = s.id, cwd = s.cwd, ws = workspace
        let known = checkpointTurns[sid]
        Task.detached(priority: .utility) { [weak self] in
            let base: Int
            if let known { base = known } else { base = await ws.highestCheckpointTurn(cwd: cwd, sessionID: sid) }
            guard let self else { return }
            self.queue.async {
                let next = max(self.checkpointTurns[sid] ?? 0, base) + 1
                self.checkpointTurns[sid] = next
                Task.detached(priority: .utility) { await ws.captureTurnCheckpoint(cwd: cwd, sessionID: sid, turn: next) }
            }
        }
    }

    /// Main-agent events that start or end a turn: a key scheduled before one is for a screen that's gone.
    static let turnEvents: Set<String> = ["UserPromptSubmit", "Stop", "StopFailure", "SessionEnd", "SessionStart", "PermissionRequest"]

    /// Claude Code tags hooks fired inside a subagent with its `agent_id`.
    static func isSubagentEvent(_ obj: [String: Any]) -> Bool {
        guard let id = obj["agent_id"] as? String else { return false }
        return !id.isEmpty
    }

    /// A subagent's hook outcome without what would move the main session: no state, no clearing of
    /// its cards. A permission prompt the subagent raised still becomes a card when none is open.
    func subagentScoped(_ outcome: HookOutcome, sessionID sid: SessionID) -> HookOutcome {
        var o = outcome
        o.newState = nil
        o.resolvesAttention = false
        o.lastMessage = nil
        if o.attention != nil, attention.values.contains(where: { $0.sessionID == sid && $0.kind != .idle }) { o.attention = nil }
        return o
    }

    /// After a hook's outcome is applied: show a fresh prompt as ready, clear a stale "Ready", deliver queued text.
    /// SessionStart fires once Claude is at its prompt (after the trust question, if it asked one).
    func statusAfterHook(event: String, sessionID sid: SessionID) {
        guard var s = sessions[sid], s.state != .exited else { return }
        if event == "SessionStart" {
            var st = status.sessions[sid, default: SessionStatusState()]
            let changed = settleFreshPrompt(&s, &st)
            if changed { s.activity = nil }
            status.sessions[sid] = st
            if changed { commit(s) }
        } else if s.state != .starting, s.state != .ready, status.sessions[sid]?.ready == true {
            status.sessions[sid, default: SessionStatusState()].ready = false
        }
        retryHeldEnter(sid)
        flushDelivery(sid)
    }

    func statusAfterOutcome(_ sid: SessionID) {
        if status.sessions[sid]?.delivery.isEmpty == false { flushDelivery(sid) }
    }

    func statusSessionEnded(_ sid: SessionID, keepClaudeID: Bool = false) {
        status.sessions[sid]?.heldEnter?.expiry.cancel()
        status.sessions[sid] = nil
        hookFilesSessionEnded(sid)
        promptSync[sid] = nil
        if !keepClaudeID { status.conversationIDs[sid] = nil }
    }

    static func hookWantsAnswer(_ event: String) -> Bool {
        event == "PreToolUse" || event == "PostToolUse" || event == "UserPromptSubmit" || heldHookEvents.contains(event)
    }

    /// PostToolUse and UserPromptSubmit: apply the hook, then answer with any queued messages as
    /// `additionalContext`. One line back: `{"additionalContext":"..."}` or `{}`.
    func beginContextHook(_ c: Connection) {
        guard case .hook(let sid, let event) = c.mode else { closeConnection(c); return }
        c.hookEOF = true; c.hookApplied = true
        c.idleTimer?.cancel()
        applyHook(sessionID: sid, event: event, payload: c.hookBuffer)
        var obj: [String: String] = [:]
        // The person's messages wait to be typed where the harness takes them mid-turn (flushDelivery).
        if let text = status.sessions[sid]?.delivery.drain(keepUser: contextKeepsUser(sid)) { obj["additionalContext"] = text }
        hookQueueChanged(sid)
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            var line = d; line.append(0x0A)
            c.writer.write(line)
        }
        closeAfterFlush(c)
    }

    // MARK: Metrics

    func updateMetrics(_ sid: SessionID, _ body: (inout SessionMetrics, inout SessionStatusState) -> Void) {
        guard var s = sessions[sid] else { return }
        var m = s.metrics ?? SessionMetrics()
        var st = status.sessions[sid, default: SessionStatusState()]
        body(&m, &st)
        status.sessions[sid] = st
        guard m != s.metrics else { return }
        s.metrics = m
        sessions[sid] = s
        markDirty(within: 5)
        scheduleBroadcast(sid)
    }

    /// At most one session broadcast per second per session for metric ticks.
    private func scheduleBroadcast(_ sid: SessionID) {
        let now = Date()
        var st = status.sessions[sid, default: SessionStatusState()]
        let elapsed = now.timeIntervalSince(st.lastBroadcast)
        if elapsed >= 1 {
            st.lastBroadcast = now
            status.sessions[sid] = st
            if let s = sessions[sid] { broadcast(.sessionUpserted(s)) }
        } else if !st.broadcastScheduled {
            st.broadcastScheduled = true
            status.sessions[sid] = st
            queue.asyncAfter(deadline: .now() + (1 - elapsed)) { [weak self] in
                guard let self, var st = self.status.sessions[sid] else { return }
                st.broadcastScheduled = false
                st.lastBroadcast = Date()
                self.status.sessions[sid] = st
                if let s = self.sessions[sid] { self.broadcast(.sessionUpserted(s)) }
            }
        }
    }

    // MARK: Delivery

    /// Delivers a message to an agent. Call on the daemon queue (use `deliverFromAnyThread` elsewhere).
    ///
    /// Idle agents get it typed into the terminal (bracketed paste, then Enter). Busy agents get it
    /// queued and receive it as `additionalContext` on their next PostToolUse or UserPromptSubmit
    /// hook, or typed when they go idle. `requireIdle` is for slash commands: they cannot ride along
    /// as context, so a busy agent is an error.
    @discardableResult
    func deliver(text: String, to sessionID: SessionID, from source: DeliverySource,
                 requireIdle: Bool = false) -> DeliveryOutcome {
        // A chat-mode session the daemon drives takes messages through its driver, not a terminal.
        if chat.sessions[sessionID] != nil, sessions[sessionID]?.state != .exited {
            return chatDeliver(text, to: sessionID, from: source, requireIdle: requireIdle)
        }
        guard let s = sessions[sessionID], s.state != .exited, let l = live[sessionID], !l.exited else {
            return .failed("The session is not running.")
        }
        if s.harnessID == "generic" { return .failed("Terminal tiles take input directly, not messages.") }
        let wrapped = DeliveryQueue.wrap(text, from: source)
        guard !wrapped.isEmpty else { return .failed("The message is empty.") }
        let now = Date()
        if let refusal = status.sessions[sessionID, default: SessionStatusState()].delivery.admit(wrapped, from: source, now: now) {
            return refusal
        }
        if canTypeNow(s, source: source) || (source == .user && !requireIdle && canTypeMidTurn(s, l)) {
            return typeNow(wrapped, session: s, live: l)
        }
        if requireIdle { return .failed("The agent is busy. Try again when it is idle.") }
        let ok = status.sessions[sessionID, default: SessionStatusState()].delivery.enqueue(wrapped, from: source, now: now)
        hookQueueChanged(sessionID)
        // Waiting only because a message was just typed: try again once that window closes, in case
        // no hook or status report comes to flush it.
        let typedAgo = now.timeIntervalSince(status.sessions[sessionID]?.typedAt ?? .distantPast)
        if ok, typedAgo < DeliveryRules.typedBusyFor {
            queue.asyncAfter(deadline: .now() + DeliveryRules.typedBusyFor - typedAgo + 0.05) { [weak self] in
                self?.flushDelivery(sessionID)
            }
        }
        return ok ? .queued : .failed("Too many queued messages for this agent.")
    }

    func deliverFromAnyThread(text: String, to sessionID: SessionID, from source: DeliverySource) {
        queue.async { _ = self.deliver(text: text, to: sessionID, from: source) }
    }

    private func canTypeNow(_ s: Session, source: DeliverySource) -> Bool {
        DeliveryRules.canTypeNow(
            state: s.state, ready: status.sessions[s.id]?.ready ?? false,
            openAttention: attention.values.filter { $0.sessionID == s.id }.map(\.kind), source: source,
            toolsInFlight: status.sessions[s.id]?.tools.count ?? 0,
            typedAgo: Date().timeIntervalSince(status.sessions[s.id]?.typedAt ?? .distantPast))
    }

    /// Harnesses whose TUI takes a message typed while it works and queues it itself, so it reaches
    /// the model as the person's message (and shows in the transcript) instead of hidden context.
    static let typesMidTurn: Set<String> = ["claude", "codex"]

    /// The person's message can be typed now even though the agent is working: nothing on screen
    /// would take the keys as an answer, and nobody is typing in the terminal.
    func canTypeMidTurn(_ s: Session, _ l: LiveSession) -> Bool {
        guard Self.typesMidTurn.contains(s.harnessID), s.chatMode != true, s.state == .working,
              Date().timeIntervalSince(l.lastTypedAt) > Self.promptTypingQuiet,
              !attention.values.contains(where: { $0.sessionID == s.id && $0.kind != .idle }),
              let screen = screenPrompt(s.id) else { return false }
        return screen.prompt == nil && !screen.hasMenu
    }

    private func typeNow(_ text: String, session s: Session, live l: LiveSession) -> DeliveryOutcome {
        if s.chatMode == true {
            // Chat mode reads stream-json user messages, not keystrokes.
            l.writer.write(ChatStreamParser.userMessage(text))
            return .typed
        }
        if let direct = launcher as? DirectPromptLauncher, direct.canSendPrompt(session: s) {
            Task { [self] in
                do { try await direct.sendPrompt(session: s, text: text) }
                catch {
                    queue.async {
                        self.log("session \(s.id): prompt API failed (\(error)); typing instead")
                        if let l = self.live[s.id], !l.exited { self.typeIntoPTY(text, l) }
                    }
                }
            }
            return .sentViaAPI
        }
        typeIntoPTY(text, l)
        return .typed
    }

    private func typeIntoPTY(_ text: String, _ l: LiveSession) {
        status.sessions[l.id, default: SessionStatusState()].typedAt = Date()
        pasteThenEnter(DeliveryQueue.pasteBytes(text), into: l)
    }

    /// Types queued messages once the agent is idle.
    func flushDelivery(_ sid: SessionID) {
        guard let st = status.sessions[sid], !st.delivery.isEmpty,
              let s = sessions[sid], s.state != .exited, let l = live[sid], !l.exited else { return }
        let source: DeliverySource = st.delivery.items.contains { $0.source != .user } ? .system : .user
        guard canTypeNow(s, source: source) else {
            // Mid-turn, the person's own messages still go now, one by one, where the harness takes them.
            guard canTypeMidTurn(s, l), let mine = status.sessions[sid]?.delivery.takeUser() else { return }
            for (i, text) in mine.enumerated() {
                if i == 0 { _ = typeNow(text, session: s, live: l); continue }
                queue.asyncAfter(deadline: .now() + 0.5 * Double(i)) { [weak self, weak l] in
                    guard let self, let l, !l.exited, let s = self.sessions[sid] else { return }
                    // The screen may have changed since the first one went (a permission menu
                    // would take the paste and Enter): check again, and keep it queued if not.
                    guard self.canTypeMidTurn(s, l) else {
                        _ = self.status.sessions[sid, default: SessionStatusState()].delivery.enqueue(text, from: .user, now: Date())
                        self.hookQueueChanged(sid)
                        return
                    }
                    _ = self.typeNow(text, session: s, live: l)
                }
            }
            return
        }
        guard let text = status.sessions[sid]?.delivery.drainAll() else { return }
        _ = typeNow(text, session: s, live: l)
        watchDelivery(sid)
    }

    // MARK: Key epoch

    /// Everything a delayed keystroke depends on. Captured when the key is scheduled, compared when
    /// it is due: if the agent's state, its open cards, terminal input or a turn boundary moved, the
    /// prompt the key was meant for may be gone, so the key is dropped.
    struct KeyEpoch: Equatable {
        var counter: Int
        /// The last keystroke typed in an attached terminal (`LiveSession.lastTypedAt`).
        var typedAt: Date
        var state: SessionState?
        var attention: [AttentionID: AttentionKind]

        /// What moved since `old`, for the log: which of terminal input, cards, state and the hook
        /// counter, with their values.
        func changes(since old: KeyEpoch) -> String {
            var out: [String] = []
            if typedAt != old.typedAt { out.append("typed at \(Self.stamp(old.typedAt)) -> \(Self.stamp(typedAt))") }
            if attention != old.attention { out.append("cards \(Self.cards(old.attention)) -> \(Self.cards(attention))") }
            if state != old.state { out.append("state \(old.state?.rawValue ?? "none") -> \(state?.rawValue ?? "none")") }
            if counter != old.counter { out.append("hooks \(old.counter) -> \(counter)") }
            return out.isEmpty ? "nothing moved" : out.joined(separator: ", ")
        }

        private static func stamp(_ d: Date) -> String {
            d == .distantPast ? "never" : d.formatted(.iso8601.time(includingFractionalSeconds: true))
        }

        private static func cards(_ a: [AttentionID: AttentionKind]) -> String {
            "[" + a.map { "\($0.value.rawValue) \($0.key.prefix(8))" }.sorted().joined(separator: ", ") + "]"
        }
    }

    func keyEpoch(_ sid: SessionID) -> KeyEpoch {
        let cards = attention.values.filter { $0.sessionID == sid }.map { ($0.id, $0.kind) }
        return KeyEpoch(counter: status.sessions[sid]?.keyEpoch ?? 0, typedAt: live[sid]?.lastTypedAt ?? .distantPast,
                        state: sessions[sid]?.state, attention: Dictionary(cards, uniquingKeysWith: { a, _ in a }))
    }

    func bumpKeyEpoch(_ sid: SessionID) {
        status.sessions[sid, default: SessionStatusState()].keyEpoch &+= 1
    }

    /// Writes keys at offsets (seconds from now, increasing). The first key at offset 0 goes now; each
    /// later one only if the session's key epoch hasn't moved. Call after the answer's own
    /// bookkeeping (resolving its card, committing the state), so that doesn't count as a move.
    func typeKeys(_ keys: [(Data, TimeInterval)], into l: LiveSession, expectedMenu: (String, Int)? = nil, trustSelection: Bool? = nil) {
        let sid = l.id
        let epoch = keyEpoch(sid)
        let verify = config.terminalFirst
        if let last = keys.last?.1, last > 0 {
            let until = Date().addingTimeInterval(last + 0.5)
            promptSync[sid, default: PromptSyncState()].ownKeysUntil = until
            // A held Enter waits until these keys have had their effect: it must not reach the menu they answer.
            status.sessions[sid]?.heldEnter?.notBefore = until
        }
        for (index, key) in keys.enumerated() {
            let (bytes, at) = key
            if at <= 0 { if !l.exited { l.writer.write(bytes) }; continue }
            queue.asyncAfter(deadline: .now() + at) { [weak self, weak l] in
                guard let self, let l, !l.exited, self.live[sid] === l else { return }
                let now = self.keyEpoch(sid)
                guard now == epoch else {
                    self.log("session \(sid): dropped a delayed key, the prompt changed (\(now.changes(since: epoch)))")
                    return
                }
                if verify {
                    if let (signature, option) = expectedMenu {
                        // Even the same menu can be on the wrong row if an
                        // earlier arrow was lost. Never confirm that row.
                        guard let screen = self.screenPrompt(sid)?.prompt, screen.signature == signature,
                              screen.options.indices.contains(option),
                              screen.options[option].keys.map({ Data($0.utf8) }) == keys[index...].map({ $0.0 }) else {
                            self.promptSyncSoon(sid)
                            return
                        }
                    }
                    if let trustSelection {
                        let menu = self.trustMenu(l)
                        if menu.yesSelected != trustSelection {
                            if menu.onScreen, let s = self.sessions[sid] { self.raiseTrustCard(s) }
                            return
                        }
                    }
                }
                l.writer.write(bytes)
            }
        }
    }

    // MARK: Commands

    func handleMessage(_ c: Connection, _ rid: String, _ sid: SessionID, _ text: String) {
        let r = deliver(text: text, to: sid, from: .user)
        if r.isSuccess { autoTitleReaderMessage(text, sessionID: sid) }
        let key: String
        switch r { case .typed: key = "typed"; case .queued: key = "queued"; case .sentViaAPI: key = "api"; default: key = "failed" }
        log("message from \(c.kind.rawValue) to \(sid.prefix(8)): \(key)" + (r.message.map { " (\($0))" } ?? "")
            + (key == "queued" ? " [\(sessions[sid]?.state.rawValue ?? "?"), tools \(status.sessions[sid]?.tools.count ?? 0)]" : ""))
        guard r.isSuccess else { reply(c, rid, false, r.message); return }
        // With a delivery id the client hears what became of the message (MessageDelivery.swift).
        let followed = followDelivery(text: text, sessionID: sid).map { #","deliveryID":"\#($0)""# } ?? ""
        reply(c, rid, true, r.message, payload: #"{"delivery":"\#(key)"\#(followed)}"#)
    }

    func handleSessionAction(_ c: Connection, _ rid: String, _ sid: SessionID, _ action: SessionAction) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        switch action {
        case .compact:
            if chat.sessions[sid] != nil { chatCompact(c, rid, sid); return }
            if let api = launcher as? CompactingLauncher, api.canCompact(session: s) {
                compactThroughAPI(api, s, c, rid); return
            }
            guard s.harnessID == "claude" else {
                reply(c, rid, false, s.harnessID.hasPrefix("opencode")
                      ? "OpenCode isn't reachable right now, so it can't compact. Try again in a moment."
                      : "Compact works for Claude Code and OpenCode sessions only.")
                return
            }
            typeCommand("/compact", sid, c, rid)
        case .clear:
            guard s.harnessID == "claude" || s.harnessID == "agy" else {
                reply(c, rid, false, "Clear works for Claude Code and Antigravity sessions only."); return
            }
            typeCommand("/clear", sid, c, rid)
        case .fork:
            guard s.harnessID == "claude" else { reply(c, rid, false, "Fork works for Claude Code sessions only."); return }
            guard let cid = status.conversationIDs[sid] else {
                reply(c, rid, false, "JoinerCode has not seen this session's Claude id yet. Send a message first."); return
            }
            startSession(c, rid, from: s, title: s.title + " (fork)", prompt: nil,
                         options: LaunchOptions(resumeSessionID: cid, forkSession: true, cwd: s.cwd))
        case .handOff:
            let tail = live[sid].map { TerminalText.tail($0.ring.contents(), lines: 40) } ?? ""
            startSession(c, rid, from: s, title: s.title + " (hand-off)", prompt: Self.handOffPrompt(session: s, terminalTail: tail),
                         options: LaunchOptions(cwd: s.cwd))
        }
    }

    /// OpenCode: `POST /session/{id}/summarize`. Replies once the summary is written.
    private func compactThroughAPI(_ api: CompactingLauncher, _ s: Session, _ c: Connection, _ rid: String) {
        guard s.state != .exited, live[s.id].map({ !$0.exited }) ?? false else {
            reply(c, rid, false, "The session is not running."); return
        }
        guard canTypeNow(s, source: .user) else {
            reply(c, rid, false, "The agent is busy. Try again when it is idle."); return
        }
        let conversation = status.conversationIDs[s.id]
        log("session \(s.id): compacting through the harness API")
        Task { [self] in
            do {
                try await api.compact(session: s, conversationID: conversation)
                queue.async { self.reply(c, rid, true) }
            } catch {
                queue.async {
                    self.log("session \(s.id): compact failed: \(error)")
                    self.reply(c, rid, false, "Couldn't compact: \(error)")
                }
            }
        }
    }

    private func typeCommand(_ command: String, _ sid: SessionID, _ c: Connection, _ rid: String) {
        let r = deliver(text: command, to: sid, from: .user, requireIdle: true)
        reply(c, rid, r.isSuccess, r.message)
    }

    static func handOffPrompt(session s: Session, terminalTail: String) -> String {
        var p = "You are taking over work from another agent session titled \"\(s.title)\" in this project."
        if let m = s.lastMessage, !m.isEmpty { p += "\n\nIts last message:\n\(String(m.prefix(1500)))" }
        if !terminalTail.isEmpty { p += "\n\nThe last lines of its terminal:\n\(String(terminalTail.suffix(4000)))" }
        p += "\n\nCheck the repository state (git status, git diff) before you continue, then carry on with the work."
        return p
    }

    private func startSession(_ c: Connection, _ rid: String, from s: Session, title: String, prompt: String?,
                              options: LaunchOptions) {
        guard let project = projects[s.projectID] else { reply(c, rid, false, "no such project"); return }
        let req = NewSessionRequest(projectID: s.projectID, harnessID: s.harnessID, accountID: s.accountID,
                                    title: title, initialPrompt: prompt, tools: s.tools,
                                    chatMode: ChatModePolicy.modeForCopy(of: s.chatMode))
        // Forks and hand-offs run where the source ran, so they skip worktree preparation.
        Task { [self] in
            let verdict = await governor.admitAgentStart()
            queue.async {
                self.status.pendingLaunchOptions = options
                self.finishNewSession(req, project, verdict, prepared: NewSessionPrep()) { result in
                    self.queue.async {
                        switch result {
                        case .success(let id): self.reply(c, rid, true, payload: #"{"sessionID":"\#(id)"}"#)
                        case .failure(let e): self.reply(c, rid, false, e.message)
                        }
                    }
                }
                self.status.pendingLaunchOptions = nil
            }
        }
    }

    // MARK: Launch options

    func statusTakeLaunchOptions(_ session: inout Session) -> LaunchOptions? {
        guard let o = status.pendingLaunchOptions else { return nil }
        status.pendingLaunchOptions = nil
        if let cwd = o.cwd, !cwd.isEmpty { session.cwd = cwd }
        return o
    }

    func launchSpecFor(session: Session, project: Project, account: Account?, initialPrompt: String?,
                       options: LaunchOptions?) throws -> LaunchSpec {
        guard let options else {
            return try launcher.launchSpec(session: session, project: project, account: account, initialPrompt: initialPrompt)
        }
        if let l = launcher as? OptionLaunching {
            return try l.launchSpec(session: session, project: project, account: account,
                                    initialPrompt: initialPrompt, options: options)
        }
        var spec = try launcher.launchSpec(session: session, project: project, account: account, initialPrompt: initialPrompt)
        if session.harnessID == "claude", let id = options.resumeSessionID,
           spec.arguments.count == 2, spec.arguments[0] == "-c" {
            spec.arguments[1] += " --resume " + DefaultSessionLauncher.quote(id) + (options.forkSession ? " --fork-session" : "")
        }
        return spec
    }
}
