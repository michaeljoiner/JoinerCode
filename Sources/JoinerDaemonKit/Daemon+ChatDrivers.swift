import Foundation
import Synchronization
import JoinerProtocol

// Chat-mode sessions the daemon drives itself. The agent runs over pipes behind a `ChatDriver`
// (Claude's stream-json control protocol, Codex's app-server over stdio, ACP), and the daemon is its
// only writer: nothing mirrors a terminal. This file owns what a session needs around the driver:
//   - live text: streaming blocks are held in memory and pushed (`ServerEvent.readerDelta`, with the
//     legacy `.turnsChanged` after it) at most every 50 ms; only settled turns reach a file;
//   - cards: a permission request, AskUserQuestion or ExitPlanMode becomes an `Attention`, and the
//     answer goes back on the driver's control channel (`answerChatCard`);
//   - messages: sent now when the agent is idle, held (`Session.queuedMessages`) or sent into the
//     running turn when it is busy;
//   - interrupt, and the one-writer handoff to and from a terminal (Daemon+ChatCommands.swift).

/// A chat card waiting for an answer on a driver's control channel.
struct ChatCard {
    var sessionID: SessionID
    var requestID: String
    var tool: String
    var subtype: String
    /// The tool's input as the agent sent it.
    var input: [String: Any]
    /// Claude's `permission_suggestions` as JSON, for "Always allow".
    var suggestionsJSON: String?
    var questions: ClaudeQuestionFlow?
    var isPlan: Bool
}

/// What the daemon keeps for one driven session.
final class ChatSessionState {
    let kind: ChatDriverKind
    /// The driver can take a message (Claude at once; Codex and ACP once their thread exists).
    var ready: Bool
    var turnActive = false
    /// Messages sent before the driver was ready.
    var pending: [String] = []
    var queued: [QueuedUserMessage] = []
    /// Blocks being written, by id, in arrival order.
    var streaming: [String: ReadableTurn] = [:]
    var order: [String] = []
    /// The agent's newest reply text this turn: the session's `lastMessage` when the turn ends, so a
    /// digest says what the agent said rather than the message it was sent.
    var lastAgentText: String?
    var usage = ChatStreamUsage()
    var seq = 0
    var lastPush = Date.distantPast
    var pushPending = false
    var lastLegacy = Date.distantPast
    var pushCursor: String?
    var pushRevision: String?
    /// A handoff is changing who writes; messages wait.
    var handingOff = false
    /// A restart was asked for while the agent was busy: it happens when the turn ends.
    var restartWhenIdle = false
    /// The driver said something real (a turn, text, a request, usage, a turn end, its thread id). A
    /// process that exits before this did not start (section 4.5). `ready` can't tell: it is true from
    /// creation for Claude and Pi.
    var hasStarted = false
    /// The driver, for its stderr tail once the hub has let go of it (an exit).
    var driver: (any ChatDriver)?
    /// What earlier runs of the session cost: Claude reports the running total of this process only.
    var costBase: Double = 0
    /// Input and output tokens this process has used, for a coordinator's daily budget.
    var tokenTotal = 0

    init(kind: ChatDriverKind) {
        self.kind = kind
        ready = kind == .claudePipe || kind == .piRPC
    }
}

/// Handoff of a terminal session to chat, finished when the terminal exits.
struct ChatHandoffAfterExit {
    var toChat: Bool
    var done: @Sendable (String?) -> Void
}

final class ChatRuntime {
    var sessions: [SessionID: ChatSessionState] = [:]
    var cards: [AttentionID: ChatCard] = [:]
    var afterExit: [SessionID: ChatHandoffAfterExit] = [:]
    /// Failure cards (section 4.5), by attention id: the sessions each covers. A login card covers every
    /// session on its account; the others cover one.
    var failureSessions: [AttentionID: [SessionID]] = [:]
    /// The card as last raised, to raise again when the sessions it covers change.
    var failureCards: [AttentionID: Attention] = [:]
    /// When the daemon last restarted a session that stopped mid-turn.
    var lastAutoRestart: [SessionID: Date] = [:]
    /// A second stop mid-turn inside this window raises a card instead of restarting again.
    var autoRestartWindow: TimeInterval = 600
    /// The loopback listener for Claude's HTTP hooks, started on first use (HTTPHookListener.swift).
    let httpHooks = Mutex<HTTPHookListener?>(nil)
    /// Each session's background tasks with their output files (Daemon+BackgroundTasks.swift). Kept past
    /// the process, so ended tasks stay listed for a while.
    var backgroundTasks: [SessionID: [TrackedBackgroundTask]] = [:]
    /// Sessions with a wake-up pending to drop ended background tasks.
    var backgroundPruneScheduled: Set<SessionID> = []
    /// When the owner's last message cleared ended background tasks from the list.
    var backgroundClearedAt: [SessionID: Date] = [:]
    /// Daemon-wide: how often a page is pushed while text streams in.
    static let pushInterval: TimeInterval = 0.05
    /// How often the legacy `.turnsChanged` follows while text streams in.
    static let legacyInterval: TimeInterval = 0.2
}

extension Daemon {
    // MARK: Starting

    /// Starts the session's process: a driver for a chat session, else a PTY. Returns the pid (nil for a driver).
    func launchProcess(_ session: inout Session, spec: LaunchSpec, firstMessage: String?, resumeID: String?) throws -> pid_t? {
        guard let kind = spec.chatDriver else { return try spawn(session: session, spec: spec) }
        pretrustWorktree(session)
        pretrustGeneral(session)
        try startChatDriver(&session, kind: kind, spec: spec, firstMessage: firstMessage, resumeID: resumeID)
        return nil
    }

