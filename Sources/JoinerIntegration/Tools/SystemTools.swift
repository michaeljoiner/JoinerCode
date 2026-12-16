import Foundation
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
import Synchronization

/// Lets the system tools name sessions ("<agent title> (<project name>)"). The daemon installs the lookup
/// when it is bound to its handle; until then ids are shown as they are.
public enum SessionNames {
    private static let lookup = Mutex<(@Sendable (SessionID) -> String?)?>(nil)
    public static func install(_ f: @escaping @Sendable (SessionID) -> String?) { lookup.withLock { $0 = f } }
    static func name(_ id: SessionID) -> String? { lookup.withLock { $0 }?(id) }
}

/// Sends JoinerCode's own messages to a session (the build slot is yours) by the daemon's route for
/// messages to sessions. The daemon installs it when it is bound to its handle; until then nothing is sent.
public enum SessionMessages {
    private static let sink = Mutex<(@Sendable (SessionID, String) -> Void)?>(nil)
    public static func install(_ f: @escaping @Sendable (SessionID, String) -> Void) { sink.withLock { $0 = f } }
    static func send(_ id: SessionID, _ text: String) { sink.withLock { $0 }?(id, text) }

    private static let coordinatorSink = Mutex<(@Sendable (SessionID, String) -> Void)?>(nil)
    /// Sends a copy to the coordinator of a worker's project (nothing for a coordinator or a lone agent).
    public static func installCoordinatorCopy(_ f: @escaping @Sendable (SessionID, String) -> Void) { coordinatorSink.withLock { $0 = f } }
    static func sendToCoordinator(about id: SessionID, _ text: String) { coordinatorSink.withLock { $0 }?(id, text) }
}

/// Subagents running on the Mac per agent ("Agent 1 (bible)", 9), from the daemon's tracker.
public enum SubagentLoad {
    private static let lookup = Mutex<(@Sendable () -> [(String, Int)])?>(nil)
    public static func install(_ f: @escaping @Sendable () -> [(String, Int)]) { lookup.withLock { $0 = f } }
    static func current() -> [(String, Int)] { lookup.withLock { $0 }?() ?? [] }
    /// Past this many at once, each new one competes for the same memory and CPU.
    static let comfortable = 4

    /// A line for system_status, nil when none run.
    static func line() -> String? {
        let load = current().filter { $0.1 > 0 }
        let total = load.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return nil }
        var s = "Subagents running: \(total) (" + load.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + ")."
        if total > comfortable {
            s += " Each is a full agent; past about \(comfortable) at once, start more only after some finish, and have long ones save progress to files as they go."
        }
        return s
    }
}

extension JoinerToolRouter {
    func systemStatus() async -> ToolOutput {
        let snap = await admission.currentSnapshot()
        let policy = await admission.policy
        // Text only: the snapshot's JSON repeated every line of it (1 to 2 KB per call, and agents call
        // this before every build) and no agent read it.
        var text = AgentBriefing.text(for: snap, policy: policy, holderName: SessionNames.name)
        if let subs = SubagentLoad.line() { text += "\n" + subs }
        let apps = await apkSims.owned.count
        if apps > 0 { text += "\napksim apps: \(apps) running, about \(String(format: "%.1f", Double(apps) * 0.3)) GB (no device lease)" }
        return ToolOutput(ok: true, blocks: [.text(text)])
    }

