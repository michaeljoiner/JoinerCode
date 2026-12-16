import Foundation
import JoinerProtocol

// Picking up harness updates. Each process records the harness version it started with; when the
// installed version moves past it (the integration layer watches the executables and republishes
// harness infos), the session is marked `updateWaiting`. `.restartSession` stops the process and
// resumes the conversation in the same tab, now or the next time the agent is idle, so an update
// never interrupts work in progress.

extension Daemon {
    func installedVersion(_ harnessID: HarnessID) -> String? {
        harnessInfos.first { $0.id == harnessID }?.installedVersion
    }

    /// Ready or done: nothing in flight, nothing waiting on the user.
    static func isIdle(_ state: SessionState) -> Bool { state == .ready || state == .done }

    func handleRestart(_ c: Connection, _ rid: String, _ id: SessionID, whenIdle: Bool) {
        guard var s = sessions[id] else { reply(c, rid, false, "no such session"); return }
        if chat.sessions[id] != nil { chatRestart(c, rid, id, whenIdle: whenIdle); return }
        guard let l = live[id], !l.exited else {
            // Not running: restarting is resuming.
            handleResume(c, rid, id); return
        }
        if whenIdle && !Self.isIdle(s.state) {
            status.restartWhenIdle.insert(id)
            if s.restartPending != true { s.restartPending = true; commit(s) }
            reply(c, rid, true); return
        }
        restartNow(l) { [self] problem in reply(c, rid, problem == nil, problem) }
    }

    /// Stops the process; `finish` sees `restartAfterExit` and resumes it in place. Admission is asked
    /// first: a restart the governor would hold leaves the agent running (and the restart pending)
    /// instead of ending it with no way back. `done` gets nil once the process is being stopped.
    func restartNow(_ l: LiveSession, done: (@Sendable (String?) -> Void)? = nil) {
        let id = l.id
        guard !status.resuming.contains(id) else { done?(nil); return }   // already asking
        status.resuming.insert(id)
        Task { [self] in
            let verdict = await governor.admitAgentStart()
            queue.async { [self] in
                status.resuming.remove(id)
                guard let l = live[id], !l.exited else { done?(nil); return }
                if verdict.level == .hold {
                    let problem = "Restart held by resource governor: " + verdict.reasons.joined(separator: "; ")
                    log("session \(id): \(problem)")
                    // Still wanted: it is tried again the next time the agent goes idle.
                    status.restartWhenIdle.insert(id)
                    if var s = sessions[id] { s.restartPending = true; s.lastMessage = problem; commit(s) }
                    done?(problem); return
                }
                status.restartWhenIdle.remove(id)
                l.stopRequested = true
                l.restartAfterExit = true
                terminate(l)
                log("session \(id) restarting")
                done?(nil)
            }
        }
    }

    /// Called from `finish` once the process is gone. A failure shows on the session, not just in the log.
    func resumeAfterRestart(_ id: SessionID) {
        resume(id) { [self] problem in
            guard let problem else { return }
            queue.async { [self] in
                log("session \(id) restart failed: \(problem)")
                guard var s = sessions[id], s.state == .exited else { return }
                s.lastMessage = "Couldn't restart: \(problem)"
                commit(s)
            }
        }
    }

