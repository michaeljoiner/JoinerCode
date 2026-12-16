import Foundation
import JoinerProtocol

// The Coordinator's daily token budget and the "worker stuck" digest.
//
// Budget: Claude's status line reports the conversation's running input and output token totals.
// Each increase of the Coordinator's totals is added to the project's ledger for the local day. Over
// the project's `coordinatorDailyTokens`, digests are held instead of waking the Coordinator, the user
// gets one notice that day, and the held digest goes out the next day or as soon as the budget is raised.
//
// Stuck: a worker that is working but sends no hooks, prompts or status changes for `stuckAfter`
// gets one digest line. Only while the project has a Coordinator and the worker is working is a
// timer armed (one per worker, re-armed lazily when it fires), so idle projects run nothing.

struct ProgressWatch {
    var last: Date
    var work: DispatchWorkItem?
    var reported = false
    /// When the tool call in flight began (PreToolUse without its PostToolUse yet), nil between calls.
    var toolSince: Date?
}

struct TokenLedger: Equatable, Codable {
    var day: String
    var used: Int = 0
    /// Last running total seen per Coordinator session.
    var last: [SessionID: Int] = [:]

    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Adds the growth of `total` since the last sample. The first sample of a session counts in full
    /// only when `countFirst` (a conversation that started today); a resumed one starts its baseline.
    /// A smaller total (a new conversation after `/clear`) becomes the new baseline and counts in full.
    mutating func record(session: SessionID, total: Int, countFirst: Bool, now: Date) {
        let today = Self.dayKey(now)
        if day != today { day = today; used = 0 }
        if let prev = last[session] {
            used += total >= prev ? total - prev : total
        } else if countFirst {
            used += total
        }
        last[session] = total
    }

    func used(on date: Date) -> Int { day == Self.dayKey(date) ? used : 0 }
}

extension Daemon {
    // MARK: Budget

    static func coordinatorLimit(_ project: Project?) -> Int {
        project?.coordinatorDailyTokens ?? ProjectPRSettings.defaultCoordinatorDailyTokens
    }

    /// Running input plus output totals from a status line payload.
    static func statusLineTokenTotal(_ payload: Data) -> Int? {
        guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let w = obj["context_window"] as? [String: Any] else { return nil }
        func n(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }
        let input = n(w["total_input_tokens"]), output = n(w["total_output_tokens"])
        guard input != nil || output != nil else { return nil }
        return (input ?? 0) + (output ?? 0)
    }

    func accountCoordinatorTokens(_ s: Session, payload: Data) {
        guard let total = Self.statusLineTokenTotal(payload) else { return }
        accountCoordinatorTokens(s, total: total)
    }

    /// `total`: the input and output tokens the session's process has used so far, from a status line or,
    /// for a chat session, summed by the daemon at each turn's end (`chatTurnCompleted`). A smaller total
    /// than last time is a new process, counted from zero.
    func accountCoordinatorTokens(_ s: Session, total: Int) {
        let now = Date()
        var ledger = coord.extras.ledgers[s.projectID] ?? TokenLedger(day: TokenLedger.dayKey(now))
        let countFirst = Calendar.current.isDate(s.startedAt, inSameDayAs: now) && (s.runs ?? 1) == 1
        ledger.record(session: s.id, total: total, countFirst: countFirst, now: now)
        guard ledger != coord.extras.ledgers[s.projectID] else { return }
        coord.extras.ledgers[s.projectID] = ledger
        // Persisted, so a restart doesn't zero the day; status lines tick often, so the save waits.
        markDirty(within: 30)
        let limit = Self.coordinatorLimit(projects[s.projectID])
        if limit > 0, ledger.used >= limit, coord.extras.budgetNoticeDay[s.projectID] != ledger.day {
            coord.extras.budgetNoticeDay[s.projectID] = ledger.day
            log("project \(s.projectID): coordinator over its daily budget (\(ledger.used) of \(limit) tokens)")
            upsertProposal(Proposal(
                projectID: s.projectID, sessionID: s.id, kind: .notice,
                title: "The Coordinator used today's token budget",
                body: "It used about \(Self.compactTokens(ledger.used)) of \(Self.compactTokens(limit)) tokens today. "
                    + "JoinerCode stops waking it with digests until tomorrow. You can still talk to it, "
                    + "or raise the budget from the Coordinator tab's menu."))
        }
    }