    /// One call waits at most `waitSlice` (see `JoinerToolRouter.waitSlice`); a heavy_job wait still queued
    /// then keeps its place and the session gets a message when the slot is free (`slotNotice`).
    func waitForResources(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let kind = try a.string("kind")
        let secs = min(Self.maxWaitSeconds, max(0, try a.int("timeoutSeconds", default: 600)))
        let timeout = Self.duration(seconds: secs)
        let granted: Bool
        switch kind {
        case "heavy_job":
            let resume = try Self.waitID(a)
            let result = await admission.acquireHeavyJobSliced(kind: .other, command: "wait_for_resources", sessionID: session,
                                                               reserveOnly: true, timeout: timeout, slice: waitSlice, resume: resume)
            switch result {
            case .granted(let t):
                // Keep the slot for this session while it calls heavy_job_begin, or another agent
                // queued a second later takes it first. One step, so a pump can't hand it on in between.
                if let session { await admission.releaseAndReserve(t, for: session, seconds: Self.slotReservation) }
                else { await admission.release(t) }
                granted = true
            case .stillQueued(let id, let ahead):
                try Task.checkCancellation()
                return .text(Self.stillQueued(tool: "wait_for_resources", id: id, ahead: ahead, what: "the build slot",
                                              then: "saying it is kept for you; then call heavy_job_begin once",
                                              context: await Self.queueContext(admission, waitID: id)))
            case .superseded:
                return .text(Self.superseded)
            case .gone:
                granted = false
            }
        case "device":
            let probe = "wait-probe-" + UUID().uuidString
            // Device waits end after one slice too; the place in line is not kept across calls.
            let slice = min(timeout, waitSlice)
            if await admission.acquireDevice(platform: .ios, id: probe, name: "wait_for_resources", sessionID: session, timeout: slice) != nil {
                await admission.releaseDevice(id: probe)
                granted = true
            } else if timeout > slice {
                try Task.checkCancellation()
                return .text("still_waiting: no device lease was free after \(Int(slice.components.seconds)) s. Call wait_for_resources once more with kind device to keep waiting (a device wait keeps no place in line).\n"
                             + (await Self.verdictLine(admission)))
            } else { granted = false }
        default:
            throw ToolError("Argument 'kind' must be heavy_job or device.")
        }
        try Task.checkCancellation()
        let v = await Self.verdictLine(admission)
        if granted {
            if kind == "device" {
                return .text("granted: a device lease is free now. Take it right away with sim_boot or emu_boot; nothing is reserved.\n\(v)")
            }
            return .text("granted: the build slot is free and kept for you for \(Int(Self.slotReservation)) s. Call heavy_job_begin now.\n\(v)")
        }
        return .text("timed_out after \(secs) s: no \(kind == "device" ? "device lease" : "heavy-job slot") became free.\n\(v)")
    }

    static let slotReservation: TimeInterval = 90

    private static func verdictLine(_ admission: AdmissionController) async -> String {
        let verdict = await admission.verdict(forHeavyWork: nil)
        return "Verdict: \(verdict.level.rawValue)" + (verdict.reasons.isEmpty ? "" : " - " + verdict.reasons.joined(separator: "; "))
    }

    /// A waitId that isn't one (a garbled copy) counts as none: the call takes its session's place or queues.
    static func waitID(_ a: ToolArgs) throws -> UUID? {
        guard let raw = try a.optString("waitId"), !raw.isEmpty else { return nil }
        return UUID(uuidString: raw.trimmingCharacters(in: .whitespaces))
    }

    /// Longest total wait one request may ask for (timeoutSeconds), across its calls.
    static let maxWaitSeconds = 7200

    /// Returned when one call's wait (`waitSlice`) ran out. The place stays in line and the daemon messages
    /// the session when the slot is granted (`slotNotice`), so the text rules out calling again and polling.
    /// `then` says what the message will ask for. `context` (what runs now, the verdict) goes above the last
    /// line, which stays "waitId: <id>".
    static func stillQueued(tool: String, id: UUID, ahead: Int, what: String, then: String? = nil, context: String? = nil) -> String {
        let next = then ?? "with this waitId; then call \(tool) once more with the same arguments and the waitId, and it starts at once"
        return "queued: position \(ahead + 1) for \(what). Your place in line is kept. You will get a message when the slot is yours, "
            + "\(next). Do other work or end your turn meanwhile. Do not call \(tool) again before that message, and do "
            + "not check system_status. To leave the line, call heavy_job_end with the waitId."
            + (context.map { "\n" + $0 } ?? "") + "\nwaitId: \(id.uuidString)"
    }

    /// An earlier call of the session whose place a newer call took over (its result can arrive late, from
    /// a call the harness moved to the background).
    static let superseded = "superseded: a newer call from this session holds this place in line now. Nothing to do for this one."

    /// What holds the slot, the wait estimate for `waitID` and the verdict, for a still-queued reply.
    /// The estimate saves the agent from checking ps or system_status to plan around the wait.
    static func queueContext(_ admission: AdmissionController, waitID: UUID? = nil) async -> String {
        let snap = await admission.currentSnapshot()
        let policy = await admission.policy
        var eta = ""
        if let waitID, let e = await admission.waitEstimate(for: waitID) {
            eta = "\nEstimated wait: \(e.phrase), from the estimates of the jobs ahead."
        }
        return AgentBriefing.heavyJobsLine(for: snap, policy: policy, holderName: SessionNames.name) + eta
            + "\n" + (await verdictLine(admission))
    }