    private func startChatDriver(_ session: inout Session, kind: ChatDriverKind, spec: LaunchSpec,
                                 firstMessage: String?, resumeID: String?) throws {
        let sid = session.id
        let env = agentEnvironment(session: session, spec: spec)
        let exe = PTY.resolveExecutable(spec.executable, path: env["PATH"] ?? loginPATH)
        let driver: any ChatDriver
        switch kind {
        case .claudePipe:
            driver = ClaudePipeDriver(executable: exe, arguments: spec.arguments, environment: env, currentDirectory: spec.cwd)
        case .codexStdio:
            driver = CodexStdioDriver(executable: exe, arguments: Self.codexServerArguments(spec.arguments), environment: env,
                                      currentDirectory: spec.cwd, resumeThreadID: resumeID)
        case .acp:
            // The launcher's spec carries what goes over the protocol: model, effort, mode, MCP servers (H2).
            driver = ACPDriver(spec: spec, executable: exe, environment: env, resumeSessionID: resumeID)
        case .piRPC:
            driver = PiRPCDriver(executable: exe, arguments: spec.arguments, environment: env, currentDirectory: spec.cwd)
        }
        let state = ChatSessionState(kind: kind)
        state.driver = driver
        state.costBase = session.metrics?.costUSD ?? 0
        chat.sessions[sid] = state
        // Messages held when the last run ended (a restart, a crash, a daemon restart) go out once the
        // driver is ready: below for Claude and Pi, from `chatStarted` for Codex and ACP.
        state.queued = session.queuedMessages ?? []
        if let m = firstMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty { state.pending.append(m) }
        if kind == .acp { installDriverSource(sid) }
        session.driverCapabilities = Self.wireCapabilities(driver.capabilities, kind: kind, harness: session.harnessID,
                                                           modes: Self.offeredModes(driver.permissionModes, session))
        let q = queue
        // Every event but an exit or an error is output: the agent started (`hasStarted`).
        let callbacks = ChatDriverHub.Callbacks(
            onTurn: { [weak self] sid, t in guard let self else { return }; q.async { self.chatSaidSomething(sid); self.chatTurn(sid, t) } },
            onDelta: { [weak self] sid, id, _, delta, thinking in guard let self else { return }; q.async { self.chatSaidSomething(sid); self.chatDelta(sid, id: id, delta: delta, thinking: thinking) } },
            onPermissionRequest: { [weak self] sid, req, cap in guard let self else { return }; q.async { self.chatSaidSomething(sid); self.chatPermission(sid, req, cap) } },
            onUsage: { [weak self] sid, u in guard let self else { return }; q.async { self.chatSaidSomething(sid); self.chatUsage(sid, u) } },
            onTurnCompleted: { [weak self] sid in guard let self else { return }; q.async { self.chatSaidSomething(sid); self.chatTurnCompleted(sid) } },
            onExit: { [weak self] sid, code in
                guard let self else { return }
                q.async { self.backgroundTasksProcessEnded(sid); self.chatDriverExited(sid, code: code) }
            },
            onStarted: { [weak self] sid, tid in guard let self else { return }; q.async { self.chatSaidSomething(sid); self.chatStarted(sid, threadID: tid) } },
            onError: { [weak self] sid, message, retry in guard let self else { return }; q.async { self.chatError(sid, message, retryAfter: retry) } },
            onFailed: { [weak self] sid, kind, message in guard let self else { return }; q.async { self.chatFail(sid, kind: kind, message: message) } },
            onCapabilitiesChanged: { [weak self] sid in guard let self else { return }; q.async { self.chatRefreshCapabilities(sid) } },
            onRateLimits: { [weak self] sid, windows in guard let self else { return }; q.async { self.chatRateLimits(sid, windows) } },
            onImage: { [weak self] sid, id, data in
                guard let self else { return }
                q.async {
                    if let src = self.readable.sources[sid] as? DriverTurnSource {
                        src.queue.async { src.storeImage(id: id, data: data) }
                    }
                }
            },
            onBackgroundTasks: { [weak self] sid, tasks in guard let self else { return }; q.async { self.chatBackgroundTasks(sid, tasks) } })
        do {
            try chatDrivers.attach(sessionID: sid, driver: driver, callbacks: callbacks)
        } catch {
            chat.sessions[sid] = nil
            readable.sources.removeValue(forKey: sid)?.retire()
            throw error
        }
        if state.ready { queue.async { [weak self] in self?.chatFlushPending(sid) } }
        queue.async { [weak self] in self?.chatRestoreCards(sid) }
    }