    static func compactTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000).replacingOccurrences(of: ".0M", with: "M") }
        if n >= 1_000 { return "\(n / 1_000)k" }
        return "\(n)"
    }

    /// Whether a digest may wake the Coordinator now. When not, holds the project's digest until the
    /// next day (one work item at midnight, only while held).
    func coordinatorWithinBudget(_ c: Session) -> Bool {
        let project = c.projectID
        let limit = Self.coordinatorLimit(projects[project])
        let now = Date()
        let used = coord.extras.ledgers[project]?.used(on: now) ?? 0
        if limit <= 0 || used < limit {
            coord.extras.budgetHeld.remove(project)
            return true
        }
        if coord.extras.budgetHeld.insert(project).inserted {
            log("project \(project): holding coordinator digests (over today's budget)")
            let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 5),
                                                     matchingPolicy: .nextTime) ?? now.addingTimeInterval(3600)
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.coord.extras.budgetHeld.remove(project)
                self.coord.digestTimers[project] = nil
                // Re-run the normal path: a fresh window flush when events are waiting.
                if let c = self.coordinatorSession(in: project), self.coordinatorWithinBudget(c),
                   self.coord.digests[project]?.events.isEmpty == false {
                    self.enqueueDigestFlushSoon(project)
                }
            }
            coord.digestTimers[project]?.cancel()
            coord.digestTimers[project] = w
            queue.asyncAfter(deadline: .now() + max(1, midnight.timeIntervalSince(now)), execute: w)
        }
        return false
    }

    /// For `enqueueDigest`: the digest was held for the budget and may go out now (the budget was raised).
    func digestHeldAndNowAllowed(_ project: ProjectID) -> Bool {
        guard coord.extras.budgetHeld.contains(project), let c = coordinatorSession(in: project) else { return false }
        return coordinatorWithinBudget(c)
    }

    private func enqueueDigestFlushSoon(_ project: ProjectID) {
        guard let first = coord.digests[project]?.events.first else { return }
        // Re-adding an existing key keeps one entry and arms the normal window timer.
        coord.extras.budgetHeld.insert(project)
        enqueueDigest(project, first)
    }

    // MARK: Stuck workers

    /// Any sign that a worker is moving: a hook, a prompt, a state or activity change.
    func noteProgress(_ s: Session) {
        guard !s.isCoordinator else { return }
        let now = Date()
        var p = coord.extras.progress[s.id] ?? ProgressWatch(last: now)
        p.last = now
        p.reported = false
        let watch = s.state == .working && coordinatorSession(in: s.projectID) != nil
        if watch {
            if p.work == nil { p.work = armStuckCheck(s.id, at: now.addingTimeInterval(coord.extras.stuckAfter)) }
        } else {
            p.work?.cancel(); p.work = nil
        }
        coord.extras.progress[s.id] = p
    }

    static let longToolLimit: TimeInterval = 3600

    /// PreToolUse starts a tool call, anything that ends it clears it.
    func noteTool(_ sid: SessionID, running: Bool) {
        guard var p = coord.extras.progress[sid] else { return }
        p.toolSince = running ? (p.toolSince ?? Date()) : nil
        coord.extras.progress[sid] = p
    }

    private func armStuckCheck(_ sid: SessionID, at date: Date) -> DispatchWorkItem {
        let w = DispatchWorkItem { [weak self] in self?.stuckCheck(sid) }
        queue.asyncAfter(deadline: .now() + max(0.05, date.timeIntervalSinceNow), execute: w)
        return w
    }

    private func stuckCheck(_ sid: SessionID) {
        guard var p = coord.extras.progress[sid] else { return }
        p.work = nil
        defer { coord.extras.progress[sid] = p }
        guard let s = sessions[sid], s.state == .working, live[sid].map({ !$0.exited }) ?? false,
              coordinatorSession(in: s.projectID) != nil else { return }
        let idle = Date().timeIntervalSince(p.last)
        if idle < coord.extras.stuckAfter {
            p.work = armStuckCheck(sid, at: p.last.addingTimeInterval(coord.extras.stuckAfter))
            return
        }
        guard !p.reported else { return }
        // Waiting in the heavy job queue, a long build under a lease, or one long tool call (a wait_for_resources,
        // a test run, a subagent) is progress, not a stall. Look again later; a tool call stuck for
        // over an hour is reported anyway.
        let inHeavyJob = system?.heavyJobs.contains(where: { $0.sessionID == sid }) == true
        let inTool = p.toolSince.map { Date().timeIntervalSince($0) < Self.longToolLimit } ?? false
        if inHeavyJob || inTool {
            p.work = armStuckCheck(sid, at: Date().addingTimeInterval(coord.extras.stuckAfter))
            return
        }
        p.reported = true
        let minutes = max(1, Int((idle / 60).rounded()))
        enqueueDigest(s.projectID, DigestEvent(key: "stuck:" + sid, title: s.title, kind: .stuck(minutes: minutes, activity: s.activity)))
    }
}