    /// What the agent still has running behind its prompt: subagents, and the background shells
    /// Claude counts at the bottom of its screen ("· 2 shells"). Nil when nothing. A restart now would
    /// end that work without a word.
    func backgroundWork(_ sid: SessionID) -> String? {
        var parts: [String] = []
        let subs = subagents.trackers[sid]?.entries.values.filter { $0.info.isRunning }.count ?? 0
        if subs > 0 { parts.append("\(subs) subagent\(subs == 1 ? "" : "s")") }
        if let text = live[sid]?.model?.screenText(),
           let m = text.split(separator: "\n").suffix(6).joined(separator: " ")
               .firstMatch(of: /(\d+) (shell|shells|background tasks?)\b/) {
            parts.append("\(m.1) \(m.2)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Called from `commit`: a session with a pending restart that just went idle restarts now, unless
    /// it still has work running in the background; then it looks again in a minute.
    func restartIfPendingAndIdle(old: Session?, new: Session) {
        guard status.restartWhenIdle.contains(new.id), Self.isIdle(new.state),
              old.map({ !Self.isIdle($0.state) }) ?? true,
              let l = live[new.id], !l.exited else { return }
        if let busy = backgroundWork(new.id) {
            log("session \(new.id): restart waits for its background work (\(busy))")
            let id = new.id
            queue.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, let s = self.sessions[id] else { return }
                self.restartIfPendingAndIdle(old: nil, new: s)
            }
            return
        }
        // Let the commit that made it idle reach clients before the process goes away.
        queue.async { [self] in
            guard status.restartWhenIdle.contains(new.id), let l = live[new.id], !l.exited,
                  let s = sessions[new.id], Self.isIdle(s.state) else { return }
            restartNow(l)
        }
    }

    /// After harness infos change: mark running sessions whose harness has a newer version installed.
    func markSessionsWaitingForUpdates() {
        for s in sessions.values where s.state != .exited {
            guard let started = s.harnessVersion, let now = installedVersion(s.harnessID) else { continue }
            let waiting = HarnessInfo.compareVersions(started, now) == .orderedAscending
            if (s.updateWaiting == true) != waiting {
                var t = s
                t.updateWaiting = waiting ? true : nil
                commit(t)
                if waiting { log("session \(s.id) has \(s.harnessID) \(started); \(now) is installed") }
            }
        }
    }
}

// MARK: After a daemon restart or crash

/// A session the previous daemon left running.
struct CutOffRun {
    var wasBusy: Bool
    /// The session's last state change under the old daemon (an idle one may be hours old).
    var lastSeen: Date
    /// When this daemon found it cut off, which is about when the restart happened.
    var foundAt = Date()
}

extension Daemon {
    /// Agents cut off within this long are brought back at start; older ones wait for their tab.
    static let resumeCutOffWithin: TimeInterval = 12 * 60 * 60

    /// Resumes the agents the last daemon left running, a few seconds apart so they don't all load at
    /// once. Each is told what happened as soon as it can take a message (`noteRestart`).
    func resumeCutOffSessions() {
        let now = Date()
        let due = cutOff.filter { now.timeIntervalSince($0.value.lastSeen) < Self.resumeCutOffWithin }
            .keys.compactMap { sessions[$0] }.filter { canResumeConversation($0) }
            .sorted { ($0.isCoordinator ? 0 : 1, $0.updatedAt) < ($1.isCoordinator ? 0 : 1, $1.updatedAt) }
        for (i, s) in due.enumerated() {
            queue.asyncAfter(deadline: .now() + 2 + 3 * Double(i)) { [weak self] in
                guard let self, self.sessions[s.id]?.state == .exited else { return }
                self.log("session \(s.id) was cut off by the last daemon; resuming it")
                self.resume(s.id) { [weak self] problem in
                    if let problem { self?.log("session \(s.id) didn't resume: \(problem)") }
                }
            }
        }
    }

    /// After a cut-off session is resumed: a note for agents that were mid-turn, delivered as soon as they
    /// can take a message. Idle agents lost nothing and aren't told (a notice makes each answer a turn).
    func noteRestart(_ s: Session) {
        // A request that was waiting on the owner got no answer; the agent hears that too.
        let unanswered = Self.lostRequestsNote(permissions.lost.removeValue(forKey: s.id) ?? [])
        guard let run = cutOff.removeValue(forKey: s.id) else { return }
        guard run.wasBusy else { log("session \(s.id): was idle at the restart, not told"); return }
        let when = run.foundAt.formatted(date: .omitted, time: .shortened)
        let text = "JoinerCode restarted around \(when) while you were working. Your shells, subagents and "
            + "running tool call were stopped. " + (unanswered.map { $0 + " " } ?? "")
            + "Check what was running and continue from where it stopped."
        _ = deliver(text: text, to: s.id, from: .system)
        log("session \(s.id): told it about the restart")
    }
}