    /// The `-c key=value` options of a Codex launch, kept; `--model` turned into one; then `app-server`.
    static func codexServerArguments(_ args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if (a == "-c" || a == "--config"), i + 1 < args.count { out += ["-c", args[i + 1]]; i += 2; continue }
            if (a == "-m" || a == "--model"), i + 1 < args.count {
                out += ["-c", "model=\"\(args[i + 1].replacingOccurrences(of: "\"", with: ""))\""]; i += 2; continue
            }
            i += 1
        }
        return out + ["app-server"]
    }

    /// The permission modes the apps may offer: none for a coordinator that isn't Claude (`handlePermissionMode`).
    static func offeredModes(_ modes: [String], _ s: Session) -> [String] {
        s.isCoordinator && s.harnessID != "claude" ? [] : modes
    }

    static func wireCapabilities(_ c: DriverCapabilities, kind: ChatDriverKind, harness: HarnessID,
                                 modes: [String] = []) -> SessionDriverCapabilities {
        SessionDriverCapabilities(streaming: c.streaming, thinking: c.thinking, approvals: c.approvals,
                                  questions: c.questions, planning: c.planning, subagents: c.subagents,
                                  checkpoints: c.checkpoints, interrupt: c.interrupt, resume: c.resume, steer: c.steer,
                                  canHandoffToTerminal: ChatDriverKind.canHandoffToTerminal(kind, harness: harness),
                                  permissionModes: modes.isEmpty ? nil : modes,
                                  compact: c.compact, liveModel: c.liveModel, images: c.images)
    }

    private func installDriverSource(_ sid: SessionID) {
        let dir = URL(fileURLWithPath: launcherSessionDirectory(sid))
        let src = DriverTurnSource(sessionID: sid, directory: dir, queue: DispatchQueue(label: "joinerd.driversource.\(sid)", qos: .userInitiated))
        src.queue.sync { src.load() }
        readable.sources.removeValue(forKey: sid)?.retire()
        readable.sources[sid] = src
    }

    /// A start that failed after a driver may have been registered.
    func chatLaunchFailed(_ sid: SessionID) {
        guard chat.sessions[sid] != nil else { return }
        chatDrivers.detach(sessionID: sid)
        chatSessionRemoved(sid, removed: false)
    }

    // MARK: Driver events (daemon queue)

    private func chatStarted(_ sid: SessionID, threadID: String) {
        guard let st = chat.sessions[sid] else { return }
        if st.kind != .acp { noteConversationID(threadID, for: sid) }
        else { noteDriverSessionID(threadID, for: sid) }
        // ACP learns what the agent can do while negotiating.
        chatRefreshCapabilities(sid)
        st.ready = true
        chatFlushPending(sid)
    }

    /// Reads the driver's capabilities and permission modes again and publishes them when they changed.
    func chatRefreshCapabilities(_ sid: SessionID) {
        guard let st = chat.sessions[sid], let caps = chatDrivers.capabilities(for: sid), var s = sessions[sid] else { return }
        let wire = Self.wireCapabilities(caps, kind: st.kind, harness: s.harnessID, modes: Self.offeredModes(chatDrivers.permissionModes(for: sid), s))
        if s.driverCapabilities != wire { s.driverCapabilities = wire; commit(s) }
    }

    private func chatTurn(_ sid: SessionID, _ t: ReadableTurn) {
        guard let st = chat.sessions[sid] else { return }
        chatMarkWorking(sid, st)
        if t.kind == .agent, !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { st.lastAgentText = t.text }
        if t.streaming == true {
            if st.streaming[t.id] == nil { st.order.append(t.id) }
            st.streaming[t.id] = t
        } else {
            st.streaming[t.id] = nil
            st.order.removeAll { $0 == t.id }
        }
        if let src = readable.sources[sid] as? DriverTurnSource { src.queue.async { src.apply([t]) } }
        chatPushSoon(sid)
    }

    private func chatDelta(_ sid: SessionID, id: String, delta: String, thinking: Bool) {
        guard let st = chat.sessions[sid] else { return }
        chatMarkWorking(sid, st)
        if var t = st.streaming[id] {
            if thinking {
                var call = t.call ?? ReadableToolCall()
                call.output = (call.output ?? "") + delta
                t.call = call
            } else { t.text += delta; st.lastAgentText = t.text }
            st.streaming[id] = t
        } else {
            var t: ReadableTurn
            if thinking {
                guard let made = ReadableThinking.turn(id: id, text: delta, at: Date()) else { return }
                t = made
            } else {
                t = ReadableTurn(id: id, kind: .agent, text: delta, at: Date())
            }
            t.streaming = true
            if !thinking { st.lastAgentText = t.text }
            st.streaming[id] = t
            st.order.append(id)
        }
        if let src = readable.sources[sid] as? DriverTurnSource {
            src.queue.async { src.append(delta: delta, to: id, thinking: thinking) }
        }
        chatPushSoon(sid)
    }

    /// The agent started writing: the session is working, and an old error card is stale.
    private func chatMarkWorking(_ sid: SessionID, _ st: ChatSessionState) {
        if !st.turnActive { st.turnActive = true }
        guard var s = sessions[sid], s.state != .working, s.state != .needsInput, s.state != .exited else { return }
        for a in attention.values where a.sessionID == sid && (a.kind == .error || a.kind == .limit) { resolveAttention(a.id, by: .hook) }
        s.state = .working
        commit(s)
    }

    private func chatTurnCompleted(_ sid: SessionID) {
        guard let st = chat.sessions[sid] else { return }
        st.turnActive = false
        st.streaming = [:]
        st.order = []
        if let src = readable.sources[sid] as? DriverTurnSource { src.queue.async { src.settleAll() } }
        else if let src = readable.sources[sid] { src.queue.async { src.liveSteps.replaceStreaming([]); src.liveSteps.finishEchoes() } }
        chatPushNow(sid)
        // The numbers the status line gives a terminal session: context, window, cost, model (section 4.4).
        chatApplyMetrics(sid, st)
        if var s = sessions[sid], s.state != .exited {
            if s.state == .working || s.state == .starting { s.state = .done }
            if let m = st.lastAgentText?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                s.lastMessage = String(m.prefix(200))
            }
            st.lastAgentText = nil
            s.cacheHitRate = st.usage.cacheHitRate
            let u = st.usage
            if s.isCoordinator, u.hasTokens || u.turnTokens != nil {
                // The whole turn (every tool round) when the agent reports it, else its last API call.
                st.tokenTotal += u.turnTokens ?? (u.inputTokens + u.cacheReadTokens + u.cacheCreationTokens + u.outputTokens)
                accountCoordinatorTokens(s, total: st.tokenTotal)
            }
            st.usage.turnTokens = nil
            if u.inputTokens + u.outputTokens + u.cacheReadTokens > 0 {
                // One sample per turn: the usage the driver last reported.
                let sample = TelemetrySample(session: sid, harness: s.harnessID, model: s.model, input: u.inputTokens,
                                             output: u.outputTokens, cacheRead: u.cacheReadTokens,
                                             cacheCreation: u.cacheCreationTokens, overhead: 0, costUSD: 0, latencyMs: 0,
                                             at: Date().timeIntervalSince1970)
                DispatchQueue.global(qos: .utility).async { OTLPReceiver.shared.record(sample) }
                // The next turn's tokens start over; what describes the session (window, cost, model) stays.
                st.usage = ChatStreamUsage(contextWindow: st.usage.contextWindow, costUSD: st.usage.costUSD,
                                           model: st.usage.model)
            }
            commit(s)
            // Claude's Stop hook already saves a checkpoint; the others have no hook.
            if s.harnessID != "claude" { captureCheckpoint(for: s) }
        }
        if st.restartWhenIdle, st.queued.isEmpty {
            chatRestartNow(sid) { [weak self] problem in
                if let problem { self?.log("session \(sid.prefix(8)): restart failed: \(problem)") }
            }
            return
        }
        chatSendNextQueued(sid)
    }

    private func chatError(_ sid: SessionID, _ message: String, retryAfter: Date?) {
        guard chat.sessions[sid] != nil, let s = sessions[sid] else { return }
        // Not logged in, or the model was refused: the session can't go on, so it ends with a card.
        if retryAfter == nil, let kind = ChatFailureClassifier.classify(message, harness: s.harnessID) {
            chatFail(sid, kind: kind, message: message)
            return
        }
        log("session \(sid.prefix(8)): driver error: \(message.prefix(200))")
        let kind: AttentionKind = retryAfter != nil ? .limit : .error
        raise(Attention(sessionID: sid, kind: kind, title: String(message.prefix(160))))
    }

    /// The driven session ended (its process exited, or it was stopped): the same bookkeeping `finish` does for a PTY session.
    func chatEnded(_ s: inout Session, stopped: Bool, message: String?) {
        let sid = s.id
        chat.sessions[sid]?.driver = nil
        chat.sessions[sid] = nil
        s.state = .exited
        s.pid = nil
        s.endReason = stopped ? .stopped : .exited
        s.updateWaiting = nil
        s.restartPending = nil
        // Held messages survive a process that went away (they are sent when it resumes); a stop drops them.
        if stopped { s.queuedMessages = nil }
        if let message { s.lastMessage = message }
        s.backgroundTasks = backgroundTasksEndAll(sid)
        s.canResumeConversation = canResumeConversation(s) ? true : nil
        for a in attention.values where a.sessionID == sid { resolveAttention(a.id, by: .hook) }
        commit(s)
        statusSessionEnded(sid, keepClaudeID: true)
        releaseSlot(sid)
        launcher.sessionEnded(s)
        coordinationSessionEnded(s, restarting: false)
        usageSessionEnded(s)
        endToolSession(sid)
        log("session \(sid) exited (chat driver)")
    }

    /// `.stopSession` for a driven session.
    func chatStop(_ sid: SessionID) {
        guard chat.sessions[sid] != nil, var s = sessions[sid], s.state != .exited else { return }
        chatDrivers.detach(sessionID: sid)
        for (id, card) in chat.cards where card.sessionID == sid { chat.cards[id] = nil; resolveAttention(id, by: .hook) }
        chatPersistCards(sid)
        chatEnded(&s, stopped: true, message: nil)
    }

    /// The session was removed, or (`removed` false) a start failed after its driver was registered.
    func chatSessionRemoved(_ sid: SessionID, removed: Bool = true) {
        chat.sessions[sid] = nil
        chat.afterExit[sid] = nil
        for (id, card) in chat.cards where card.sessionID == sid { chat.cards[id] = nil }
        // A start that failed leaves the session ended, and its failure card still covers it.
        if removed {
            chat.backgroundTasks[sid] = nil
            chat.backgroundClearedAt[sid] = nil
            chat.lastAutoRestart[sid] = nil
            chatFailureSessionLeft(sid)
        }
    }

    // MARK: Pushing live text

    /// A burst of tokens coalesces: one push now, or one at the end of the 50 ms window.
    func chatPushSoon(_ sid: SessionID) {
        guard let st = chat.sessions[sid] else { return }
        let wait = max(0, st.lastPush.addingTimeInterval(ChatRuntime.pushInterval).timeIntervalSinceNow)
        if wait == 0 { chatPushNow(sid); return }
        guard !st.pushPending else { return }
        st.pushPending = true
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, let st = self.chat.sessions[sid], st.pushPending else { return }
            st.pushPending = false
            self.chatPushNow(sid)
        }
    }

    /// Hands the source the blocks being written, shapes the page the way a delta reader would get it and
    /// pushes it. Only while a reader has the conversation open (it has a source with a lease).
    func chatPushNow(_ sid: SessionID) {
        guard let st = chat.sessions[sid] else { return }
        st.lastPush = Date()
        guard let src = readable.sources[sid], src.leaseActive else { return }
        let streaming = st.order.compactMap { st.streaming[$0] }
        let cursor = st.pushCursor, since = st.pushRevision
        let driverOwned = src is DriverTurnSource
        let cid = src.conversationID
        let daemonQueue = queue
        src.queue.async { [weak self] in
            guard let self else { return }
            if !driverOwned { src.liveSteps.replaceStreaming(streaming) }
            src.liveSteps.prune(known: { src.holds($0) })
            var request = ReadableRequest(nil)
            request.delta = true; request.since = since; request.after = cursor
            let raw = src.pageWithLiveSteps(after: cursor)
            if !driverOwned { src.liveSteps.dropEchoes(writtenIn: raw.turns) }
            let page = ReadableDeltas.shape(raw, request, sid: sid, conversationID: cid, forward: true)
            daemonQueue.async {
                guard let st = self.chat.sessions[sid], self.readable.sources[sid] === src else { return }
                guard page.available else { return }
                st.pushCursor = page.cursor ?? st.pushCursor
                st.pushRevision = page.revision
                st.seq += 1
                self.broadcast(.readerDelta(sessionID: sid, seq: st.seq, page: page))
                // Older clients pull on this; at most a few times a second while text streams.
                if Date().timeIntervalSince(st.lastLegacy) >= ChatRuntime.legacyInterval || !st.turnActive {
                    st.lastLegacy = Date()
                    self.broadcast(.turnsChanged(sessionID: sid))
                }
            }
        }
    }

    /// For the Reader's own pull of a driver-owned source (ACP), shaped like a file source's reply.
    func readableFromDriverSource(_ c: Connection, _ rid: String, _ src: DriverTurnSource, request: ReadableRequest, sid: SessionID) {
        let daemonQueue = queue
        let cid = src.conversationID
        src.queue.async { [self] in
            let page: ReadableTurnsPage
            if let id = request.outputOf {
                page = ReadableDeltas.output(id, sid: sid, conversationID: cid) { src.log.turn(id) }
            } else if ReadableCursor.beforeID(request.after) != nil {
                let id = ReadableCursor.beforeID(request.after) ?? ""
                page = ReadableDeltas.shape(src.earlier(before: id, limit: 100), request, sid: sid, conversationID: cid, forward: false)
            } else {
                page = ReadableDeltas.shape(src.page(after: request.after), request, sid: sid, conversationID: cid, forward: true)
            }
            let json = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
            daemonQueue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
        }
    }

    // MARK: Cards

    func chatPermission(_ sid: SessionID, _ req: ChatControlRequest, _ cap: RequestResponseCapability) {
        guard chat.sessions[sid] != nil, let s = sessions[sid], s.state != .exited else { return }
        let id = UUID().uuidString
        let tool = req.toolName ?? "tool"
        let input = (req.inputJSON.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]) ?? [:]
        var card = ChatCard(sessionID: sid, requestID: req.requestID, tool: tool, subtype: req.subtype, input: input,
                            suggestionsJSON: req.suggestionsJSON, questions: nil, isPlan: false)
        var payload: [String: Any] = ["tool_name": tool, "tool_input": input]
        if let sug = req.suggestionsJSON.flatMap({ try? JSONSerialization.jsonObject(with: Data($0.utf8)) }) as? [Any] { payload["permission_suggestions"] = sug }
        var a: Attention
        if req.subtype == "can_use_tool", tool == ReadableToolName.question, let flow = ClaudeQuestionFlow(toolInput: input) {
            card.questions = flow
            a = flow.attention(sessionID: sid, id: id, payload: payload, createdAt: Date())
        } else if req.subtype == "can_use_tool", let made = PermissionCard.attention(payload: payload, sessionID: sid, id: id) {
            a = made
            if ReadableToolName.kind(tool) == .planProposal {
                card.isPlan = true
                a.planMarkdown = input["plan"] as? String
                a.title = "Approve the plan?"
                a.acceptsText = true
                a.options = a.options.filter { $0.role != .allowAlways }.map { o in
                    var o = o
                    if o.role == .allow { o.label = "Approve" }
                    if o.role == .deny { o.label = "Keep planning" }
                    return o
                }
            }
        } else {
            a = Self.genericCard(sid, id: id, req: req, input: input)
        }
        a.responseCapability = cap.rawValue
        chat.cards[id] = card
        chatPersistCards(sid)
        raise(a)
        if var cur = sessions[sid], cur.state != .exited {
            cur.state = .needsInput
            cur.lastMessage = a.title
            commit(cur)
        }
        log("session \(sid.prefix(8)): chat card for \(tool)")
    }

    /// Codex and ACP approvals, and anything Claude asks that has no special card.
    static func genericCard(_ sid: SessionID, id: AttentionID, req: ChatControlRequest, input: [String: Any]) -> Attention {
        func text(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let tool = req.toolName ?? "a tool"
        var title = "Allow \(tool)?"
        var lines: [String] = []
        switch req.subtype {
        case "item/commandExecution/requestApproval":
            title = "Run this command?"
            if let c = text("command") { lines.append(c) }
            if let cwd = text("cwd") { lines.append("In \(cwd)") }
        case "item/fileChange/requestApproval":
            title = "Apply these file changes?"
            if let r = text("reason") { lines.append(r) }
        default:
            if let tc = input["toolCall"] as? [String: Any], let t = tc["title"] as? String { lines.append(t) }
        }
        if let r = req.decisionReason { lines.append(r) }
        var a = Attention(id: id, sessionID: sid, kind: .permission, title: title,
                          detail: PermissionCard.capped(lines.joined(separator: "\n")),
                          options: [AttentionOption(id: PermissionCard.allowID, label: "Allow", keystrokes: "", isPrimary: true, role: .allow),
                                    AttentionOption(id: PermissionCard.denyID, label: "Deny", keystrokes: "", role: .deny)])
        // Codex and ACP agents offer an "always" choice (their session-scoped approval or `allow_always`).
        if req.suggestionsJSON != nil || req.subtype.hasPrefix("item/") {
            a.options.insert(AttentionOption(id: PermissionCard.alwaysID, label: "Allow for this session", keystrokes: "",
                                             role: .allowAlways), at: 1)
        }
        a.request = AttentionRequest(tool: tool)
        a.risk = .high
        return a
    }

    /// An answer to a card a driver raised. False: not a chat card (the usual paths take it).
    func answerChatCard(_ c: Connection, _ rid: String, _ a: Attention, optionID: String?, text: String?) -> Bool {
        // A failure card is not in `chat.cards`: Retry, Open in Terminal, Dismiss (Daemon+ChatFailures.swift).
        if a.failure != nil { answerFailureCard(c, rid, a, optionID: optionID); return true }
        guard var card = chat.cards[a.id] else { return false }
        let sid = a.sessionID
        var allow = false, deny = false
        var updatedInput: [String: Any]?
        var permissions: String?
        var message: String?
        if var flow = card.questions {
            switch flow.answer(optionID: optionID, text: text) {
            case nil:
                reply(c, rid, false, "unknown option"); return true
            case .ticked, .next:
                card.questions = flow
                chat.cards[a.id] = card
                var next = flow.attention(sessionID: sid, id: a.id, payload: ["tool_name": card.tool, "tool_input": card.input], createdAt: a.createdAt)
                next.responseCapability = a.responseCapability
                raise(next)
                reply(c, rid, true); return true
            case .finished(let answers):
                allow = true
                updatedInput = ClaudeQuestionFlow.answeredInput(card.input, answers: answers)
            }
        } else if let optionID {
            guard let opt = a.options.first(where: { $0.id == optionID }) else { reply(c, rid, false, "unknown option"); return true }
            switch opt.role {
            case .allow: allow = true
            case .allowAlways: allow = true; permissions = card.suggestionsJSON ?? "[\"always\"]"
            default: deny = true
            }
            // ExitPlanMode only goes ahead when the allow carries its input back.
            if allow, card.isPlan || card.subtype == "can_use_tool" { updatedInput = card.input }
            // "Keep planning" and other denials may carry the owner's words with them.
            let words = text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if deny { message = words ?? (card.isPlan ? "The user wants to keep planning." : PermissionCard.denyMessage) }
        } else if let text, a.acceptsText {
            // Words on a plan card are feedback: keep planning with them.
            deny = true
            message = text
        } else {
            reply(c, rid, false, "this prompt does not take that answer"); return true
        }
        _ = deny
        let inputJSON = updatedInput.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            .map { String(decoding: $0, as: UTF8.self) }
        // Live: straight to the agent. The request may be gone (the driver restarted): then a chat message.
        let delivered = (try? chatDrivers.replyPermission(sessionID: sid, requestID: card.requestID, allow: allow,
                                                          updatedInputJSON: inputJSON, message: message,
                                                          updatedPermissionsJSON: permissions)) ?? false
        if !delivered {
            guard chat.sessions[sid] != nil else { reply(c, rid, false, "That request is no longer waiting."); return true }
            var degraded = a
            degraded.responseCapability = RequestResponseCapability.message.rawValue
            degraded.version += 1
            raise(degraded)
            let note = allow ? "Yes, go ahead with \(card.tool)." : (message ?? "No, don't run \(card.tool).")
            _ = chatSend(sid, text: note, mode: nil, from: .user)
        }
        chat.cards[a.id] = nil
        chatPersistCards(sid)
        resolveAttention(a.id, by: c.kind)
        settleAfterHeld(sid)
        reply(c, rid, true)
        return true
    }

    // MARK: Messages

    enum ChatSendResult {
        case sent, queued(String?), steered, failed(String)
    }

    /// Delivers a message to a driven session. `mode` nil is a plain message: sent now when idle; when
    /// busy, steered if the driver can, else held.
    @discardableResult
    func chatSend(_ sid: SessionID, text raw: String, mode: MessageMode?, from source: DeliverySource) -> ChatSendResult {
        guard let st = chat.sessions[sid], chatDrivers.isActive(sid) else { return .failed("The session is not running.") }
        let text = DeliveryQueue.wrap(raw, from: source)
        guard !text.isEmpty else { return .failed("The message is empty.") }
        if !st.ready || st.handingOff { st.pending.append(text); return .queued(nil) }
        if !st.turnActive { return chatSendNow(sid, st, text) }
        let canSteer = chatDrivers.capabilities(for: sid)?.steer == true
        if mode != .queue, canSteer {
            do { try chatDrivers.steer(text, to: sid) } catch { return .failed("\(error)") }
            chatRecordOwner(sid, text)
            return .steered
        }
        let item = QueuedUserMessage(text: text, mode: mode ?? .queue)
        st.queued.append(item)
        chatQueueChanged(sid)
        return .queued(item.id)
    }

    private func chatSendNow(_ sid: SessionID, _ st: ChatSessionState, _ text: String) -> ChatSendResult {
        do { try chatDrivers.sendUserMessage(text, to: sid) } catch { return .failed("\(error)") }
        st.turnActive = true
        chatRecordOwner(sid, text)
        if var s = sessions[sid], s.state != .working, s.state != .exited {
            s.state = .working
            s.lastMessage = String(text.prefix(200))
            commit(s)
        }
        return .sent
    }

    /// Daemon-owned sources have no transcript to learn the owner's message from.
    private func chatRecordOwner(_ sid: SessionID, _ text: String) {
        backgroundTasksOwnerSpoke(sid)
        guard let any = readable.sources[sid] else { return }
        if let src = any as? DriverTurnSource {
            let t = ReadableTurn(id: "owner-" + UUID().uuidString, kind: .owner, text: text, at: Date())
            src.queue.async { src.apply([t]) }
        } else {
            // A transcript source (Claude) gets the message only once the CLI takes it in: show it now.
            // Not a message from another agent or a digest: the transcript shows those as cards, so
            // an owner bubble would be wrong and would never be matched.
            if ReadablePeerText.parse(text) == nil { any.queue.async { any.liveSteps.echo(ownerText: text) } }
        }
        chatPushSoon(sid)
    }

    /// The driver is ready: messages sent before it was go out, then a message held from an earlier run
    /// starts the next turn when nothing else did.
    func chatFlushPending(_ sid: SessionID) {
        guard let st = chat.sessions[sid], st.ready, !st.handingOff else { return }
        let all = st.pending
        st.pending = []
        for t in all {
            if !st.turnActive { _ = chatSendNow(sid, st, t) }
            else { st.queued.append(QueuedUserMessage(text: t, mode: .queue)); chatQueueChanged(sid) }
        }
        if !st.turnActive { chatSendNextQueued(sid) }
    }

    /// The turn ended: the next held message goes as the next turn.
    private func chatSendNextQueued(_ sid: SessionID) {
        guard let st = chat.sessions[sid], !st.handingOff, !st.queued.isEmpty else { return }
        let next = st.queued.removeFirst()
        chatQueueChanged(sid)
        _ = chatSendNow(sid, st, next.text)
    }

    func chatQueueChanged(_ sid: SessionID) {
        guard let st = chat.sessions[sid], var s = sessions[sid] else { return }
        let q = st.queued.isEmpty ? nil : st.queued
        guard s.queuedMessages != q else { return }
        s.queuedMessages = q
        commit(s)
    }

    /// `deliver` for a driven session (agent-to-agent messages, the Mac's reply box). Call on the daemon queue.
    /// `requireIdle` (slash commands, which can't ride along in a running turn) refuses while a turn runs,
    /// the answer the terminal path gives.
    func chatDeliver(_ text: String, to sid: SessionID, from source: DeliverySource, requireIdle: Bool = false) -> DeliveryOutcome {
        if requireIdle, let st = chat.sessions[sid], st.turnActive || st.handingOff {
            return .failed("The agent is busy. Try again when it is idle.")
        }
        if sessions[sid]?.isCoordinator == true, source != .user, let st = chat.sessions[sid], st.turnActive {
            return chatHoldForCoordinator(sid, st, text: text, from: source)
        }
        switch chatSend(sid, text: text, mode: nil, from: source) {
        case .sent, .steered: return .typed
        case .queued: return .queued
        case .failed(let m): return .failed(m)
        }
    }

    /// A digest or a worker's message for a chat coordinator that is busy: held (`MessageMode.queue`) and
    /// sent as the next turn, never steered into the running one (section 4.6, point 2).
    ///
    /// Why queue: a terminal coordinator gets these mid-turn as a hook's `additionalContext`, and in chat
    /// that path still works: the PreToolUse/PostToolUse/UserPromptSubmit hooks run in print mode, so a
    /// digest that is pending while the coordinator calls tools rides along (`digestRidesAlong`) as before.
    /// What reaches this point is a digest released while no hook came (one long tool call, or thinking).
    /// Steering it would write a second user message into Claude's stdin mid-turn, which Claude may run
    /// as a turn of its own, after a `result` the daemon already counted as the end of the turn; queued, it
    /// starts the next turn as soon as this one ends, which is what the terminal does when it types a
    /// queued digest at the idle prompt. Digests that pile up while the turn runs go as one message (one
    /// wake, not one each), the way `DigestCoalescer` keeps them in the terminal.
    private func chatHoldForCoordinator(_ sid: SessionID, _ st: ChatSessionState, text raw: String,
                                        from source: DeliverySource) -> DeliveryOutcome {
        let text = DeliveryQueue.wrap(raw, from: source)
        guard !text.isEmpty else { return .failed("The message is empty.") }
        let systemPrefix = DeliveryQueue.wrap("", from: .system)
        if source == .system, let i = st.queued.lastIndex(where: { $0.text.hasPrefix(systemPrefix) }) {
            st.queued[i].text += "\n\n" + String(text.dropFirst(systemPrefix.count))
        } else {
            st.queued.append(QueuedUserMessage(text: text, mode: .queue))
        }
        chatQueueChanged(sid)
        return .queued
    }

    /// A terminal session's exit, for a handoff that was waiting on it.
    func chatTerminalEnded(_ sid: SessionID) {
        guard let pending = chat.afterExit.removeValue(forKey: sid) else { return }
        guard var s = sessions[sid] else { pending.done("no such session"); return }
        s.chatMode = pending.toChat
        sessions[sid] = s
        resume(sid) { problem in pending.done(problem) }
    }
}

