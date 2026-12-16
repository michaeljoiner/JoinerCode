import Foundation
import JoinerProtocol

extension Daemon {
    /// interruptSession, messageWithMode, editQueuedMessage and handoffSession.
    func handleChatCommand(_ c: Connection, _ rid: String, _ command: Command) {
        switch command {
        case .interruptSession(let id):
            handleInterrupt(c, rid, id)
        case .messageWithMode(let sid, let text, let mode):
            handleMessageWithMode(c, rid, sid, text, mode)
        case .editQueuedMessage(let sid, let messageID, let text):
            handleEditQueued(c, rid, sid, messageID, text)
        case .handoffSession(let id, let toChat):
            handleHandoff(c, rid, id, toChat: toChat)
        default:
            reply(c, rid, false, "This daemon doesn't support that yet.")
        }
    }

    // MARK: Interrupt

    /// Stops the current turn and keeps the session. A chat driver gets its protocol's interrupt (Claude's
    /// control request, Codex `turn/interrupt`, ACP `session/cancel`); a terminal agent gets Escape.
    private func handleInterrupt(_ c: Connection, _ rid: String, _ id: SessionID) {
        guard let s = sessions[id], s.state != .exited else { reply(c, rid, false, "session is not running"); return }
        if chat.sessions[id] != nil {
            do { try chatDrivers.interrupt(id) } catch { reply(c, rid, false, "could not interrupt: \(error)"); return }
            reply(c, rid, true); return
        }
        guard let l = live[id], !l.exited else { reply(c, rid, false, "session is not running"); return }
        l.writer.write(Data([0x1b]))
        reply(c, rid, true)
    }

    // MARK: Queue and steer

    private func handleMessageWithMode(_ c: Connection, _ rid: String, _ sid: SessionID, _ text: String, _ mode: MessageMode) {
        guard let s = sessions[sid], s.state != .exited else { reply(c, rid, false, "session is not running"); return }
        guard chat.sessions[sid] != nil else {
            // A terminal agent: the usual delivery decides (typed now, or held until it is idle).
            handleMessage(c, rid, sid, text)
            return
        }
        let result = chatSend(sid, text: text, mode: mode, from: .user)
        let body: MessageWithModeReply
        switch result {
        case .failed(let m): reply(c, rid, false, m); return
        case .sent: body = MessageWithModeReply(delivery: "typed")
        case .steered: body = MessageWithModeReply(delivery: "steered")
        case .queued(let id): body = MessageWithModeReply(delivery: "queued", queuedMessageID: id)
        }
        autoTitleReaderMessage(text, sessionID: sid)
        let json = (try? JoinerWire.encoder.encode(body)).map { String(decoding: $0, as: UTF8.self) }
        reply(c, rid, true, payload: json)
    }

    private func handleEditQueued(_ c: Connection, _ rid: String, _ sid: SessionID, _ messageID: String, _ text: String?) {
        guard let st = chat.sessions[sid], let i = st.queued.firstIndex(where: { $0.id == messageID }) else {
            reply(c, rid, false, "That message is no longer queued."); return
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { st.queued.remove(at: i) } else { st.queued[i].text = DeliveryQueue.sanitize(trimmed) }
        chatQueueChanged(sid)
        reply(c, rid, true)
    }

    // MARK: Handoff

    /// Moves a session between chat and a terminal with one writer at a time. The old writer has exited
    /// before the new one starts, and both read and write the harness's own transcript, so the Reader shows
    /// every message once: nothing is replayed from memory.
    private func handleHandoff(_ c: Connection, _ rid: String, _ id: SessionID, toChat: Bool) {
        guard let s = sessions[id] else { reply(c, rid, false, "no such session"); return }
        let finish: @Sendable (String?) -> Void = { [weak self] problem in
            guard let self else { return }
            self.queue.async {
                let json = (try? JoinerWire.encoder.encode(HandoffResult(chatMode: self.sessions[id]?.chatMode == true)))
                    .map { String(decoding: $0, as: UTF8.self) }
                self.reply(c, rid, problem == nil, problem, payload: problem == nil ? json : nil)
            }
        }
        if toChat && config.terminalFirst { reply(c, rid, false, "New agents run in terminals."); return }
        if toChat {
            guard ChatModePolicy.allowsChat(harness: s.harnessID, role: s.role, coordinatorChat: config.coordinatorChat) else {
                reply(c, rid, false, "This agent has no chat mode."); return
            }
            if chat.sessions[id] != nil { finish(nil); return }
            if s.state == .exited {
                var next = s; next.chatMode = true; sessions[id] = next
                resume(id, done: finish); return
            }
            guard let l = live[id], !l.exited else { reply(c, rid, false, "session is not running"); return }
            guard chat.afterExit[id] == nil else { reply(c, rid, false, "A handoff is already under way."); return }
            // The terminal agent exits first (SIGTERM lets it save its conversation); chat resumes it from there.
            chat.afterExit[id] = ChatHandoffAfterExit(toChat: true, done: finish)
            l.stopRequested = true
            terminate(l)
            return
        }
        guard let st = chat.sessions[id] else {
            // Already a terminal session (or ended).
            if s.chatMode != true { finish(nil); return }
            if s.state == .exited {
                guard s.driverCapabilities?.canHandoffToTerminal != false else {
                    reply(c, rid, false, "This agent can't be opened in a terminal."); return
                }
                resume(id, inTerminal: true, done: finish); return
            }
            reply(c, rid, false, "session is not running"); return
        }
        guard s.driverCapabilities?.canHandoffToTerminal != false else {
            reply(c, rid, false, "This agent can't be opened in a terminal."); return
        }
        guard st.queued.isEmpty else { reply(c, rid, false, "Send or cancel the queued messages first."); return }
        guard !st.handingOff else { reply(c, rid, false, "A handoff is already under way."); return }
        st.handingOff = true
        if st.turnActive { try? chatDrivers.interrupt(id) }
        Task { [self] in
            // Returns once the process has exited, so the terminal never shares a transcript with it.
            _ = await chatDrivers.handoffToTerminalAndWait(sessionID: id)
            queue.async {
                for (cardID, card) in self.chat.cards where card.sessionID == id { self.chat.cards[cardID] = nil; self.resolveAttention(cardID, by: .hook) }
                self.chat.sessions[id] = nil
                guard var cur = self.sessions[id] else { finish("no such session"); return }
                cur.state = .exited
                cur.pid = nil
                self.sessions[id] = cur
                self.statusSessionEnded(id, keepClaudeID: true)
                self.resume(id, inTerminal: true) { [weak self] problem in
                    if problem != nil, let self {
                        self.queue.async { [weak self] in
                            if let self, let exited = self.sessions[id], exited.state == .exited { self.commit(exited) }
                        }
                    }
                    finish(problem)
                }
            }
        }
    }
}
