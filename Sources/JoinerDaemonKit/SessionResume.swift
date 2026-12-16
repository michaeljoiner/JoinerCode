import Foundation
import JoinerProtocol

// Bringing an ended session back in the same tab. The session keeps its id, title, worktree,
// board task and metrics; only the process is new. With the harness's conversation id it reopens
// that conversation (Claude `--resume`, OpenCode `--session`, Antigravity `--conversation`, Pi's
// session file); without one it starts fresh in the same folder. Claude and OpenCode report the id
// through hooks and events; Antigravity and Pi write it to files the launcher reads back.
// The app calls this when you open a tab that a daemon restart cut off.

extension Daemon {
    func canResumeConversation(_ s: Session) -> Bool { status.conversationIDs[s.id] != nil }

    /// Records the harness's conversation id and tells clients the session can now be resumed.
    func noteConversationID(_ id: String, for sid: SessionID) {
        guard !id.isEmpty, status.conversationIDs[sid] != id else { return }
        status.conversationIDs[sid] = id
        markDirty()
        readableConversationChanged(sid)
        rescanSubagents(sid)   // a resumed conversation may already have subagents
        if var s = sessions[sid], s.canResumeConversation != true {
            s.canResumeConversation = true
            commit(s)
        }
    }

    /// Reads the id from the harness's own files when it keeps it there. Doesn't commit the session.
    func refreshConversationID(_ s: Session) {
        // An ACP thread ID came directly from the running driver. An older terminal
        // run in the same tab may have left another conversation in its locator log.
        if s.chatMode == true, ChatDriverKind.forHarness(s.harnessID) == .acp { return }
        guard let id = launcher.conversationID(for: s), !id.isEmpty, status.conversationIDs[s.id] != id else { return }
        status.conversationIDs[s.id] = id
        markDirty()
    }

    func handleResume(_ c: Connection, _ rid: String, _ id: SessionID) {
        resume(id) { [self] problem in reply(c, rid, problem == nil, problem) }
    }

    /// Starts an ended session again in place. `done` gets nil on success or the reason it didn't.
    func resume(_ id: SessionID, inTerminal: Bool = false, done: @escaping @Sendable (String?) -> Void) {
        guard let s = sessions[id] else { done("no such session"); return }
        if let l = live[id], !l.exited { done(nil); return }   // already running
        if chat.sessions[id] != nil { done(nil); return }
        guard s.state == .exited else { done(nil); return }
        guard projects[s.projectID] != nil else { done("no such project"); return }
        guard FileManager.default.fileExists(atPath: s.cwd) else {
            done("Its folder is gone (\(s.cwd)). Start a new agent instead."); return
        }
        // A second click while admission is pending is a no-op.
        guard !status.resuming.contains(id) else { done(nil); return }
        status.resuming.insert(id)
        Task { [self] in
            let verdict = await governor.admitAgentStart()
            queue.async {
                self.status.resuming.remove(id)
                done(self.finishResume(id, verdict, inTerminal: inTerminal))
            }
        }
    }