// MARK: Open cards across a restart, restart and compact

/// A card waiting for an answer, as kept on disk.
struct PersistedChatCard: Codable {
    var requestID: String
    var subtype: String
    var tool: String
    var inputJSON: String?
    var suggestionsJSON: String?
}

extension Daemon {
    private func openCardsURL(_ sid: SessionID) -> URL {
        URL(fileURLWithPath: launcherSessionDirectory(sid)).appending(path: "open-approvals.json")
    }

    /// Writes the cards still waiting on `sid` (and removes the file when there are none), so a daemon
    /// restart doesn't lose a question the owner hadn't answered.
    func chatPersistCards(_ sid: SessionID) {
        let url = openCardsURL(sid)
        let open = chat.cards.values.filter { $0.sessionID == sid }.map { card -> PersistedChatCard in
            let json = (try? JSONSerialization.data(withJSONObject: card.input, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
            return PersistedChatCard(requestID: card.requestID, subtype: card.subtype, tool: card.tool, inputJSON: json,
                                     suggestionsJSON: card.suggestionsJSON)
        }
        if open.isEmpty { try? FileManager.default.removeItem(at: url); return }
        guard let data = try? JSONEncoder().encode(open) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// After a start or resume: the cards left open by the earlier run come back. The old request is gone
    /// with its process, so they are raised as `message` cards: an answer goes to the agent as a chat message.
    func chatRestoreCards(_ sid: SessionID) {
        let url = openCardsURL(sid)
        guard chat.sessions[sid] != nil, let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([PersistedChatCard].self, from: data) else { return }
        try? FileManager.default.removeItem(at: url)
        for p in saved {
            let req = ChatControlRequest(requestID: p.requestID, subtype: p.subtype, toolName: p.tool,
                                         inputJSON: p.inputJSON, suggestionsJSON: p.suggestionsJSON)
            chatPermission(sid, req, .message)
        }
    }

    /// An ACP session id kept for resuming (never handed to the file-based reader, which would replace the
    /// daemon-owned turns).
    func noteDriverSessionID(_ id: String, for sid: SessionID) {
        guard !id.isEmpty, status.conversationIDs[sid] != id else { return }
        status.conversationIDs[sid] = id
        markDirty()
        if var s = sessions[sid], s.canResumeConversation != true { s.canResumeConversation = true; commit(s) }
    }

    /// Stops the driver (once its process has exited) and resumes the session with `chatMode`, the same
    /// conversation. One writer at a time: the new process starts only after the old one is gone.
    func chatStopAndResume(_ id: SessionID, chatMode: Bool, done: @escaping @Sendable (String?) -> Void) {
        Task { [self] in
            _ = await chatDrivers.handoffToTerminalAndWait(sessionID: id)
            queue.async {
                // The cards stay on disk: a restart brings them back as message cards.
                for (cardID, card) in self.chat.cards where card.sessionID == id { self.chat.cards[cardID] = nil; self.resolveAttention(cardID, by: .hook) }
                self.chat.sessions[id] = nil
                guard var cur = self.sessions[id] else { done("no such session"); return }
                cur.state = .exited
                cur.chatMode = chatMode
                cur.pid = nil
                // Keep the outbox intact. Resume refuses a switch to a terminal
                // while input is pending, including a late coordinator message.
                cur.driverCapabilities = nil
                cur.cacheHitRate = nil
                cur.restartPending = nil
                self.sessions[id] = cur
                self.statusSessionEnded(id, keepClaudeID: true)
                self.resume(id, done: done)
            }
        }
    }

    /// `.restartSession` for a driven session: the driver stops and the conversation resumes in place.
    func chatRestart(_ c: Connection, _ rid: String, _ id: SessionID, whenIdle: Bool) {
        guard let st = chat.sessions[id], var s = sessions[id] else { reply(c, rid, false, "session is not running"); return }
        guard !st.handingOff else { reply(c, rid, false, "A restart or handoff is already under way."); return }
        if whenIdle && Self.chatIsBusy(st, s) {
            st.restartWhenIdle = true
            if s.restartPending != true { s.restartPending = true; commit(s) }
            reply(c, rid, true); return
        }
        chatRestartNow(id) { [weak self] problem in
            guard let self else { return }
            self.queue.async { self.reply(c, rid, problem == nil, problem) }
        }
    }

    /// A chat agent is busy while a turn runs or a card waits on the owner. Unlike a terminal agent it has
    /// no prompt to reach, so one that never got a message (still `.starting`) is idle.
    static func chatIsBusy(_ st: ChatSessionState, _ s: Session) -> Bool {
        guard s.state != .exited else { return false }
        return st.turnActive || s.state == .needsInput || s.state == .waitingForResources
    }

    func chatRestartNow(_ id: SessionID, done: @escaping @Sendable (String?) -> Void) {
        guard let st = chat.sessions[id], let s = sessions[id] else { done("session is not running"); return }
        st.handingOff = true
        st.restartWhenIdle = false
        if st.turnActive { try? chatDrivers.interrupt(id) }
        chatStopAndResume(id, chatMode: s.chatMode ?? true, done: done)
    }

    /// `.setSessionModel` for a driven session, after the new choice is stored on `s`. A driver that can
    /// switch models while it runs (`liveModel`) is told directly; any other restarts onto the new model
    /// when it is next idle, which is what `chatRestart` does. One whose conversation can't be picked up by
    /// id keeps running: a restart would start it over with nothing.
    func chatSetModel(_ c: Connection, _ rid: String, _ s: Session, model: String?, effort: String?) {
        if s.driverCapabilities?.liveModel == true {
            do {
                try chatDrivers.setModel(for: s.id, model: model, effort: effort)
                reply(c, rid, true); return
            } catch ChatDriverError.unsupported {
                // Falls through to a restart.
            } catch {
                reply(c, rid, false, "\(error)"); return
            }
        }
        guard canResumeConversation(s) else { reply(c, rid, true); return }
        chatRestart(c, rid, s.id, whenIdle: true)
    }

    /// `.compact` for a driven session: the harness's own compaction through the driver, or a refusal.
    func chatCompact(_ c: Connection, _ rid: String, _ sid: SessionID) {
        guard let st = chat.sessions[sid] else { reply(c, rid, false, "The session is not running."); return }
        guard !st.turnActive else { reply(c, rid, false, "The agent is busy. Try again when it is idle."); return }
        do { try chatDrivers.compact(sid) } catch { reply(c, rid, false, "\(error)"); return }
        // Claude's /compact is a turn of its own, and ACP compacts by sending a prompt: a message sent meanwhile
        // must queue, not start a second prompt. The others report nothing that ends one.
        if st.kind == .claudePipe || st.kind == .acp { st.turnActive = true }
        reply(c, rid, true)
    }
}

// MARK: Numbers from the stream (section 4.4)

extension Daemon {
    /// The first real output from the driver: the agent started.
    func chatSaidSomething(_ sid: SessionID) {
        guard let st = chat.sessions[sid], !st.hasStarted else { return }
        st.hasStarted = true
    }

    /// A usage report. Reports merge (`ChatStreamUsage.merged`): ACP's context-only `usage_update` keeps the
    /// token counts of the last request, and a Claude `result` keeps the counts its messages gave. The
    /// session's numbers move with every report that changes them, so the context meter is live mid-turn.
    func chatUsage(_ sid: SessionID, _ u: ChatStreamUsage) {
        guard let st = chat.sessions[sid] else { return }
        // The usage ledger counts what the report adds (never for Claude: its transcript counts it). Before
        // the merge: a report repeating the last one still says something to the ledger's running total.
        if let l = u.ledger, st.kind != .claudePipe {
            let meter = u.contextTokens ?? st.usage.contextTokens
            usageDriverReported(sid, l, model: u.model ?? st.usage.model, context: meter)
        }
        let merged = st.usage.merged(with: u)
        guard merged != st.usage else { return }
        st.usage = merged
        chatApplyMetrics(sid, st)
    }

    /// Writes the driver's numbers into `Session.metrics`, the one place all drivers share. Values the
    /// driver hasn't reported keep what the session had (from an earlier run or a terminal status line).
    func chatApplyMetrics(_ sid: SessionID, _ st: ChatSessionState) {
        let u = st.usage
        let account = sessions[sid]?.accountID.flatMap { accounts[$0] }
        let claude = st.kind == .claudePipe
        updateMetrics(sid) { m, _ in
            Self.applyChatUsage(u, to: &m, costBase: claude ? st.costBase : nil, subscription: account.map { $0.effectiveAuth == .subscription },
                                now: Date())
        }
    }

    /// Pure, for tests. `costBase` set: the reported cost is this process's running total, added to what
    /// earlier runs cost. Nil: the reported cost is the session's whole cost (ACP's `usage_update`).
    static func applyChatUsage(_ u: ChatStreamUsage, to m: inout SessionMetrics, costBase: Double?, subscription: Bool?, now: Date) {
        let before = (m.costUSD, m.contextTokens, m.cacheHitPercent)
        if let v = u.model { m.model = v }
        // Tokens in the window now: the last request's prompt, cache reads and writes included.
        let prompt = u.inputTokens + u.cacheReadTokens + u.cacheCreationTokens
        if let t = u.contextTokens ?? (prompt > 0 ? prompt : nil) { m.contextTokens = t }
        if let w = u.contextWindow, w > 0 { m.contextWindow = w }
        if let t = m.contextTokens, let w = m.contextWindow, w > 0, u.contextTokens != nil || prompt > 0 || u.contextWindow != nil {
            m.contextPercent = min(Double(t) / Double(w) * 100, 100)
        }
        if let rate = u.cacheHitRate { m.cacheHitPercent = min(max(rate * 100, 0), 100) }
        if let c = u.costUSD { m.costUSD = (costBase ?? 0) + c }
        if m.cacheTTLSeconds == nil, let subscription { m.cacheTTLSeconds = subscription ? 3600 : 300 }
        if (m.costUSD, m.contextTokens, m.cacheHitPercent) != before { m.lastRequestAt = now }
    }

    /// The account's usage windows as the agent reported them: the bars in the account picker and the
    /// Usage view, which a terminal session's status line fed before.
    func chatRateLimits(_ sid: SessionID, _ windows: [UsageSnapshot]) {
        guard let s = sessions[sid] else { return }
        applyUsage(windows, accountID: s.accountID)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