    func heavyJobBegin(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let label = try a.string("label")
        let secs = min(Self.maxWaitSeconds, max(0, try a.int("timeoutSeconds", default: 3600)))
        let expected = try a.optInt("expected_minutes").map { min(max($0, 1), 600) }
        let resume = try Self.waitID(a)
        // `block` is for `joiner heavy`, a shell command that can wait: one call waits the whole timeout.
        let timeout = Self.duration(seconds: secs)
        let block = try a.bool("block", default: false)
        let weight = try Self.weight(a)
        let result = await admission.acquireHeavyJobSliced(kind: .other, command: label, sessionID: session, announced: true,
                                                           expectedMinutes: expected, weight: weight, timeout: timeout,
                                                           slice: block ? timeout : waitSlice, resume: resume)
        switch result {
        case .granted(let ticket):
            if Task.isCancelled { await admission.release(ticket); throw CancellationError() }
            await state.store(ticket: ticket, sessionID: session)
            if ticket.command != label {
                // A session holds one lock: a second heavy_job_begin gets the one it already has.
                return .text("jobId: \(ticket.id.uuidString)\nYou already hold the build slot (for \"\(ticket.command)\"); this is the same slot, "
                             + "not a second one. Your heavy commands run in it one at a time. " + Self.endObligation)
            }
            return .text("jobId: \(ticket.id.uuidString)\nBuild slot held for \"\(label)\". " + Self.endObligation)
        case .stillQueued(let id, let ahead):
            try Task.checkCancellation()
            var context = await Self.queueContext(admission, waitID: id)
            // A free build Mac is worth knowing about before settling in to wait (`block` is `joiner heavy`,
            // whose command can't move).
            // Not for a job that has to stay here (Gradle: build Macs have no Android SDK).
            if !block, BuildHostRouting.staysLocalReason(label) == nil, let note = await BuildHosts.queuedNote() {
                context += "\n" + note
            }
            return .text(Self.stillQueued(tool: "heavy_job_begin", id: id, ahead: ahead, what: "the build slot",
                                          then: "with the jobId; then run the job and call heavy_job_end with that jobId",
                                          context: context))
        case .superseded:
            return .text(Self.superseded)
        case .gone:
            try Task.checkCancellation()
            let v = await admission.verdict(forHeavyWork: nil)
            return .fail("Not granted within \(secs) s (timeoutSeconds). Call heavy_job_begin again to rejoin the line. "
                         + v.reasons.joined(separator: "; "))
        }
    }