    /// Returns an error message, or nil when the process started.
    private func finishResume(_ id: SessionID, _ verdict: AdmissionVerdict, inTerminal: Bool) -> String? {
        guard var s = sessions[id], s.state == .exited, let project = projects[s.projectID] else { return nil }
        if verdict.level == .hold { return "Held by resource governor: " + verdict.reasons.joined(separator: "; ") }
        let account = s.accountID.flatMap { accounts[$0] }
        let migrating = config.terminalFirst && s.chatMode == true
        if migrating {
            guard s.accountID == nil || account?.harnessID == s.harnessID else {
                return "Restore this agent's account before reopening it."
            }
            guard let kind = ChatDriverKind.forHarness(s.harnessID),
                  ChatDriverKind.canHandoffToTerminal(kind, harness: s.harnessID),
                  s.driverCapabilities?.canHandoffToTerminal != false else {
                return "This conversation needs the previous chat runtime."
            }
            if s.harnessID == "pi" {
                // Pi resumes the per-tab file, not an arbitrary ID passed as an argument.
                guard let fileID = launcher.conversationID(for: s), !fileID.isEmpty,
                      status.conversationIDs[id] == nil || status.conversationIDs[id] == fileID else {
                    return "Pi's session file is missing or belongs to a different conversation."
                }
                status.conversationIDs[id] = fileID
            }
        } else {
            refreshConversationID(s)
        }
        var conversation = status.conversationIDs[id]
        // Claude saves a conversation only after the first message; resuming one it never saved
        // exits at once ("No conversation found"), so a tab that was never used starts fresh.
        if s.harnessID == "claude", let c = conversation {
            // The default account's claude inherits joinerd's environment, CLAUDE_CONFIG_DIR included.
            let path = Self.claudeTranscriptPath(configDir: account?.configDir, cwd: s.cwd, conversationID: c,
                                                 defaultConfigDir: readable.defaultConfigDir ?? Self.inheritedClaudeConfigDir)
            if path.map({ !FileManager.default.fileExists(atPath: $0) }) ?? true {
                log("session \(id): Claude conversation \(c) is unavailable")
                conversation = nil
            }
        }
        if migrating, conversation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return "Can't reopen this conversation. The original session is preserved."
        }
        let mode = config.terminalFirst || inTerminal ? false : ChatModePolicy.modeOnResume(s, canResumeByID: conversation != nil,
                                               project: project.launchDefaults?[s.harnessID],
                                               global: harnessInfos.first { $0.id == s.harnessID }?.launchDefaults,
                                               coordinatorChat: config.coordinatorChat)
        if mode != true, s.queuedMessages?.isEmpty == false {
            return "This session has unsent messages. Send or cancel them in the previous chat runtime before switching."
        }
        // Publish the transition only after the replacement process has started.
        s.chatMode = mode
        if mode != true { s.driverCapabilities = nil; s.cacheHitRate = nil }
        let options = LaunchOptions(resumeSessionID: conversation, forkSession: false, cwd: s.cwd)

        // Drop the finished process record; its output is already in the transcript.
        if let old = live.removeValue(forKey: id) {
            for a in Array(old.attachers.values) { closeConnection(a) }
        }

        s.state = .starting
        s.startedAt = .now
        s.runs = (s.runs ?? 1) + 1
        s.harnessVersion = installedVersion(s.harnessID)
        s.updateWaiting = nil
        s.restartPending = nil
        s.endReason = nil
        s.lastMessage = nil
        s.activity = nil
        s.canResumeConversation = conversation != nil ? true : nil
        do {
            let spec = try launchSpecFor(session: s, project: project, account: account, initialPrompt: nil, options: options)
            // A chat this launch can't drive runs in a terminal; the session says so.
            if spec.chatDriver == nil, s.chatMode == true {
                guard s.queuedMessages?.isEmpty != false else {
                    return "This session has unsent messages and its chat driver is unavailable."
                }
                s.chatMode = nil
            }
            s.pid = try launchProcess(&s, spec: spec, firstMessage: nil, resumeID: conversation)
        } catch {
            launcher.sessionEnded(s)
            chatLaunchFailed(s.id)
            return "Couldn't start it again: \(error)"
        }
        transcripts.append(id, Self.resumeMarker(resumed: conversation != nil))
        commit(s)
        // Back by any route (Retry, Resume, a handoff): it leaves its failure card.
        chatFailureSessionLeft(id)
        log("session \(id) resumed" + (conversation != nil ? " (conversation \(conversation ?? ""))" : " (fresh)"))
        if conversation != nil { noteRestart(s) } else { cutOff[id] = nil }
        return nil
    }

    /// `CLAUDE_CONFIG_DIR` from joinerd's own environment, which sessions without an account dir inherit.
    static var inheritedClaudeConfigDir: String? {
        ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A dim rule in the saved output between runs.
    static func resumeMarker(resumed: Bool, at date: Date = .now) -> Data {
        let when = date.formatted(date: .abbreviated, time: .shortened)
        let text = resumed ? "Resumed \(when)" : "Started again \(when)"
        return Data("\r\n\u{1b}[0m\u{1b}[2m\u{2500}\u{2500} \(text) \u{2500}\u{2500}\u{1b}[0m\r\n".utf8)
    }

    /// Attach to a session with no process in this daemon: replay its saved output, then close.
    /// The replay starts at the last clean full-screen frame (or the last 512 KB) and keeps the
    /// final frame of a full-screen app that left the alternate screen on exit (AttachReplay.swift).
    func replayTranscript(_ c: Connection, _ sid: SessionID) -> Bool {
        guard let s = sessions[sid], let saved = transcripts.rawTail(sid, limit: ReplayPlanner.endedSearch) else { return false }
        c.writer.write(ReplayPlanner.planSaved(saved.data, isWholeStream: saved.whole,
                                               agentOwnsTerminal: Self.agentOwnsTerminal(s)).data)
        closeAfterFlush(c)
        return true
    }
}