    /// Turns a slot event that happened while no call waited into a message to the session. A granted
    /// heavy_job_begin slot is recorded first, so heavy_job_end takes the jobId the message gives.
    static func slotNotice(_ n: AdmissionController.SlotNotice, state: ToolState,
                           send: @Sendable (SessionID, String) -> Void,
                           coordinatorCopy: @Sendable (SessionID, String) -> Void = { SessionMessages.sendToCoordinator(about: $0, $1) }) async {
        let mins = { (s: TimeInterval) in Int((s / 60).rounded()) }
        switch n {
        case .granted(let t, let waitID, let reservation, let kept):
            guard let sid = t.sessionID else { return }
            let hold = "It is kept for you for \(mins(kept)) minutes; unused, it goes to the next agent."
            if reservation {
                send(sid, "The build slot is free and kept for you. Call heavy_job_begin once now (it returns the jobId at once), "
                     + "run your job, then call heavy_job_end. " + hold)
            } else if t.hook {
                send(sid, "Build slot granted for `\(t.command)`. Run that command again now; it starts at once. " + hold)
            } else if t.announced {
                await state.store(ticket: t, sessionID: sid)
                send(sid, "Build slot granted for \"\(t.command)\": jobId \(t.id.uuidString). Run it now, then call heavy_job_end "
                     + "with this jobId, even on failure. Do not call heavy_job_begin again. " + hold)
            } else {
                send(sid, "Build slot granted for \"\(t.command)\". Call the same tool again now with the same arguments and "
                     + "waitId \(waitID.uuidString); it starts at once. " + hold)
            }
        case .unusedGrantReleased(let t):
            guard let sid = t.sessionID else { return }
            _ = await state.takeTicket(t.id.uuidString, by: nil)
            send(sid, "The build slot granted for \"\(t.command)\" was not used in time and went to the next agent. "
                 + "If you still need it, call heavy_job_begin once; you will get a message when it is yours.")
        case .grantPassedOn(let t, let waitID, let kept):
            guard let sid = t.sessionID else { return }
            _ = await state.takeTicket(t.id.uuidString, by: nil)
            let again = t.hook ? "run `\(t.command)` again" : t.announced || t.command == "wait_for_resources"
                ? "call heavy_job_begin once" : "call the same tool again with waitId \(waitID.uuidString)"
            send(sid, "The build slot granted for \"\(t.command)\" was not used while others waited, so it went to the next agent. "
                 + "Your place is kept at the front of the line for \(max(1, mins(kept))) minutes: when you are ready, \(again) "
                 + "and you get the slot next; you will get a message if you have to wait.")
        case .placeExpired(let command, let sid):
            send(sid, "Your place in line for the build slot (\"\(command)\") ran out of time (timeoutSeconds) and was given up. "
                 + "If you still need the slot, call heavy_job_begin once.")
        case .stoppedByOwner(let t):
            guard let sid = t.sessionID else { return }
            _ = await state.takeTicket(t.id.uuidString, by: nil)
            send(sid, "The owner stopped \"\(t.command)\" from the build queue and its processes were ended. "
                 + "Its build slot is freed; there is no need to call heavy_job_end. Don't start it again on your own: "
                 + "carry on with other work, or tell the owner what you still need it for.")
        case .removedByOwner(let command, let sid):
            send(sid, "The owner took \"\(command)\" out of the build queue. Don't queue it again on your own: "
                 + "carry on with other work, or tell the owner what you still need it for.")
        case .looksStuck(let t, let idle, let stopIn):
            guard let sid = t.sessionID else { return }
            send(sid, "Your gated command `\(HeavyJobClassifier.label(t.command, limit: 120))` has used no CPU for \(idle) minutes and holds the build slot. "
                 + "If it is hung (a Gradle lock, a prompt waiting for input, a dead simulator), stop it now. "
                 + "If nothing changes it is stopped in about \(max(1, stopIn)) minutes so the queue can move.")
        case .stoppedStuck(let t, let idle):
            guard let sid = t.sessionID else { return }
            let text = "`\(HeavyJobClassifier.label(t.command, limit: 120))` used no CPU for \(idle) minutes, so it was stopped and its build slot freed. "
                + "Check why it hung before running it again (for Gradle: `./gradlew --stop`, then retry with --no-daemon)."
            send(sid, text)
            coordinatorCopy(sid, text)
        case .runningLong(let t, let minutes, let usual):
            guard let sid = t.sessionID else { return }
            send(sid, "`\(HeavyJobClassifier.label(t.command, limit: 120))` has held the build slot for \(minutes) minutes; runs like it usually take about \(usual). "
                 + "Others may be waiting. If it is not making progress, stop it.")
        case .queueHeld(let reasons, let sids, let nothingRunning):
            let why = reasons.joined(separator: "; ")
            let text = (nothingRunning ? "No build is running. " : "")
                + "The build queue is held by the Mac's resources, not by another job: \(why). "
                + "Your place in line is kept and it starts by itself once that clears; you will get a message. "
                + "Don't report another agent's build as the cause."
            for sid in sids { send(sid, text); coordinatorCopy(sid, text) }
        }
    }

    /// heavy_job_begin's `weight`: light, standard or exclusive; nil when not given (worked out from the label).
    static func weight(_ a: ToolArgs) throws -> HeavyJobWeight? {
        guard let raw = try a.optString("weight")?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        guard let w = HeavyJobWeight(rawValue: raw) else {
            throw ToolError("Argument 'weight' must be light, standard or exclusive.")
        }
        return w
    }

    /// The one line a granted heavy_job_begin carries about ending it.
    static let endObligation = "Call heavy_job_end with this jobId as soon as the job ends, even on failure: others wait for this slot."

    func heavyJobEnd(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let id = try a.string("jobId")
        let ticket: HeavyJobTicket
        switch await state.takeTicket(id, by: session) {
        case .taken(let t): ticket = t
        case .denied(let holder):
            return .fail("Job \(id) belongs to another agent, \(SessionNames.name(holder) ?? holder). Only the agent that began it can end it.")
        case .missing:
            // Still waiting in line (its heavy_job_begin may have gone to the background): leave the line.
            let cancelled = await admission.cancelQueued(id: id, session: session)
            if !cancelled.isEmpty {
                let what = cancelled.map { "\"\($0)\"" }.joined(separator: ", ")
                return .text("Cancelled the queued request for \(what). Its heavy_job_begin returns without the slot.")
            }
            return .text("Job \(id) is not held or queued (already released or unknown). Nothing to do.")
        }
        await admission.release(ticket)
        return .text("Released the heavy-job lock for \"\(ticket.command)\".")
    }
}
