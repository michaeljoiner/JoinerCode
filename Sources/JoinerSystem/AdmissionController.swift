import Darwin
import Foundation
import JoinerProtocol

public struct HeavyJobTicket: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let kind: HeavyJobKind
    public let command: String
    public let sessionID: SessionID?
    public var pid: Int32?
    public let since: Date
    /// Taken up front by an agent for a job it runs itself (heavy_job_begin), so that session's
    /// own heavy commands run inside it.
    public var announced = false
    /// How long the holder said it would take.
    public var expectedMinutes: Int?
    /// Taken by an agent's PreToolUse hook. Held while its tool call runs and, once the call is over,
    /// while the heavy process it started is alive (a background build keeps its slot).
    public var hook = false
    /// The hook's tool call has not reported PostToolUse yet.
    public var callOpen = false
    /// The hook's tool call (`tool_use_id`), so its PostToolUse ends this ticket and no other.
    public var toolUseID: String?
    /// Runs inside its session's announced slot (that ticket's id) and takes no slot of its own. A slot
    /// covers one such job at a time; one that outlives its slot counts as a slot again.
    public var nestedIn: UUID?
    /// How much of the shared pool it takes (`HeavyJobPool`).
    public var weight: HeavyJobWeight = .standard
    /// It went beside a full pool because it is short and light.
    public var rodeAlong = false
    /// How long it waited in line before it was granted, when it waited.
    public var waitedSeconds: TimeInterval?
}

/// A device lease read back from disk at daemon start and still booted.
public struct RestoredDevice: Sendable {
    public var lease: DeviceLease
    /// Taken by a hook for a shell boot rather than by sim_boot / emu_boot.
    public var hook: Bool
    /// The emulator's adb serial, when known.
    public var serial: String?
}

/// Gates heavy work (builds, encodes, booted devices) so the machine never runs out of memory.
/// Waiters are served FIFO. While anyone waits, the controller wakes on the exit of any process that
/// holds a slot and on memory pressure changes, plus a backed-off recheck (from `recheckInterval` up to
/// 15 s) for the thresholds that have no event (RAM share, disk, swap growth, devices). With nothing
/// queued it does no background work at all.
public actor AdmissionController {
    public private(set) var policy: AdmissionPolicy
    private let monitor: any SystemSampling
    private let inspector: any ProcessInspecting
    private let recheckInterval: Duration
    private let deviceCacheSeconds: TimeInterval
    private let swapCounter: @Sendable () -> UInt64?
    /// A live view that is never closed (the app crashed) stops protecting its device after this long.
    private let viewerTTL: TimeInterval

    private var running: [UUID: HeavyJobTicket] = [:]
    private var jobQueue: [JobWaiter] = []
    private var deviceLeases: [String: DeviceLease] = [:]
    private var deviceActivity: [String: Date] = [:]
    /// Device id to when its viewer attached.
    private var deviceViewers: [String: Date] = [:]
    /// Tool calls in flight per device; a device in use is never idle.
    private var deviceInUse: [String: Int] = [:]
    /// adb serial to the `avd:<name>` lease it belongs to.
    private var deviceAliases: [String: String] = [:]
    /// Leases a hook took for a shell boot, with when; dropped once the device is no longer booted.
    private var hookLeases: [String: Date] = [:]
    /// Leases read back from disk (sim_boot / emu_boot before a restart), for the idle sweep.
    private var restoredLeases: Set<String> = []
    /// Booted devices nobody holds (found at start), swept on a conservative clock. Not leases.
    private var adopted: [String: DeviceLease] = [:]
    private var persistenceURL: URL?
    private var deviceQueue: [DeviceWaiter] = []
    private var activeAgents = 0
    private var managedRoots: Set<Int32> = []
    /// The last shared process scan and what it says about jobs.
    private var scanCache: (at: Date, scan: ProcessScan)?
    private var externalJobs: [HeavyProcess] = []
    /// What the log last said the first in line waits for (`noteBlocked`).
    private var lineBlock: (id: UUID, key: String)?
    /// Heavy processes in agent trees that no ticket covers (harnesses without hooks): counted, not gated.
    private var untrackedJobs: [(session: SessionID?, proc: HeavyProcess)] = []
    private var swapSamples: [(at: Date, bytes: UInt64)] = []
    private var swapOutSamples: [(at: Date, bytes: UInt64)] = []
    private var deviceCache: (at: Date, devices: [DeviceLease])?
    private var recheckTask: Task<Void, Never>?
    private var pressureSource: (any DispatchSourceMemoryPressure)?
    private var exitSources: [Int32: any DispatchSourceProcess] = [:]
    /// A freed slot kept for the session that waited for it (wait_for_resources), until it takes it or
    /// the time runs out; others queue meanwhile.
    private var reservation: (session: SessionID, until: Date)?
    /// Names sessions in the reasons agents read ("kernel (atlas)").
    private var sessionNamer: (@Sendable (SessionID) -> String?)?
    private var pumping = false
    private var pumpAgain = false
    /// Memory-aware device cap (set when simslim is installed); nil keeps the plain count cap.
    private var memoryBudget: DeviceMemoryBudget?
    private var simslimInstalled: Bool?
    /// Last measured footprint per booted device (lease key or device id).
    private var footprints: [String: DeviceFootprint] = [:]
    /// What a device about to boot is expected to use (slim or stock), for admitting it.
    private var expectedFootprints: [String: UInt64] = [:]
    /// Measures booted simulators (cached by the provider); asked on admission decisions only.
    private var footprintProvider: (@Sendable ([String]) async -> [String: DeviceFootprint])?
    /// Gets a shut-down simulator ready before a hook-gated shell or Xcode boot (simslim's offline slimming).
    private var bootPreparer: (@Sendable (DevicePlatform, String, SessionID?) async -> String?)?
    /// Gets every fresh look at the booted simulators (simslim's boot watch); nil without simslim.
    private var bootedSimsObserver: (@Sendable ([DeviceLease]) async -> Void)?
    /// Told when the last heavy job ends, so boots held back while it ran can be slimmed.
    private var heavyIdleObserver: (@Sendable () async -> Void)?
    private var wasHeavyBusy = false

    private struct JobWaiter {
        let id = UUID()
        var kind: HeavyJobKind
        var command: String
        let sessionID: SessionID?
        let pid: Int32?
        var announced: Bool
        var hook = false
        /// Waits only to learn the slot is free (wait_for_resources): a slot granted to it is kept for the
        /// session's real request, which takes it over.
        var reservation = false
        /// Its call returned "queued, you will get a message": a grant or expiry while no call waits is
        /// reported through `SlotNotice`.
        var promised = false
        var toolUseID: String?
        var expectedMinutes: Int?
        let queuedAt = Date()
        /// Filed before the caller suspends; resolved with the slot or nil (ResumeSlot.swift).
        /// nil while no call is attached (a sliced wait between two calls).
        var slot: ResumeSlot<WaitOutcome>?
        /// Set for sliced waits: the line entry outlives one call and is picked up by id.
        var detachable = false
        /// Set when the call waiting on this entry was cancelled: the entry leaves the line after
        /// `cancelledWaitGrace` unless a call takes it up again (matched by this token).
        var orphan: UUID?
        /// How many quick jobs went ahead of this one (`enqueue`); capped so long jobs can't starve.
        var passedBy = 0
        /// The weight its caller gave (heavy_job_begin's `weight`); nil works it out from kind and command.
        var weight: HeavyJobWeight?
    }

    private enum WaitOutcome: Sendable {
        case granted(HeavyJobTicket)
        case gone            // timed out, cancelled or unknown
        case sliceEnded      // the call's time slice ran out; the entry stays queued
        case superseded      // a newer call of the same session took over the entry
    }

    /// Result of one slice of a resumable heavy-job wait.
    public enum SlicedAcquire: Sendable {
        case granted(HeavyJobTicket)
        /// Still in line under `id`; call again with it to keep waiting. `ahead` is how many entries are before it.
        case stillQueued(id: UUID, ahead: Int)
        /// A newer call from the same session took over this place in line; this call has nothing to do.
        case superseded(id: UUID)
        /// The wait timed out or was cancelled.
        case gone
    }

    /// How long the place of a cancelled sliced wait is kept for a call that comes straight back for it
    /// (a client that cut the call at its own time limit and the agent calls again).
    private let cancelledWaitGrace: TimeInterval

    /// Slots granted while no call was attached, kept for the call that comes back for them.
    private var parked: [UUID: HeavyJobTicket] = [:]
    /// Parked waiter ids whose ticket only keeps the slot for the session (a wait_for_resources grant).
    private var reservationParks: Set<UUID> = []
    /// How long a slot granted while no call waited is kept for its session before it is freed unused.
    /// Ten minutes: the grant reaches the agent as a message, which waits for its current tool call (or
    /// its next turn) to end, and a build step already running can take a few minutes. Longer would idle
    /// the one slot while others wait; `unusedGrantReleased` tells the agent when it goes.
    public static let defaultGrantHold: TimeInterval = 600
    private let grantHold: TimeInterval
    /// How long a slot granted while no call waited is kept while other agents wait for it. Past this the
    /// slot goes to the next in line and the late agent's place is kept at the front (`bumped`) for the
    /// rest of `grantHold`. On Nov 15 an unused grant held the only slot for ten minutes with others waiting.
    public static let defaultContendedGrantHold: TimeInterval = 90
    private let contendedGrantHold: TimeInterval
    /// When each parked grant (by waiter id) was parked, and the waiter it was granted to.
    private var parkedInfo: [UUID: (at: Date, waiter: JobWaiter)] = [:]
    /// Places whose unused grant was passed on while others waited, by waiter id. The session's next
    /// call for it goes to the front of the line instead of the back, until `until`.
    private var bumped: [UUID: (waiter: JobWaiter, until: Date)] = [:]

    /// What happened to a place in line while no call of its session was waiting on it. The tool router
    /// turns these into messages to the session, so an agent never polls for the slot.
    public enum SlotNotice: Sendable {
        /// The slot was granted to the place `waitID` while no call waited. `reservation`: a
        /// wait_for_resources place (the session should now call heavy_job_begin). Kept for `keptFor`.
        case granted(HeavyJobTicket, waitID: UUID, reservation: Bool, keptFor: TimeInterval)
        /// A slot granted that way was not used within the hold and was freed.
        case unusedGrantReleased(HeavyJobTicket)
        /// A slot granted that way was not used within `contendedGrantHold` while others waited: it went
        /// to the next in line, and the session's place is kept at the front for `placeKeptFor`.
        case grantPassedOn(HeavyJobTicket, waitID: UUID, placeKeptFor: TimeInterval)
        /// A place whose session was told it would be messaged ran out of time (its timeoutSeconds).
        case placeExpired(command: String, sessionID: SessionID)
        /// The owner stopped the session's running job from the build queue.
        case stoppedByOwner(HeavyJobTicket)
        /// The owner took the session's queued job out of the line.
        case removedByOwner(command: String, sessionID: SessionID)
        /// A gated command has used no CPU for `idleMinutes`; it is stopped in `stopInMinutes` if it stays so.
        case looksStuck(HeavyJobTicket, idleMinutes: Int, stopInMinutes: Int)
        /// A gated command did no work for too long and was stopped; its slot is free.
        case stoppedStuck(HeavyJobTicket, idleMinutes: Int)
        /// A gated command runs far past how long commands like it usually take.
        case runningLong(HeavyJobTicket, minutes: Int, usualMinutes: Int)
        /// The whole queue is held by the Mac's resources (disk floor, heat, memory), not by a job.
        case queueHeld(reasons: [String], sessionIDs: [SessionID], nothingRunning: Bool)
    }
    private var slotNotices: (@Sendable (SlotNotice) async -> Void)?

    public func setSlotNoticeHandler(_ f: @escaping @Sendable (SlotNotice) async -> Void) { slotNotices = f }

    private func notify(_ n: SlotNotice) {
        guard let h = slotNotices else { return }
        Task { await h(n) }
    }
    private struct DeviceWaiter {
        let id = UUID()
        let platform: DevicePlatform
        let deviceID: String
        let name: String
        let sessionID: SessionID?
        var viaHook = false
        let slot: ResumeSlot<DeviceLease?>
    }

    /// - Parameter swapCounter: cumulative bytes swapped out; defaults to the kernel counter with the live
    ///   monitor and to none with an injected one.
    public init(policy: AdmissionPolicy = .default, monitor: any SystemSampling = ResourceMonitor(),
                inspector: any ProcessInspecting = ProcessInspector(),
                recheckInterval: Duration = .seconds(2), deviceCacheSeconds: TimeInterval = 3,
                swapCounter: (@Sendable () -> UInt64?)? = nil, viewerTTL: TimeInterval = 4 * 3600,
                cancelledWaitGrace: TimeInterval = 60, grantHold: TimeInterval = AdmissionController.defaultGrantHold,
                contendedGrantHold: TimeInterval = AdmissionController.defaultContendedGrantHold) {
        self.policy = policy; self.monitor = monitor; self.inspector = inspector
        self.cancelledWaitGrace = cancelledWaitGrace
        self.grantHold = grantHold
        self.contendedGrantHold = min(contendedGrantHold, grantHold)
        self.recheckInterval = recheckInterval; self.deviceCacheSeconds = deviceCacheSeconds
        if let swapCounter {
            self.swapCounter = swapCounter
        } else if monitor is ResourceMonitor {
            self.swapCounter = { ResourceMonitor.readSwapOutBytes() }
        } else {
            self.swapCounter = { nil }
        }
        self.viewerTTL = viewerTTL
    }

    public func setPolicy(_ policy: AdmissionPolicy) {
        self.policy = policy
        schedulePump()
    }

    /// The daemon reports how many agents are alive so `maxConcurrentAgents` can be enforced.
    public func setActiveAgentCount(_ count: Int) { activeAgents = count }

    /// Pids of the agents the daemon owns. A heavy process inside one of these trees is that session's
    /// job: it fills the session's ticket, or counts as an ungated job when no ticket covers it (harnesses
    /// without hooks). Heavy processes anywhere else count as outside work while they use CPU.
    public func setManagedRoots(_ pids: Set<Int32>) {
        managedRoots = pids
        scanCache = nil
    }

    /// Heavy jobs running outside JoinerCode, as of the last evaluation.
    public func externalHeavyJobs() -> [HeavyProcess] { externalJobs }

    /// Heavy processes in agent trees that no ticket covers, as of the last evaluation.
    public var ungatedAgentJobs: [(session: SessionID?, process: HeavyProcess)] { untrackedJobs.map { ($0.session, $0.proc) } }

    /// The announced slot (heavy_job_begin) `session` holds, if any.
    private func announcedSlot(of session: SessionID?) -> HeavyJobTicket? {
        guard let session else { return nil }
        return running.values.filter { $0.sessionID == session && $0.announced }.min { $0.since < $1.since }
    }

    /// The job running inside `slot`: an open hook call, a process still alive, or a tool that hasn't released.
    private func nestedJob(in slot: HeavyJobTicket) -> HeavyJobTicket? {
        running.values.filter { $0.nestedIn == slot.id }.min { $0.since < $1.since }
    }

    private enum SlotShortcut { case notHeld, granted(HeavyJobTicket), busy }

    /// A session that holds an announced slot runs its own heavy work inside it, one job at a time: a
    /// second announce gets the slot it has, a command runs at once when nothing else of the session runs
    /// in the slot (the agent's foreground command after heavy_job_begin), and waits its turn otherwise.
    private func sessionSlotShortcut(kind: HeavyJobKind, command: String, sessionID: SessionID?, pid: Int32?,
                                     announced: Bool, hook: Bool, toolUseID: String?) -> SlotShortcut {
        guard let slot = announcedSlot(of: sessionID) else { return .notHeld }
        // The session uses the slot it was granted while away: it is no longer freed as unused.
        slotTaken(slot.id)
        if announced { return .granted(slot) }
        if nestedJob(in: slot) != nil || insideBlock(slot, kind: kind, command: command) != nil { return .busy }
        // Work that runs alone doesn't go ahead of a session already waiting to do the same.
        if nextAloneInside != nil, HeavyJobPool.weight(kind: kind, command: command, announced: false) == .exclusive { return .busy }
        return .granted(admitInside(slot, kind: kind, command: command, sessionID: sessionID, pid: pid, hook: hook, toolUseID: toolUseID))
    }

    /// Why a command can't run inside its session's own `slot` yet, or nil. The slot already has its place in
    /// the pool, so only one thing matters: an archive, Gradle, ffmpeg or a local model runs alone even
    /// there, and nothing runs beside one. A slot that is exclusive itself started alone.
    private func insideBlock(_ slot: HeavyJobTicket, kind: HeavyJobKind, command: String) -> HeavyJobPool.Block? {
        guard policy.heavyJobMode == .shared, slot.weight != .exclusive else { return nil }
        let others = running.values.filter { t in t.id != slot.id && (t.nestedIn.map { running[$0] == nil } ?? true) }
        if let ex = others.first(where: { $0.weight == .exclusive }) { return .exclusiveRunning(HeavyJobClassifier.label(ex.command)) }
        guard HeavyJobPool.weight(kind: kind, command: command, announced: false) == .exclusive else { return nil }
        // Slots that only wait to run alone themselves don't count, or two of them would wait for each other.
        let busy = others.filter { !waitsToRunAlone($0) }.count + externalJobs.count + untrackedJobs.count
        return busy > 0 ? .waitsForIdle(running: busy) : nil
    }

    /// The slot has nothing running and its session waits to run something alone inside it.
    private func waitsToRunAlone(_ slot: HeavyJobTicket) -> Bool {
        slot.announced && slot.weight != .exclusive && slot.pid == nil && nestedJob(in: slot) == nil
            && slot.sessionID.map { scanCache?.scan.bySession[$0]?.isEmpty ?? true } ?? true
            && aloneInside(of: slot.sessionID) != nil
    }

    /// The session's waiter that must run alone inside the slot the session holds.
    private func aloneInside(of session: SessionID?) -> JobWaiter? {
        jobQueue.first { w in
            w.sessionID == session && !w.announced
                && HeavyJobPool.weight(kind: w.kind, command: w.command, announced: false) == .exclusive
        }
    }

    /// The first command waiting to run alone inside its session's slot. New jobs hold back for it, or it
    /// would never find the pool empty.
    private var nextAloneInside: JobWaiter? {
        guard policy.heavyJobMode == .shared else { return nil }
        return jobQueue.first { w in
            guard !w.announced, let slot = announcedSlot(of: w.sessionID), slot.weight != .exclusive else { return false }
            return HeavyJobPool.weight(kind: w.kind, command: w.command, announced: false) == .exclusive
        }
    }

    /// Admits a command inside its session's slot. Work that runs alone makes the whole slot exclusive
    /// until it ends, so nothing starts beside it.
    private func admitInside(_ slot: HeavyJobTicket, kind: HeavyJobKind, command: String, sessionID: SessionID?, pid: Int32?,
                             expectedMinutes: Int? = nil, hook: Bool, toolUseID: String?) -> HeavyJobTicket {
        if policy.heavyJobMode == .shared, slot.weight != .exclusive,
           HeavyJobPool.weight(kind: kind, command: command, announced: false) == .exclusive {
            running[slot.id]?.weight = .exclusive
            log("slot: \"\(HeavyJobClassifier.label(slot.command))\" now runs alone, for \"\(HeavyJobClassifier.label(command, limit: 40))\"")
        }
        return admit(kind: kind, command: command, sessionID: sessionID, pid: pid, expectedMinutes: expectedMinutes,
                     hook: hook, toolUseID: toolUseID, nestedIn: slot.id)
    }

    /// A pid-less hook ticket whose call never reported back and whose session can't be confirmed gone
    /// is let go after this long (the hook was lost). Tickets with a process live as long as it does.
    static let openHookBackstop: TimeInterval = 2 * 3600

    /// One shared process scan per evaluation (acquire, pump, snapshot), reused for two seconds.
    private func refreshJobs(force: Bool = false) async {
        if !force, let c = scanCache, Date().timeIntervalSince(c.at) < 2 { return }
        let s = await inspector.scan(managedRoots: managedRoots)
        apply(scan: s)
    }

    /// Ties hook tickets to the processes they started, frees the ones whose work is over, and works out
    /// which heavy processes no ticket covers. Synchronous: the actor state it reads is current.
    private func apply(scan s: ProcessScan, now: Date = Date()) {
        scanCache = (now, s)
        let bySession = s.bySession
        let liveSessions = Set(s.rootSessions.values)
        // Every live root's session is known, so a session missing from them has ended.
        let sessionsKnown = !managedRoots.isEmpty && !s.liveRoots.isEmpty && s.rootSessions.count == s.liveRoots.count
        var claimed = Set(running.values.compactMap(\.pid))
        for (id, ticket) in running.sorted(by: { $0.value.since < $1.value.since }) where ticket.hook {
            var t = ticket
            if let pid = t.pid, !inspector.isAlive(pid: pid) {
                claimed.remove(pid)
                if t.callOpen { t.pid = nil } else { endRun(t, "its process exited", now: now); continue }
            }
            // The call is over and its process has left the agent's tree: a build daemon the command
            // started (Gradle, Kotlin) that detached and idles for hours. The job itself ended with the call.
            // A background job the agent started stays in its tree and keeps the slot.
            if !t.callOpen, let pid = t.pid, let sid = t.sessionID, s.liveRoots.contains(where: { s.rootSessions[$0] == sid }),
               !(bySession[sid]?.contains { $0.pid == pid } ?? false) {
                claimed.remove(pid)
                endRun(t, "its call ended and the process left the agent", now: now); continue
            }
            if t.pid == nil, let sid = t.sessionID, let p = bySession[sid]?.first(where: { !claimed.contains($0.pid) }) {
                t.pid = p.pid
                claimed.insert(p.pid)
            }
            if t.pid == nil {
                if !t.callOpen { endRun(t, "its call ended", now: now); continue }
                if sessionsKnown, let sid = t.sessionID, !liveSessions.contains(sid) { endRun(t, "its agent is gone", now: now); continue }
                if now.timeIntervalSince(t.since) > Self.openHookBackstop { endRun(t, "its call never reported back", now: now); continue }
            }
            running[id] = t
        }
        // heavy_job_begin covers everything its session runs.
        let covered = Set(running.values.filter(\.announced).compactMap(\.sessionID))
        var untracked: [(session: SessionID?, proc: HeavyProcess)] = []
        for (sid, procs) in bySession.sorted(by: { $0.key < $1.key }) where !covered.contains(sid) {
            for p in procs where !claimed.contains(p.pid) { untracked.append((sid, p)) }
        }
        for p in s.unattributed where !claimed.contains(p.pid) { untracked.append((nil, p)) }
        untrackedJobs = untracked
        externalJobs = s.external.filter { !claimed.contains($0.pid) }
        noteHeavyState()
    }

    /// The hook's tool call for `session` is over (PostToolUse, Stop or a lost hook). One open call ends
    /// per report. Its ticket stays while the heavy process it started runs; with none, it is freed now.
    /// With `toolUseID`, only the ticket taken for that call ends; a call that took none (a Read running
    /// beside a build) ends nothing. Without one, the oldest open call ends.
    public func hookCallEnded(session: SessionID, toolUseID: String? = nil) async {
        func open() -> [HeavyJobTicket] {
            let all = running.values.filter { $0.hook && $0.callOpen && $0.sessionID == session }
            guard let toolUseID else { return all }
            let exact = all.filter { $0.toolUseID == toolUseID }
            // Tickets taken without an id can only be matched by session.
            return exact.isEmpty && !all.contains(where: { $0.toolUseID != nil }) ? all : exact
        }
        guard !open().isEmpty else { return }
        await refreshJobs(force: true)
        let candidates = open().sorted { $0.since < $1.since }
        guard let pick = candidates.first(where: { $0.pid != nil }) ?? candidates.first else { return }
        running[pick.id]?.callOpen = false
        if let t = running[pick.id], t.pid == nil { endRun(t, "its call ended") }
        schedulePump()
    }

    /// A slot granted this recently is kept at a turn's end: its grant may not have reached the agent yet
    /// (a heavy_job_begin that Claude Code moved to the background).
    static let turnEndGrace: TimeInterval = 120

    /// The session's turn ended (Stop). An announced slot it still holds with nothing of its own running
    /// is a forgotten heavy_job_end and is freed. With a heavy process of the session still running (a
    /// background build), the slot is tied to that process and freed when it exits. Returns what was freed.
    @discardableResult
    public func turnEnded(session: SessionID, now: Date = Date()) async -> [HeavyJobTicket] {
        func forgotten() -> HeavyJobTicket? {
            // A slot granted while the agent was away keeps its own hold (`grantHold`), across turn ends.
            guard let slot = announcedSlot(of: session), slot.pid == nil, !awaitingClaim(slot.id),
                  now.timeIntervalSince(slot.since) >= Self.turnEndGrace, nestedJob(in: slot) == nil else { return nil }
            return slot
        }
        guard forgotten() != nil else { return [] }
        await refreshJobs(force: true)
        guard let slot = forgotten() else { return [] }
        if let p = scanCache?.scan.bySession[session]?.first {
            running[slot.id]?.pid = p.pid
            return []
        }
        // heavy_job_begin also covers work the classifier doesn't know: any process of the session's own
        // that started after the grant (a background shell) keeps the slot until it exits. When the tree
        // can't be read, the slot is kept; the overdue backstop still frees it.
        let roots = Set(scanCache?.scan.rootSessions.filter { $0.value == session }.map(\.key) ?? [])
        guard let jobs = inspector.sessionJobs(roots: roots, startedAfter: slot.since) else { return [] }
        if let p = jobs.first {
            running[slot.id]?.pid = p.pid
            return []
        }
        endRun(slot, "its agent's turn ended with nothing running", now: now)
        for (wid, t) in parked where t.id == slot.id { unpark(wid) }
        schedulePump()
        return [slot]
    }

    public var leases: [DeviceLease] { deviceLeases.values.sorted { $0.since < $1.since } }
    public var runningTickets: [HeavyJobTicket] { running.values.sorted { $0.since < $1.since } }
    public var queuedJobCount: Int { jobQueue.count }

    // MARK: Heavy jobs

    /// Waits (FIFO) for a heavy-job slot. Returns nil if `timeout` passes first or the task is cancelled.
    /// `announced` marks a slot an agent takes before running the job itself (heavy_job_begin).
    /// `hook` marks a ticket taken by a PreToolUse hook (see `HeavyJobTicket.hook` and `hookCallEnded`);
    /// `toolUseID` is that hook's tool call.
    public func acquireHeavyJob(kind: HeavyJobKind, command: String, sessionID: SessionID? = nil,
                                pid: Int32? = nil, announced: Bool = false, expectedMinutes: Int? = nil,
                                hook: Bool = false, toolUseID: String? = nil,
                                timeout: Duration = .seconds(600)) async -> HeavyJobTicket? {
        reapDeadTickets()
        // A slot kept for this session after a wait_for_resources: this request takes it over.
        if let t = takeReservation(kind: kind, command: command, sessionID: sessionID, pid: pid, announced: announced,
                                   expectedMinutes: expectedMinutes, hook: hook, toolUseID: toolUseID) { return t }
        // A hook retrying after its wait ran out: the slot granted meanwhile, or its place. The same
        // command first; an agent told "the slot is yours" may run it a little differently.
        if hook, let sessionID {
            if let t = claimHookRetry(sessionID: sessionID, command: command, toolUseID: toolUseID) { return t }
            // Its grant went to the next agent while it was away: back to the front of the line, as this command.
            if let i = restoreBumped(sessionID: sessionID, prefer: { $0.hook && $0.command == command }) {
                jobQueue[i].hook = true
                jobQueue[i].announced = false
                jobQueue[i].reservation = false
                jobQueue[i].detachable = false
                jobQueue[i].promised = false
                jobQueue[i].orphan = UUID()   // taken up just below, as a hook retry's kept place
            }
            let mine = jobQueue.indices.filter { jobQueue[$0].hook && jobQueue[$0].orphan != nil && jobQueue[$0].sessionID == sessionID }
            if let i = mine.first(where: { jobQueue[$0].command == command }) ?? mine.first {
                let slot = ResumeSlot<WaitOutcome>()
                jobQueue[i].slot = slot
                jobQueue[i].orphan = nil
                jobQueue[i].toolUseID = toolUseID
                jobQueue[i].command = command
                jobQueue[i].kind = kind
                return await waitInLine(jobQueue[i].id, slot, timeout: timeout, keepPlace: true,
                                        hopeless: waitIsHopeless(beforeIndex: i, within: timeout))
            }
        }
        let reservedForOther = reservedSession.map { $0 != sessionID } ?? false
        if !reservedForOther, reservation?.session == sessionID { reservation = nil }
        // The session already announced this work and holds the slot: its own command runs inside it
        // (queueing would wait on that slot, which is only freed after this command), or waits for the
        // session's earlier job in it to end.
        let shortcut = sessionSlotShortcut(kind: kind, command: command, sessionID: sessionID, pid: pid,
                                           announced: announced, hook: hook, toolUseID: toolUseID)
        if case .granted(let t) = shortcut { return t }
        if case .notHeld = shortcut { await refreshJobs() }
        if case .notHeld = shortcut, jobQueue.isEmpty, !reservedForOther {
            let snap = await monitor.snapshot()
            recordSwap(snap)
            sampleJobMemory()
            let v = resourceVerdict(snap, heavy: true, firstJob: poolIdle)
            let d = poolDecision(kind: kind, command: command, announced: announced, expectedMinutes: expectedMinutes, hook: hook,
                                 session: sessionID, snap)
            if v.level != .hold, d.block == nil, jobQueue.isEmpty,
               !(reservedSession.map { $0 != sessionID } ?? false), announcedSlot(of: sessionID) == nil {
                logStart(kind: kind, command: command, announced: announced, given: nil)
                return admit(kind: kind, command: command, sessionID: sessionID, pid: pid, announced: announced,
                             expectedMinutes: expectedMinutes, hook: hook, toolUseID: toolUseID, rodeAlong: d.rideAlong)
            }
        }
        if timeout <= .zero { return nil }
        // Filed in the queue here, on the actor; the wait itself touches no actor state.
        let slot = ResumeSlot<WaitOutcome>()
        var w = JobWaiter(kind: kind, command: command, sessionID: sessionID, pid: pid, announced: announced, slot: slot)
        w.expectedMinutes = expectedMinutes
        w.hook = hook
        w.toolUseID = toolUseID
        enqueue(w)
        // A job that fits beside the ones running may go ahead of the line now (`pumpJobs`).
        await pump()
        let keepPlace = hook && sessionID != nil
        let at = jobQueue.firstIndex { $0.id == w.id }
        return await waitInLine(w.id, slot, timeout: timeout, keepPlace: keepPlace,
                                hopeless: keepPlace && at.map { waitIsHopeless(beforeIndex: $0, within: timeout) } == true)
    }

    /// How long a hook's place is kept after its wait ran out (the gate denied the call and told the agent
    /// it will get a message when the slot is free). Same bound as heavy_job_begin's longest wait.
    static let hookPlaceKept: TimeInterval = 7200

    /// Waits on `slot` for the queued entry `id`. With `keepPlace`, a wait that runs out leaves the entry
    /// in line for `hookRetryGrace`, for the retry to take up; a cancelled one leaves the line.
    /// `hopeless`: the jobs ahead are known to take longer than `timeout`, so a kept place ends the wait
    /// at once (the hook denies now and the agent gets a message later) instead of holding the agent's
    /// tool call for the whole timeout first.
    private func waitInLine(_ id: UUID, _ slot: ResumeSlot<WaitOutcome>, timeout: Duration, keepPlace: Bool,
                            hopeless: Bool = false) async -> HeavyJobTicket? {
        if keepPlace && hopeless {
            hookWaitRanOut(id, slot)
        } else {
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                if keepPlace { await self?.hookWaitRanOut(id, slot) } else { await self?.expireJob(id) }
            }
        }
        startRecheck()
        schedulePump()
        let outcome = await withTaskCancellationHandler {
            await slot.wait()
        } onCancel: {
            Task { [weak self] in await self?.expireJob(id) }
        }
        if case .granted(let t) = outcome { return t }
        return nil
    }

    private func hookWaitRanOut(_ id: UUID, _ slot: ResumeSlot<WaitOutcome>) {
        guard let i = jobQueue.firstIndex(where: { $0.id == id }), jobQueue[i].slot === slot else { return }
        jobQueue[i].slot = nil
        jobQueue[i].promised = true
        let token = UUID()
        jobQueue[i].orphan = token
        slot.resolve(.gone)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.hookPlaceKept))
            await self?.dropOrphan(id, token, tell: true)
        }
    }

    /// A slot granted to a hook's kept place while no call was waiting, handed to its retry (the same
    /// command first, else the session's other hook grant).
    private func claimHookRetry(sessionID: SessionID, command: String, toolUseID: String?) -> HeavyJobTicket? {
        let mine = parked.filter { $0.value.hook && $0.value.sessionID == sessionID && running[$0.value.id] != nil }
        guard let (wid, t) = mine.first(where: { $0.value.command == command }) ?? mine.first else { return nil }
        unpark(wid)
        running[t.id]?.toolUseID = toolUseID
        running[t.id]?.callOpen = true
        return running[t.id]
    }

    /// The session's wait_for_resources grant, taken over by its real request in one step.
    private func takeReservation(kind: HeavyJobKind, command: String, sessionID: SessionID?, pid: Int32?, announced: Bool,
                                 expectedMinutes: Int?, hook: Bool = false, toolUseID: String? = nil) -> HeavyJobTicket? {
        guard let sessionID,
              let wid = reservationParks.first(where: { parked[$0]?.sessionID == sessionID }),
              let t = parked[wid] else { return nil }
        unpark(wid)
        running[t.id] = nil
        return admit(kind: kind, command: command, sessionID: sessionID, pid: pid, announced: announced,
                     expectedMinutes: expectedMinutes, hook: hook, toolUseID: toolUseID)
    }

    private func unpark(_ wid: UUID) {
        parked[wid] = nil
        parkedInfo[wid] = nil
        sharedParked.remove(wid)
        reservationParks.remove(wid)
    }

    /// A parked grant of `slotID` nobody has taken up yet (not a copy for a second announce).
    private func awaitingClaim(_ slotID: UUID) -> Bool {
        parked.contains { $0.value.id == slotID && !sharedParked.contains($0.key) }
    }

    /// The session started using `slotID`: its parked grants no longer run out.
    private func slotTaken(_ slotID: UUID) {
        for (wid, t) in parked where t.id == slotID { unpark(wid) }
    }

    /// Like `acquireHeavyJob`, but one call waits at most `slice`. When the slice ends the request stays
    /// in line (same place) and the result carries its id; call again with `resume: id` to keep waiting.
    /// An announced request (heavy_job_begin) without `resume` takes up the place its session's earlier
    /// announced request holds, so a caller that lost the id keeps its place too. A `resume` that is
    /// unknown, expired or another session's starts a new request instead of failing. A slot granted
    /// between two calls is parked for `grantHold` and handed to the next call for that place.
    /// `timeout` counts from the first call. A cancelled call leaves the line after `cancelledWaitGrace`,
    /// unless a call takes its place up again first.
    /// `reserveOnly` marks a wait_for_resources wait: its grant only keeps the slot for the session, and the
    /// session's next request (heavy_job_begin, a gated command, a tool) takes it over. A slot granted while
    /// no call waits is kept for `grantHold` and reported through `SlotNotice`.
    public func acquireHeavyJobSliced(kind: HeavyJobKind, command: String, sessionID: SessionID? = nil,
                                      announced: Bool = false, expectedMinutes: Int? = nil, reserveOnly: Bool = false,
                                      weight: HeavyJobWeight? = nil,
                                      timeout: Duration, slice: Duration, resume: UUID? = nil) async -> SlicedAcquire {
        let id: UUID
        let slot = ResumeSlot<WaitOutcome>()
        if let t = claimParked(resume: resume, sessionID: sessionID, announced: announced, reserveOnly: reserveOnly,
                               kind: kind, command: command, expectedMinutes: expectedMinutes) {
            return .granted(t)
        }
        if !reserveOnly, let t = takeReservation(kind: kind, command: command, sessionID: sessionID, pid: nil,
                                                 announced: announced, expectedMinutes: expectedMinutes) {
            return .granted(t)
        }
        // Its grant went to the next agent while it was away: its place comes back at the front.
        if let sessionID {
            if let resume, bumped[resume]?.waiter.sessionID == sessionID {
                _ = restoreBumped(sessionID: sessionID, prefer: { $0.id == resume }, only: true)
            } else if announced || reserveOnly {
                _ = restoreBumped(sessionID: sessionID, prefer: { $0.detachable && ($0.announced || $0.reservation) }, only: true)
            }
        }
        if let i = placeInLine(resume: resume, sessionID: sessionID, announced: announced, reserveOnly: reserveOnly) {
            // An earlier call still attached to this place is told a newer one took it over.
            jobQueue[i].slot?.resolve(.superseded)
            jobQueue[i].slot = slot
            jobQueue[i].orphan = nil
            // A heavy_job_begin taking up its session's wait_for_resources place makes it a real request.
            if announced, jobQueue[i].reservation {
                jobQueue[i].reservation = false
                jobQueue[i].announced = true
                jobQueue[i].command = command
                jobQueue[i].kind = kind
                jobQueue[i].expectedMinutes = expectedMinutes
                jobQueue[i].weight = weight
            }
            id = jobQueue[i].id
        } else {
            reapDeadTickets()
            let reservedForOther = reservedSession.map { $0 != sessionID } ?? false
            if !reservedForOther, reservation?.session == sessionID { reservation = nil }
            let shortcut = sessionSlotShortcut(kind: kind, command: command, sessionID: sessionID, pid: nil,
                                               announced: announced, hook: false, toolUseID: nil)
            if case .granted(let t) = shortcut { return .granted(t) }
            if case .notHeld = shortcut { await refreshJobs() }
            if case .notHeld = shortcut, jobQueue.isEmpty, !reservedForOther {
                let snap = await monitor.snapshot()
                recordSwap(snap)
                let v = resourceVerdict(snap, heavy: true, firstJob: poolIdle)
                let d = poolDecision(kind: kind, command: command, announced: announced, expectedMinutes: expectedMinutes, hook: false,
                                     weight: weight, session: sessionID, snap)
                if v.level != .hold, d.block == nil, jobQueue.isEmpty,
                   !(reservedSession.map { $0 != sessionID } ?? false), announcedSlot(of: sessionID) == nil {
                    logStart(kind: kind, command: command, announced: announced, given: weight)
                    return .granted(admit(kind: kind, command: command, sessionID: sessionID, pid: nil, announced: announced,
                                          expectedMinutes: expectedMinutes, rodeAlong: d.rideAlong, weight: weight))
                }
            }
            if timeout <= .zero { return .gone }
            var w = JobWaiter(kind: kind, command: command, sessionID: sessionID, pid: nil, announced: announced, slot: slot)
            w.expectedMinutes = expectedMinutes
            w.weight = weight
            w.reservation = reserveOnly
            w.detachable = true
            enqueue(w)
            id = w.id
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireJob(id, tell: true)
            }
            startRecheck()
        }
        // A job that fits beside the ones running may go ahead of the line now (`pumpJobs`).
        await pump()
        // Jobs ahead known to take longer than the slice: say "queued" now rather than after the slice.
        // Not for a call whose slice is its whole wait (`joiner heavy`): it would only ask again at once.
        if slice < timeout, let i = jobQueue.firstIndex(where: { $0.id == id }), waitIsHopeless(beforeIndex: i, within: slice) {
            endSlice(id, slot)
        } else {
            Task { [weak self] in
                try? await Task.sleep(for: slice)
                await self?.endSlice(id, slot)
            }
        }
        schedulePump()
        let outcome = await withTaskCancellationHandler {
            await slot.wait()
        } onCancel: {
            Task { [weak self] in await self?.callCancelled(id, slot) }
        }
        switch outcome {
        case .granted(let t): return .granted(t)
        case .gone: return .gone
        case .superseded: return .superseded(id: id)
        case .sliceEnded:
            guard let i = jobQueue.firstIndex(where: { $0.id == id }) else {
                if let t = parked[id] { unpark(id); return .granted(t) }
                return .gone
            }
            return .stillQueued(id: id, ahead: i)
        }
    }

    /// A slot granted to this caller's place while no call was attached: the one `resume` names, else the
    /// session's grant of the same sort (announced for heavy_job_begin, a reservation for
    /// wait_for_resources). A real request that claims a reservation takes the slot over as its own.
    private func claimParked(resume: UUID?, sessionID: SessionID?, announced: Bool, reserveOnly: Bool,
                             kind: HeavyJobKind, command: String, expectedMinutes: Int?) -> HeavyJobTicket? {
        var key: UUID?
        if let resume, parked[resume]?.sessionID == sessionID { key = resume }
        else if let sessionID, announced || reserveOnly {
            key = parked.first { wid, t in
                t.sessionID == sessionID && !t.hook
                    && (reserveOnly ? reservationParks.contains(wid) : (t.announced && !reservationParks.contains(wid)))
            }?.key
        }
        guard let key, let t = parked[key] else { return nil }
        let wasReservation = reservationParks.contains(key)
        unpark(key)
        guard wasReservation, !reserveOnly else { return t }
        running[t.id] = nil
        return admit(kind: kind, command: command, sessionID: sessionID, pid: nil, announced: announced,
                     expectedMinutes: expectedMinutes)
    }

    /// The caller's place in line: the entry `resume` names (its own session's only), else for an
    /// announced request the session's earlier announced or wait_for_resources entry, and for a
    /// wait_for_resources request its earlier one.
    private func placeInLine(resume: UUID?, sessionID: SessionID?, announced: Bool, reserveOnly: Bool) -> Int? {
        if let resume, let i = jobQueue.firstIndex(where: { $0.id == resume && $0.detachable && $0.sessionID == sessionID }) {
            return i
        }
        guard sessionID != nil else { return nil }
        if announced {
            return jobQueue.firstIndex { $0.detachable && $0.announced && $0.sessionID == sessionID }
                ?? jobQueue.firstIndex { $0.detachable && $0.reservation && $0.sessionID == sessionID }
        }
        if reserveOnly {
            return jobQueue.firstIndex { $0.detachable && ($0.reservation || $0.announced) && $0.sessionID == sessionID }
        }
        return nil
    }

    /// The call waiting on `id` was cancelled (the agent was interrupted, or its client cut the call at
    /// its own time limit). The place is kept for `cancelledWaitGrace` for a call that comes back for it,
    /// or for as long as the request lasts when the session was told it will get a message.
    private func callCancelled(_ id: UUID, _ slot: ResumeSlot<WaitOutcome>) {
        guard let i = jobQueue.firstIndex(where: { $0.id == id }), jobQueue[i].slot === slot else { return }
        jobQueue[i].slot = nil
        slot.resolve(.gone)
        if jobQueue[i].promised { return }
        let token = UUID()
        jobQueue[i].orphan = token
        let grace = cancelledWaitGrace
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(grace))
            await self?.dropOrphan(id, token)
        }
    }

    private func dropOrphan(_ id: UUID, _ token: UUID, tell: Bool = false) {
        guard let i = jobQueue.firstIndex(where: { $0.id == id }), jobQueue[i].orphan == token else { return }
        expireJob(id, tell: tell)
    }

    /// The slice for `slot` is over: wake its caller, keep the entry queued. The caller tells the agent it
    /// will get a message, so from now on a grant or expiry is reported (`SlotNotice`).
    private func endSlice(_ id: UUID, _ slot: ResumeSlot<WaitOutcome>) {
        guard let i = jobQueue.firstIndex(where: { $0.id == id }), jobQueue[i].slot === slot else { return }
        jobQueue[i].slot = nil
        jobQueue[i].promised = true
        slot.resolve(.sliceEnded)
    }

    /// Keeps a slot granted while no call waited for `grantHold`, for the session to take up, and tells
    /// the session (a copy of a slot it already holds needs neither).
    private func parkTicket(_ t: HeavyJobTicket, waiter w: JobWaiter, shared: Bool) {
        parked[w.id] = t
        if shared { sharedParked.insert(w.id) }
        if w.reservation { reservationParks.insert(w.id) }
        let wid = w.id, hold = grantHold
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(hold))
            await self?.parkRanOut(wid)
        }
        guard !shared else { return }
        var kept = w
        kept.slot = nil
        parkedInfo[w.id] = (Date(), kept)
        // While others wait, the grant is kept only `contendedGrantHold`; checked again then, and whenever
        // someone joins the line later (`enqueue`).
        let contended = othersWaiting(than: t.sessionID)
        if contendedGrantHold < hold {
            let short = contendedGrantHold
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(short))
                await self?.contendedCheck(wid)
            }
        }
        if t.sessionID != nil {
            notify(.granted(t, waitID: w.id, reservation: w.reservation, keptFor: contended ? contendedGrantHold : hold))
        }
    }

    /// Someone other than `session` waits in line for a slot.
    private func othersWaiting(than session: SessionID?) -> Bool {
        jobQueue.contains { $0.sessionID == nil || $0.sessionID != session }
    }

    /// A parked grant held `contendedGrantHold` while others wait: if still unused, the slot goes to the
    /// next in line and the session keeps its place at the front for the rest of `grantHold`.
    private func contendedCheck(_ wid: UUID) async {
        guard let info = parkedInfo[wid], let t = parked[wid], !sharedParked.contains(wid),
              othersWaiting(than: t.sessionID),
              Date().timeIntervalSince(info.at) >= contendedGrantHold - 0.001 else { return }
        guard await grantStillUnused(wid) else { return }
        guard othersWaiting(than: t.sessionID) else { return }
        unpark(wid)
        running[t.id] = nil
        let until = info.at.addingTimeInterval(grantHold)
        bumped[wid] = (info.waiter, until)
        let keep = max(0, until.timeIntervalSinceNow)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(keep))
            await self?.dropBumped(wid)
        }
        log("slot: grant for \"\(HeavyJobClassifier.label(t.command))\" not used in \(Int(contendedGrantHold)) s while others wait, "
            + "passed on; place kept at the front")
        schedulePump()
        notify(.grantPassedOn(t, waitID: wid, placeKeptFor: keep))
    }

    private func dropBumped(_ wid: UUID) {
        guard let b = bumped[wid], b.until <= Date().addingTimeInterval(0.01) else { return }
        bumped[wid] = nil
    }

    /// Puts the session's bumped place back at the front of the line (the one `prefer` picks, else, unless
    /// `only`, its oldest) and returns its index.
    private func restoreBumped(sessionID: SessionID, prefer: (JobWaiter) -> Bool, only: Bool = false) -> Int? {
        let now = Date()
        let mine = bumped.filter { $0.value.waiter.sessionID == sessionID && $0.value.until > now }
            .sorted { $0.value.waiter.queuedAt < $1.value.waiter.queuedAt }
        guard let pick = mine.first(where: { prefer($0.value.waiter) }) ?? (only ? nil : mine.first) else { return nil }
        bumped[pick.key] = nil
        var w = pick.value.waiter
        w.slot = nil
        w.orphan = nil
        jobQueue.insert(w, at: 0)
        log("slot: \"\(HeavyJobClassifier.label(w.command))\" back at the front of the line")
        startRecheck()
        schedulePump()
        return 0
    }

    /// The parked grant `wid` is still parked and nothing of its session runs in it.
    private func grantStillUnused(_ wid: UUID) async -> Bool {
        guard let t = parked[wid], running[t.id] != nil else { return false }
        if t.announced, nestedJob(in: t) != nil { return false }
        await refreshJobs(force: true)
        guard let t2 = parked[wid], running[t2.id] != nil, running[t2.id]?.pid == nil else { return false }
        if t2.announced, let sid = t2.sessionID, scanCache?.scan.bySession[sid]?.first != nil { return false }
        return true
    }

    /// The hold of a parked grant is over. A slot the session has started using (a job of its own runs
    /// in it) stays; one never used is freed and the session told.
    private func parkRanOut(_ id: UUID) async {
        guard let t = parked[id] else { return }
        if sharedParked.contains(id) || running[t.id] == nil { unpark(id); return }
        if t.announced, nestedJob(in: t) != nil { unpark(id); return }
        await refreshJobs(force: true)
        guard parked[id] != nil, running[t.id] != nil else { return }
        if running[t.id]?.pid != nil { unpark(id); return }
        if t.announced, let sid = t.sessionID, let p = scanCache?.scan.bySession[sid]?.first {
            running[t.id]?.pid = p.pid
            unpark(id)
            return
        }
        unpark(id)
        running[t.id] = nil
        log("slot: grant for \"\(HeavyJobClassifier.label(t.command))\" not used in \(Int(grantHold)) s, freed")
        schedulePump()
        notify(.unusedGrantReleased(t))
    }

    /// Waiter ids whose parked ticket is the session's existing announced slot, not a slot of their own.
    private var sharedParked: Set<UUID> = []

    private func hand(_ t: HeavyJobTicket, to w: JobWaiter, shared: Bool = false) {
        if let slot = w.slot { slot.resolve(.granted(t)); return }
        parkTicket(t, waiter: w, shared: shared)
    }

    /// Number of slots granted to a sliced wait that nobody has come back for yet.
    public var parkedJobCount: Int { parked.count }

    public func release(_ ticket: HeavyJobTicket) {
        if let t = running[ticket.id] {
            endRun(t, "released")
        }
        for (wid, t) in parked where t.id == ticket.id { unpark(wid) }
        noteHeavyState()
        schedulePump()
    }

    /// Frees `ticket` and keeps the freed slot for `session` in the same step, so a pump that runs in
    /// between can't hand it to the next waiter first (wait_for_resources then heavy_job_begin).
    public func releaseAndReserve(_ ticket: HeavyJobTicket, for session: SessionID, seconds: TimeInterval) {
        running[ticket.id] = nil
        for (wid, t) in parked where t.id == ticket.id { unpark(wid) }
        reserveSlot(for: session, seconds: seconds)
        noteHeavyState()
        schedulePump()
    }

    /// Records the real pid once the job process exists, so dead jobs free their slot.
    public func attach(pid: Int32, to ticket: HeavyJobTicket) {
        running[ticket.id]?.pid = pid
    }

    private func admit(kind: HeavyJobKind, command: String, sessionID: SessionID?, pid: Int32?, announced: Bool = false,
                       expectedMinutes: Int? = nil, hook: Bool = false, toolUseID: String? = nil,
                       nestedIn: UUID? = nil, rodeAlong: Bool = false, waited: TimeInterval? = nil,
                       weight: HeavyJobWeight? = nil) -> HeavyJobTicket {
        var t = HeavyJobTicket(id: UUID(), kind: kind, command: command, sessionID: sessionID, pid: pid, since: .now)
        t.weight = HeavyJobPool.weight(kind: kind, command: command, announced: announced, given: weight)
        t.rodeAlong = rodeAlong
        t.waitedSeconds = waited
        t.announced = announced
        t.expectedMinutes = expectedMinutes
        t.hook = hook
        t.callOpen = hook
        t.toolUseID = toolUseID
        t.nestedIn = nestedIn
        running[t.id] = t
        if announced, nestedIn == nil, command != "wait_for_resources",
           let key = announcedMemoryKey(label: command, session: sessionID) { announcedKeys[t.id] = key }
        if let sessionID, reservation?.session == sessionID { reservation = nil }
        noteHeavyState()
        startMemorySampler()
        return t
    }

    /// A job that starts without waiting.
    private func logStart(kind: HeavyJobKind, command: String, announced: Bool, given: HeavyJobWeight?) {
        let w = Self.weightText(HeavyJobPool.weight(kind: kind, command: command, announced: announced, given: given), given: given)
        log("slot: started \"\(HeavyJobClassifier.label(command))\" at once (\(w))"
            + (poolMembers.isEmpty ? "" : " beside \(poolMembers.count)"))
    }

    /// "exclusive, asked for standard", so the log shows who chose the weight.
    static func weightText(_ w: HeavyJobWeight, given: HeavyJobWeight?) -> String {
        guard let given else { return w.rawValue }
        return given == w ? "\(w.rawValue), as asked" : "\(w.rawValue), asked for \(given.rawValue)"
    }

    /// The session a freed slot is kept for, while the reservation lasts.
    private var reservedSession: SessionID? {
        guard let r = reservation else { return nil }
        if r.until <= Date() { reservation = nil; return nil }
        return r.session
    }

    /// Keeps the next free heavy-job slot for `session` for `seconds` (it waited for it with
    /// wait_for_resources and is about to call heavy_job_begin).
    public func reserveSlot(for session: SessionID, seconds: TimeInterval) {
        reservation = (session, Date().addingTimeInterval(seconds))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds + 0.5))
            await self?.schedulePump()
        }
    }

    public func setSessionNamer(_ f: @escaping @Sendable (SessionID) -> String?) { sessionNamer = f }

    /// An announced slot this far past its estimate (or four hours with none) was forgotten: freed.
    static func overdue(_ t: HeavyJobTicket, now: Date = Date()) -> Bool {
        guard t.announced else { return false }
        let limit = t.expectedMinutes.map { Double(max($0 * 2, $0 + 30)) * 60 } ?? 4 * 3600
        return now.timeIntervalSince(t.since) > limit
    }

    /// Takes a queued heavy-job request out of the line: the one whose id is or starts with `id` (the
    /// id system_status shows for a queued job; at least 6 characters). Only `session`'s own requests,
    /// when a session asks. Its caller gets nil, as on a timeout. Returns what was cancelled.
    public func cancelQueued(id: String, session: SessionID?) -> [String] {
        let key = id.trimmingCharacters(in: CharacterSet(charactersIn: " .…")).lowercased()
        guard key.count >= 6 else { return [] }
        let gone = jobQueue.filter {
            $0.id.uuidString.lowercased().hasPrefix(key) && (session == nil || $0.sessionID == session)
        }
        for w in gone { expireJob(w.id) }
        var names = gone.map(\.command)
        for (wid, b) in bumped where wid.uuidString.lowercased().hasPrefix(key) && (session == nil || b.waiter.sessionID == session) {
            bumped[wid] = nil
            names.append(b.waiter.command)
        }
        for (wid, t) in parked where wid.uuidString.lowercased().hasPrefix(key) && (session == nil || t.sessionID == session) {
            // A copy of the session's own announced slot: the slot itself stays.
            if !sharedParked.contains(wid) { running[t.id] = nil }
            unpark(wid)
            names.append(t.command)
        }
        if !names.isEmpty { schedulePump() }
        return names
    }

    // MARK: Owner controls (the build queue page)

    /// Where the owner moves a queued job.
    public enum QueueMove: String, Sendable { case top, up, down, bottom }

    /// The owner moves a queued job (by the id the snapshot shows). `.top` also makes it next: quick jobs
    /// no longer go ahead of it, and the pool drains for it if it has to run alone. False when it isn't queued.
    @discardableResult
    public func moveQueued(id: String, _ move: QueueMove) -> Bool {
        guard let i = jobQueue.firstIndex(where: { $0.id.uuidString == id }) else { return false }
        var w = jobQueue.remove(at: i)
        let to: Int
        switch move {
        case .top: to = 0; w.passedBy = Self.maxQuickPasses
        case .up: to = max(0, i - 1)
        case .down: to = min(jobQueue.count, i + 1)
        case .bottom: to = jobQueue.count; w.passedBy = 0
        }
        jobQueue.insert(w, at: to)
        log("slot: owner moved \"\(HeavyJobClassifier.label(w.command))\" \(move.rawValue), now \(to + 1) of \(jobQueue.count)")
        signalChange(force: true)
        schedulePump()
        return true
    }

    /// The owner takes a queued job out of the line. Its caller gets nil, as on a timeout, and its agent a
    /// message. Returns what was removed.
    public func removeQueued(id: String) -> String? {
        let sid = jobQueue.first { $0.id.uuidString == id }?.sessionID
        guard let name = cancelQueued(id: id, session: nil).first else { return nil }
        log("slot: owner removed \"\(name.prefix(60))\" from the line")
        if let sid { notify(.removedByOwner(command: name, sessionID: sid)) }
        signalChange(force: true)
        return name
    }

    /// The owner stops a running job: its processes and everything under them get SIGTERM, then SIGKILL,
    /// and its slot is freed. `id` is a ticket's, or "external-<pid>" / "agent-<pid>" for heavy work no
    /// ticket covers. Agents themselves and this daemon are never signalled (`ProcessTree.terminate`).
    /// Returns what was stopped, nil when nothing matched.
    public func stopRunning(id: String) async -> String? {
        var pids: [Int32] = []
        let name: String
        if let t = running.values.first(where: { $0.id.uuidString == id }) {
            name = t.command
            if let p = t.pid { pids.append(p) }
            // An announced slot covers everything its session runs; a hook ticket without a pid yet,
            // whatever heavy work its session has going.
            if t.announced || t.pid == nil, let sid = t.sessionID {
                pids += scanCache?.scan.bySession[sid]?.map(\.pid) ?? []
            }
            for n in running.values where n.nestedIn == t.id {
                if let p = n.pid { pids.append(p) }
                running[n.id] = nil
            }
            release(t)
            if t.sessionID != nil { notify(.stoppedByOwner(t)) }
        } else if id.hasPrefix("external-") || id.hasPrefix("agent-"), let pid = id.split(separator: "-").last.flatMap({ Int32($0) }) {
            name = "process \(pid)"
            pids = [pid]
        } else {
            return nil
        }
        let n = await ProcessTree.terminate(pids, protect: managedRoots)
        log("slot: owner stopped \"\(name.prefix(60))\" (\(n) processes)")
        await refreshJobs(force: true)
        signalChange(force: true)
        schedulePump()
        return name
    }

    /// With `tell`, a place whose session was promised a message gets one (`placeExpired`).
    private func expireJob(_ id: UUID, tell: Bool = false) {
        guard let i = jobQueue.firstIndex(where: { $0.id == id }) else { return }
        let w = jobQueue.remove(at: i)
        log("slot: \"\(HeavyJobClassifier.label(w.command))\" left the line after \(Int(Date().timeIntervalSince(w.queuedAt))) s without a slot")
        signalChange()
        w.slot?.resolve(.gone)
        if tell, w.promised, w.slot == nil, let sid = w.sessionID { notify(.placeExpired(command: w.command, sessionID: sid)) }
        stopRecheckIfIdle()
    }

    private func reapDeadTickets() {
        for (id, t) in running {
            if let pid = t.pid, !inspector.isAlive(pid: pid) {
                // A hook call still running may start its next step: keep the slot, look for its process again.
                if t.hook && t.callOpen { running[id]?.pid = nil } else { endRun(t, "its process exited") }
                continue
            }
            if Self.overdue(t) { endRun(t, "held far past its estimate") }
        }
        noteHeavyState()
    }

    // MARK: Estimates and order

    /// A job expected to take at most this long goes ahead of longer ones in the line (`enqueue`).
    public static let quickJobSeconds: TimeInterval = 5 * 60
    /// A waiting job lets at most this many quick jobs go ahead of it, so a long job can't starve.
    public static let maxQuickPasses = 3
    /// Past run times kept per command signature (`durationKey`), newest last.
    static let historyDepth = 8
    private var durationHistory: [String: [TimeInterval]] = [:]

    /// What the line is known to need before an entry: a lower bound (jobs with no estimate count zero)
    /// and how many jobs gave none.
    public struct WaitEstimate: Sendable, Equatable {
        public var seconds: TimeInterval
        public var unknownJobs: Int
        public init(seconds: TimeInterval, unknownJobs: Int) { self.seconds = seconds; self.unknownJobs = unknownJobs }

        /// "about 25 min", "at least 25 min (2 jobs give no estimate)", "unknown (3 jobs give no estimate)".
        public var phrase: String {
            let mins = Int((seconds / 60).rounded(.up))
            let none = unknownJobs == 1 ? "1 job gives no estimate" : "\(unknownJobs) jobs give no estimate"
            if unknownJobs == 0 { return mins == 0 ? "under a minute" : "about \(mins) min" }
            return mins == 0 ? "unknown (\(none))" : "at least \(mins) min (\(none))"
        }
    }

    /// Groups runs of the same sort of command: the kind, the heavy program and the flags that change
    /// how long it takes ("swiftBuild:swift:--filter,test"). Labels of heavy_job_begin are free text, so
    /// only real commands (hook tickets) are recorded.
    static func durationKey(kind: HeavyJobKind, command: String) -> String {
        let marks: Set<String> = ["build", "test", "archive", "clean", "--filter", "--target", "-only-testing",
                                  "build-for-testing", "test-without-building", "assemble", "bundle", "install"]
        let segment = HeavyJobClassifier.segments(of: command).first { HeavyJobClassifier.classify($0.joined(separator: " ")) != nil } ?? []
        let program = segment.first { !$0.contains("=") && $0 != "xcrun" && $0 != "env" }
            .map { String($0.split(separator: "/").last ?? Substring($0)) } ?? ""
        let flags = Set(segment.map { $0.split(separator: ":").first.map(String.init) ?? $0 }.filter(marks.contains)).sorted()
        return "\(kind.rawValue):\(program):\(flags.joined(separator: ","))"
    }

    /// Jobs that ended recently, newest first, for the build queue's history.
    static let recentDepth = 12
    private var recent: [FinishedHeavyJob] = []
    public var recentJobs: [FinishedHeavyJob] { recent }

    /// Frees `t`'s slot and logs how long it was held and why it ended. Work inside a session's own slot
    /// takes no place of its own, so it isn't logged.
    private func endRun(_ t: HeavyJobTicket, _ why: String, now: Date = Date()) {
        recordRun(t, now: now)
        running[t.id] = nil
        guard t.nestedIn.map({ running[$0] == nil }) ?? true else { return }
        log("slot: ended \"\(HeavyJobClassifier.label(t.command))\" (\(t.weight.rawValue)) after \(Int(now.timeIntervalSince(t.since))) s: \(why)")
    }

    /// Notes a job that ended: in the recent list, and how long a hook job ran, for estimates of the next
    /// one like it.
    private func recordRun(_ t: HeavyJobTicket, now: Date = Date()) {
        let peak = jobMemory.removeValue(forKey: t.id)?.peak ?? 0
        let d = now.timeIntervalSince(t.since)
        if d >= 1, t.command != "wait_for_resources", !recent.contains(where: { $0.id == t.id.uuidString }) {
            recent.insert(FinishedHeavyJob(id: t.id.uuidString, kind: t.kind, command: t.command, sessionID: t.sessionID,
                                           startedAt: t.since, endedAt: now, waitedSeconds: t.waitedSeconds, weight: t.weight), at: 0)
            if recent.count > Self.recentDepth { recent.removeLast(recent.count - Self.recentDepth) }
            signalChange(force: true)
        }
        let memoryKey = announcedKeys.removeValue(forKey: t.id) ?? (t.hook ? Self.durationKey(kind: t.kind, command: t.command) : nil)
        if d >= 1, peak > 0, t.command != "wait_for_resources", let memoryKey {
            var peaks = peakHistory[memoryKey, default: []]
            peaks.append(peak)
            if peaks.count > Self.historyDepth { peaks.removeFirst(peaks.count - Self.historyDepth) }
            peakHistory[memoryKey] = peaks
            peakUsed[memoryKey] = now
            savePeaks()
            if t.announced { log("slot: \"\(HeavyJobClassifier.label(t.command))\" peak \(Self.gib(peak)) GB (\(memoryKey))") }
        }
        guard t.hook else { return }
        guard d >= 1 else { return }
        let key = Self.durationKey(kind: t.kind, command: t.command)
        var runs = durationHistory[key, default: []]
        runs.append(d)
        if runs.count > Self.historyDepth { runs.removeFirst(runs.count - Self.historyDepth) }
        durationHistory[key] = runs
        historyUsed[key] = now
        log("slot: \(HeavyJobClassifier.label(t.command)) ran \(Int(d)) s" + (peak > 0 ? ", peak \(Self.gib(peak)) GB" : ""))
        saveRunTimes()
    }

    // MARK: Run times across restarts

    /// Command signatures kept in the run-time file, the most recently run first.
    static let historyKeysKept = 64
    /// The longest run time believed (a day); anything else in the file is ignored.
    static let longestRun: TimeInterval = 86_400
    private var historyURL: URL?
    private var historyUsed: [String: Date] = [:]
    var historyKeyCount: Int { durationHistory.count }

    struct PersistedRunTimes: Codable {
        struct Entry: Codable { var seconds: [Double]; var lastRun: Date }
        var version = 1
        var runs: [String: Entry]
    }

    /// Reads the run times saved before a restart from `url` (a missing or unreadable file is an empty
    /// history) and from now on saves every recorded run there. Runs recorded before this call stay,
    /// newest last.
    public func restoreRunTimes(from url: URL) {
        historyURL = url
        restorePeaks(from: url.deletingLastPathComponent().appending(path: Self.peaksFileName))
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(PersistedRunTimes.self, from: data) else { return }
        for (key, e) in saved.runs where !key.isEmpty && key.count <= 200 {
            let good = e.seconds.filter { $0.isFinite && $0 >= 1 && $0 <= Self.longestRun }
            guard !good.isEmpty else { continue }
            let merged = Array((good + durationHistory[key, default: []]).suffix(Self.historyDepth))
            durationHistory[key] = merged
            historyUsed[key] = max(historyUsed[key] ?? .distantPast, e.lastRun)
        }
        trimHistory()
    }

    private func trimHistory() {
        guard durationHistory.count > Self.historyKeysKept else { return }
        let keep = Set(historyUsed.sorted { $0.value > $1.value }.prefix(Self.historyKeysKept).map(\.key))
        durationHistory = durationHistory.filter { keep.contains($0.key) }
        historyUsed = historyUsed.filter { keep.contains($0.key) }
    }

    /// Writes the history atomically (a crash mid-write leaves the old file). One small file per finished job.
    private func saveRunTimes() {
        guard let url = historyURL else { return }
        trimHistory()
        var runs: [String: PersistedRunTimes.Entry] = [:]
        for (key, secs) in durationHistory {
            runs[key] = .init(seconds: secs.map { ($0 * 10).rounded() / 10 }, lastRun: historyUsed[key] ?? Date())
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(PersistedRunTimes(runs: runs)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Memory per job

    /// Peak footprints of past hook runs, per command signature (`durationKey`), newest last. Saved next
    /// to the run times as `slot-memory.json`.
    private var peakHistory: [String: [UInt64]] = [:]
    /// Each running ticket's process-tree footprint: the latest sample and the highest seen.
    private var jobMemory: [UUID: (now: UInt64, peak: UInt64)] = [:]
    private var peaksURL: URL?
    private var peakUsed: [String: Date] = [:]
    /// The memory key of each running announced slot, worked out at the grant (the session may be gone
    /// when the slot ends).
    private var announcedKeys: [UUID: String] = [:]
    /// Names the project a session works in, for announced slots' memory keys. Without it the project is
    /// read from the session's name ("kernel (atlas)").
    private var sessionProject: (@Sendable (SessionID) -> String?)?
    private var memorySampler: Task<Void, Never>?
    static let peaksFileName = "slot-memory.json"
    /// How often running jobs are measured. Only while a job runs; nothing is sampled with the pool empty.
    static let memorySampleInterval: Duration = .seconds(5)
    /// The largest peak believed from the file (more than any Mac this runs on has).
    static let largestPeak: UInt64 = 512 * 1_073_741_824

    struct PersistedPeaks: Codable {
        var version = 1
        /// Bytes at peak per command signature, newest last.
        var peaks: [String: [UInt64]]
    }

    private func restorePeaks(from url: URL) {
        peaksURL = url
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(PersistedPeaks.self, from: data) else { return }
        for (key, bytes) in saved.peaks where !key.isEmpty && key.count <= 200 {
            let good = bytes.filter { $0 > 0 && $0 <= Self.largestPeak }
            guard !good.isEmpty else { continue }
            peakHistory[key] = Array((good + peakHistory[key, default: []]).suffix(Self.historyDepth))
            peakUsed[key] = peakUsed[key] ?? .distantPast
        }
    }

    private func savePeaks() {
        if peakHistory.count > Self.historyKeysKept {
            let keep = Set(peakHistory.keys.sorted { (peakUsed[$0] ?? .distantPast) > (peakUsed[$1] ?? .distantPast) }
                .prefix(Self.historyKeysKept))
            peakHistory = peakHistory.filter { keep.contains($0.key) }
            peakUsed = peakUsed.filter { keep.contains($0.key) }
        }
        guard let url = peaksURL else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(PersistedPeaks(peaks: peakHistory)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    public func setSessionProject(_ f: @escaping @Sendable (SessionID) -> String?) { sessionProject = f }

    /// The project of a session: from `sessionProject`, else the last parenthesised part of its name.
    private func project(of session: SessionID?) -> String? {
        guard let session else { return nil }
        if let p = sessionProject?(session), !p.isEmpty { return p }
        guard let name = sessionNamer?(session), name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return nil }
        let p = name[name.index(after: open)..<name.index(before: name.endIndex)].trimmingCharacters(in: .whitespaces)
        return p.isEmpty || p == "unknown project" ? nil : p
    }

    /// The memory key of an announced slot: its project plus what its label says it does
    /// (`announcedWork`), or the project alone. Nil without a known project.
    func announcedMemoryKey(label: String, session: SessionID?) -> String? {
        guard let p = project(of: session) else { return nil }
        let work = Self.announcedWork(label)
        return "announced:\(p.lowercased())" + (work.isEmpty ? "" : ":" + work)
    }

    /// What an announced label says the job does, normalized: the Xcode scheme when one is named
    /// (`-scheme X`), else the sorted kinds of work it names ("build+test", "captures"). Empty when it
    /// names none.
    static func announcedWork(_ label: String) -> String {
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }).map(String.init)
        if let i = words.firstIndex(of: "-scheme"), i + 1 < words.count { return "scheme:" + words[i + 1] }
        let kinds: [(String, [String])] = [
            ("archive", ["archive"]), ("bake", ["bake", "blender", "render", "renders"]),
            ("build", ["build", "rebuild", "compile"]), ("captures", ["capture", "captures", "screenshot", "screenshots", "shots", "recapture"]),
            ("uitest", ["uitest", "uitests", "xcuitest"]), ("test", ["test", "tests", "testing"]),
        ]
        var found = Set<String>()
        for (name, marks) in kinds where words.contains(where: { w in marks.contains(where: { w == $0 || (w.hasSuffix("tests") && $0 == "tests") }) }) {
            found.insert(name)
        }
        if words.contains("ui"), found.contains("test") { found.remove("test"); found.insert("uitest") }
        return found.sorted().joined(separator: "+")
    }

    /// What a job is expected to take at its peak: learned from earlier runs like it (a hook command by
    /// its signature, an announced slot by project and work), else the flat figure for its weight.
    private func jobEstimate(kind: HeavyJobKind, command: String, hook: Bool, announced: Bool = false,
                             session: SessionID? = nil, weight: HeavyJobWeight) -> UInt64 {
        if announced {
            let peaks = announcedMemoryKey(label: command, session: session).flatMap { peakHistory[$0] } ?? []
            return HeavyJobPool.estimate(peaks: peaks, weight: weight, announced: true)
        }
        let peaks = hook ? peakHistory[Self.durationKey(kind: kind, command: command)] ?? [] : []
        return HeavyJobPool.estimate(peaks: peaks, weight: weight)
    }

    private func jobEstimate(_ t: HeavyJobTicket) -> UInt64 {
        if t.announced, let key = announcedKeys[t.id] {
            return HeavyJobPool.estimate(peaks: peakHistory[key] ?? [], weight: t.weight, announced: true)
        }
        return jobEstimate(kind: t.kind, command: t.command, hook: t.hook, announced: t.announced, session: t.sessionID, weight: t.weight)
    }

    /// The expected peak of an announced slot with this label for `session`.
    public func expectedPeakBytes(announcedLabel label: String, session: SessionID) -> UInt64 {
        jobEstimate(kind: .other, command: label, hook: false, announced: true, session: session,
                    weight: HeavyJobPool.weight(kind: .other, command: label, announced: true))
    }

    /// The expected peak for a hook command, as the pool would use it now.
    public func expectedPeakBytes(kind: HeavyJobKind, command: String) -> UInt64 {
        jobEstimate(kind: kind, command: command, hook: true, weight: HeavyJobPool.weight(kind: kind, command: command, announced: false))
    }

    /// The processes whose trees make up a ticket's job: its own process; for an announced slot also
    /// every heavy process its session runs (from the last scan) and the jobs running inside the slot.
    private func jobPIDs(_ t: HeavyJobTicket) -> Set<Int32> {
        var pids = Set<Int32>()
        if let pid = t.pid { pids.insert(pid) }
        if t.announced {
            if let sid = t.sessionID, let procs = scanCache?.scan.bySession[sid] { pids.formUnion(procs.map(\.pid)) }
            for n in running.values where n.nestedIn == t.id { if let p = n.pid { pids.insert(p) } }
        }
        return pids
    }

    /// Measures every running job's process trees and keeps each one's peak. A few proc calls per job;
    /// runs before admission decisions and every `memorySampleInterval` while a job runs.
    func sampleJobMemory() {
        for (id, t) in running {
            let sizes = jobPIDs(t).compactMap { inspector.footprint(ofTree: $0) }
            let now = sizes.reduce(0, +)
            guard now > 0 || jobMemory[id] != nil else { continue }
            jobMemory[id] = (now, max(jobMemory[id]?.peak ?? 0, now))
        }
        for id in jobMemory.keys where running[id] == nil { jobMemory[id] = nil }
    }

    /// The latest footprint and the peak of a running ticket's job, nil before it has been measured.
    public func jobMemoryBytes(_ ticket: HeavyJobTicket) -> (now: UInt64, peak: UInt64)? { jobMemory[ticket.id] }

    private func startMemorySampler() {
        guard memorySampler == nil, !running.isEmpty else { return }
        memorySampler = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.memorySampleInterval)
                guard let self, await self.memorySamplerTick() else { return }
            }
        }
    }

    /// One sample of the running jobs; false (and the sampler ends) once none runs.
    private func memorySamplerTick() async -> Bool {
        guard !running.isEmpty else { memorySampler = nil; return false }
        // Announced slots are measured through their session's processes: look at the table again now
        // and then (a hook ticket's own pid needs no scan).
        if running.values.contains(where: \.announced), scanCache.map({ Date().timeIntervalSince($0.at) > 15 }) ?? true {
            let before = running.count
            await refreshJobs(force: true)
            if running.count != before { schedulePump() }
        }
        sampleJobMemory()
        await checkProgress()
        rollDay()
        return true
    }

    /// Median of the recorded runs like this command, nil with none.
    public func typicalSeconds(kind: HeavyJobKind, command: String) -> TimeInterval? {
        guard let runs = durationHistory[Self.durationKey(kind: kind, command: command)], !runs.isEmpty else { return nil }
        return runs.sorted()[runs.count / 2]
    }

    private func expectedSeconds(_ minutes: Int?, kind: HeavyJobKind, command: String, hook: Bool) -> TimeInterval? {
        if let minutes { return TimeInterval(minutes) * 60 }
        return hook ? typicalSeconds(kind: kind, command: command) : nil
    }

    private func expectedSeconds(_ w: JobWaiter) -> TimeInterval? {
        expectedSeconds(w.expectedMinutes, kind: w.kind, command: w.command, hook: w.hook)
    }

    /// Known time until the line reaches index `i`: what the slot holders have left of their estimates
    /// plus the estimates of the entries ahead, spread over the slots. A session's own work inside its
    /// slot doesn't wait for a slot, so it isn't counted.
    private func estimate(beforeIndex i: Int, now: Date = Date()) -> WaitEstimate {
        var total: TimeInterval = 0
        var unknown = externalJobs.count + untrackedJobs.count
        for t in running.values where t.nestedIn == nil {
            if let e = expectedSeconds(t.expectedMinutes, kind: t.kind, command: t.command, hook: t.hook) {
                total += max(0, e - now.timeIntervalSince(t.since))
            } else { unknown += 1 }
        }
        for w in jobQueue.prefix(i) where announcedSlot(of: w.sessionID) == nil {
            if let e = expectedSeconds(w) { total += e } else { unknown += 1 }
        }
        return WaitEstimate(seconds: total / Double(max(1, policy.heavyJobLimit)), unknownJobs: unknown)
    }

    /// The wait estimate for the queued entry `id` (a waitId), nil when it isn't in line.
    public func waitEstimate(for id: UUID) -> WaitEstimate? {
        jobQueue.firstIndex { $0.id == id }.map { estimate(beforeIndex: $0) }
    }

    /// The session's place (1-based) and estimate for its oldest hook request still in line.
    public func hookPlace(session: SessionID) -> (position: Int, estimate: WaitEstimate)? {
        guard let i = jobQueue.firstIndex(where: { $0.hook && $0.sessionID == session }) else { return nil }
        return (i + 1, estimate(beforeIndex: i))
    }

    /// The jobs ahead of index `i` are known to need longer than `wait`.
    private func waitIsHopeless(beforeIndex i: Int, within wait: Duration) -> Bool {
        estimate(beforeIndex: i).seconds > Double(wait.components.seconds)
    }

    /// Files `w` in the line: at the end, or for a quick job (estimate at most `quickJobSeconds`) ahead
    /// of the longer or unestimated jobs at the end of the line, past none that already let
    /// `maxQuickPasses` go ahead and past no other quick job. Returns its index.
    @discardableResult
    private func enqueue(_ w: JobWaiter) -> Int {
        // A grant parked past the contended hold while nobody waited is checked again now someone does.
        let now = Date()
        for (wid, info) in parkedInfo where info.waiter.sessionID != w.sessionID || w.sessionID == nil {
            guard now.timeIntervalSince(info.at) >= contendedGrantHold else { continue }
            Task { [weak self] in await self?.contendedCheck(wid) }
        }
        return place(w)
    }

    private func place(_ w: JobWaiter) -> Int {
        guard let mine = expectedSeconds(w), mine <= Self.quickJobSeconds else {
            jobQueue.append(w)
            signalChange()
            return jobQueue.count - 1
        }
        var i = jobQueue.count
        while i > 0 {
            let a = jobQueue[i - 1]
            if a.passedBy >= Self.maxQuickPasses { break }
            if let theirs = expectedSeconds(a), theirs <= Self.quickJobSeconds { break }
            // A session's own work waits inside its slot, not in this line's order.
            if announcedSlot(of: a.sessionID) != nil { break }
            i -= 1
        }
        for j in i..<jobQueue.count { jobQueue[j].passedBy += 1 }
        jobQueue.insert(w, at: i)
        signalChange()
        if i < jobQueue.count - 1 { log("slot: quick job \"\(HeavyJobClassifier.label(w.command))\" goes ahead of \(jobQueue.count - 1 - i)") }
        return i
    }

    // MARK: Change signal

    /// Told when the pool or the line changes (a job starts, ends, joins or leaves the line), so the build
    /// queue reaches the apps at once instead of on the next system tick. Never called while nothing changes.
    private var changeHandler: (@Sendable () -> Void)?
    private var lastSignature: (running: [UUID], line: [UUID]) = ([], [])

    public func setChangeHandler(_ f: (@Sendable () -> Void)?) { changeHandler = f }

    private func signalChange(force: Bool = false) {
        guard let f = changeHandler else { return }
        let sig = (running: running.keys.sorted { $0.uuidString < $1.uuidString }, line: jobQueue.map(\.id))
        guard force || sig != lastSignature else { return }
        lastSignature = sig
        f()
    }

    private var eventLog: (@Sendable (String) -> Void)?
    /// Slot events (grants with their wait, runs, quick jobs moved up) for the daemon log.
    public func setEventLog(_ f: @escaping @Sendable (String) -> Void) { eventLog = f }
    private func log(_ s: String) { eventLog?(s) }

    // MARK: Devices

    /// `viaHook` marks a lease a hook took for a shell boot (`xcrun simctl boot`, `emulator -avd`): it is
    /// dropped once that device is no longer booted, since no tool call releases it.
    public func acquireDevice(platform: DevicePlatform, id: String, name: String, sessionID: SessionID? = nil,
                              viaHook: Bool = false, timeout: Duration = .seconds(600)) async -> DeviceLease? {
        if let existing = deviceLeases[id], existing.holderSessionID == sessionID { return existing }
        let ext = await externalDevices()
        let mem = await deviceMemory(ext)
        // From here to the grant nothing awaits: the count and the grant are one step, so two callers
        // can never both take the last place.
        pruneDevices(ext)
        // One booted device is one lease, whether it is asked for by udid, name, serial or avd.
        let key = canonicalKey(id, ext)
        if let existing = deviceLeases[key], existing.holderSessionID == sessionID { return existing }
        if !deviceQueue.contains(where: { deviceFits(id: canonicalKey($0.deviceID, ext), platform: $0.platform, ext, mem) }),
           deviceFits(id: key, platform: platform, ext, mem) {
            return grant(platform: platform, id: id, name: name, sessionID: sessionID, viaHook: viaHook)
        }
        if timeout <= .zero { return nil }
        var w = DeviceWaiter(platform: platform, deviceID: id, name: name, sessionID: sessionID, slot: ResumeSlot())
        w.viaHook = viaHook
        deviceQueue.append(w)
        let wid = w.id, slot = w.slot
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expireDevice(wid)
        }
        startRecheck()
        schedulePump()
        return await withTaskCancellationHandler {
            await slot.wait()
        } onCancel: {
            Task { [weak self] in await self?.expireDevice(wid) }
        }
    }

    /// Records how a leased device is held, for viewers turning its screenshots.
    public func setDeviceOrientation(id: String, _ orientation: DeviceOrientation) {
        guard deviceLeases[id] != nil else { return }
        deviceLeases[id]?.orientation = orientation == .portrait ? nil : orientation
    }

    /// Records a folding phone's hinge angle.
    public func setDeviceHinge(id: String, degrees: Double) {
        guard deviceLeases[id] != nil else { return }
        deviceLeases[id]?.hingeAngle = degrees
    }

    // MARK: Idle devices

    /// Marks a leased device as in use now (a tool call touched it).
    public func touchDevice(id: String, at now: Date = .now) {
        guard deviceLeases[id] != nil else { return }
        deviceActivity[id] = now
    }

    /// Marks every device a session holds as in use now.
    public func touchDevices(heldBy session: SessionID?, at now: Date = .now) {
        for l in deviceLeases.values where l.holderSessionID == session { deviceActivity[l.id] = now }
    }

    /// A viewer (the Mac app's live view) is looking at the device: it doesn't count as idle until the view
    /// closes, or for at most `viewerTTL` (an app that crashed never says the view closed).
    public func setDeviceViewer(id: String, attached: Bool, at now: Date = .now) {
        if attached { deviceViewers[id] = now } else { deviceViewers[id] = nil; deviceActivity[id] = now }
    }

    /// The Mac app went away: none of its live views are open any more.
    public func clearDeviceViewers(at now: Date = .now) {
        for id in deviceViewers.keys { deviceActivity[id] = now }
        deviceViewers = [:]
    }

    /// How long until the first viewer runs out, so the idle sweep can wake for it. Nil with no viewers.
    public func nextViewerExpiry(now: Date = .now) -> Duration? {
        deviceViewers.values.map { max(0, $0.addingTimeInterval(viewerTTL).timeIntervalSince(now)) }.min().map { .seconds($0.rounded(.up)) }
    }

    private func viewed(_ id: String, now: Date) -> Bool {
        guard let at = deviceViewers[id] else { return false }
        let end = at.addingTimeInterval(viewerTTL)
        if now < end { return true }
        deviceViewers[id] = nil
        deviceActivity[id] = max(deviceActivity[id] ?? end, end)
        return false
    }

    /// A tool call that targets these devices (udids, serials or lease ids) starts. They are not idle until
    /// the matching `endDeviceUse`. Returns the lease keys to pass back.
    public func beginDeviceUse(_ refs: [String], at now: Date = .now) -> [String] {
        let keys = Set(refs.compactMap(resolveLeaseKey))
        for k in keys { deviceInUse[k, default: 0] += 1; deviceActivity[k] = now }
        return Array(keys)
    }

    public func endDeviceUse(_ keys: [String], at now: Date = .now) {
        for k in keys {
            let n = (deviceInUse[k] ?? 1) - 1
            deviceInUse[k] = n > 0 ? n : nil
            if deviceLeases[k] != nil || adopted[k] != nil { deviceActivity[k] = now }
        }
    }

    /// Adopted devices (booted, nobody holds them) are swept only after this many idle limits.
    static let adoptedIdleFactor: Double = 4

    /// Leases among `candidates` idle for at least `idleFor`, plus how long until the next one
    /// would expire (nil when none is waiting). Devices with a viewer or a tool call in flight are skipped.
    /// Adopted devices among the candidates expire after `adoptedIdleFactor` times as long.
    public func idleDevices(among candidates: Set<String>, idleFor: Duration, now: Date = .now) -> (expired: [DeviceLease], next: Duration?) {
        let limit = TimeInterval(idleFor.components.seconds)
        var expired: [DeviceLease] = []
        var next: TimeInterval?
        let pool = deviceLeases.values.map { ($0, limit) } + adopted.values.map { ($0, limit * Self.adoptedIdleFactor) }
        for (l, lim) in pool where candidates.contains(l.id) && (deviceInUse[l.id] ?? 0) == 0 && !viewed(l.id, now: now) {
            let left = lim - now.timeIntervalSince(deviceActivity[l.id] ?? l.since)
            if left <= 0 { expired.append(l) } else { next = min(next ?? left, left) }
        }
        return (expired, next.map { .seconds($0.rounded(.up)) })
    }

    /// Ids the idle sweep watches besides the devices the tool router booted in this run: leases restored
    /// from disk after a restart and adopted devices.
    public var sweepCandidates: Set<String> { restoredLeases.union(adopted.keys) }

    /// Releases a lease unconditionally (the gate's own bookkeeping, the idle sweep, the Mac app).
    public func releaseDevice(id: String) {
        dropLease(resolveLeaseKey(id) ?? id)
        deviceCache = nil
        schedulePump()
    }

    /// Releases `id` for `session`: refused (false) when another session holds it, unless `force`.
    /// A nil session is the Mac app and may always release.
    @discardableResult
    public func releaseDevice(id: String, by session: SessionID?, force: Bool = false) -> Bool {
        let key = resolveLeaseKey(id) ?? id
        if let l = deviceLeases[key], let holder = l.holderSessionID, let session, holder != session, !force { return false }
        releaseDevice(id: key)
        return true
    }

    private func dropLease(_ id: String) {
        deviceActivity[id] = nil
        deviceViewers[id] = nil
        deviceInUse[id] = nil
        deviceLeases[id] = nil
        hookLeases[id] = nil
        restoredLeases.remove(id)
        adopted[id] = nil
        deviceAliases = deviceAliases.filter { $0.value != id }
        if xcodePending.removeValue(forKey: id) != nil || !xcodeLeases.isEmpty {
            for (s, keys) in xcodeLeases where keys.contains(id) {
                let rest = keys.subtracting([id])
                xcodeLeases[s] = rest.isEmpty ? nil : rest
            }
        }
        persist()
    }

    /// The lease a device reference (lease id, udid, adb serial) belongs to.
    public func lease(forDevice ref: String) -> DeviceLease? { resolveLeaseKey(ref).flatMap { deviceLeases[$0] } }

    /// Leases `session` holds, oldest first.
    public func leases(heldBy session: SessionID?) -> [DeviceLease] {
        deviceLeases.values.filter { $0.holderSessionID == session }.sorted { $0.since < $1.since }
    }

    /// An emulator booted under `leaseID` (`avd:<name>`) answers to adb as `serial`.
    public func noteDeviceSerial(_ serial: String, for leaseID: String) {
        guard deviceLeases[leaseID] != nil else { return }
        deviceAliases[serial] = leaseID
        adopted[serial] = nil
        persist()
    }

    /// The session ended: shell-booted devices it held become adopted (swept on the conservative clock).
    public func sessionEnded(_ session: SessionID) {
        for (id, _) in hookLeases {
            guard let l = deviceLeases[id], l.holderSessionID == session else { continue }
            let placeholder = xcodePending[id] != nil
            dropLease(id)
            if placeholder { continue }
            adopted[id] = DeviceLease(id: id, platform: l.platform, name: l.name)
            deviceActivity[id] = .now
        }
        xcodeLeases[session] = nil
        // Its places in line and the slots kept for it go too.
        for w in jobQueue where w.sessionID == session { expireJob(w.id) }
        bumped = bumped.filter { $0.value.waiter.sessionID != session }
        for (wid, t) in parked where t.sessionID == session {
            if !sharedParked.contains(wid) { running[t.id] = nil }
            unpark(wid)
        }
        schedulePump()
    }

    // MARK: Xcode device sessions

    /// Leases taken for Xcode MCP device sessions and runs, per session.
    private var xcodeLeases: [SessionID: Set<String>] = [:]
    /// Leases for Xcode's current destination, which the hook can't name, keyed by placeholder, with the
    /// devices that were booted when each was granted.
    private var xcodePending: [String: Set<String>] = [:]

    public static let xcodePlaceholderPrefix = "xcode-device:"

    /// Takes a device lease for an Xcode device session or run (the PreToolUse of Xcode's
    /// DeviceInteractionStartSession, StartWorkspaceSession or RunProject), so a simulator Xcode boots counts
    /// against `maxBootedDevices` like sim_boot. `device` is the identifier the tool names; empty means
    /// Xcode's current destination, leased under a placeholder until a newly booted device shows up (the
    /// lease then moves to it), or dropped after `hookLeaseGrace` when Xcode used a device already booted.
    public func acquireXcodeDevice(sessionID: SessionID, device: String, timeout: Duration) async -> DeviceLease? {
        let named = !device.isEmpty
        let id = named ? device : Self.xcodePlaceholderPrefix + sessionID
        let before = named ? [] : Set(await externalDevices().map(\.id))
        guard let lease = await acquireDevice(platform: .ios, id: id, name: named ? device : "Xcode run destination",
                                              sessionID: sessionID, viaHook: true, timeout: timeout) else { return nil }
        if !named, xcodePending[lease.id] == nil { xcodePending[lease.id] = before }
        xcodeLeases[sessionID, default: []].insert(lease.id)
        return lease
    }

    /// The session's Xcode device session or run ended (DeviceInteractionEndSession, StopProject), or its
    /// turn did without one. Its leases go. A device still booted becomes adopted (swept on the conservative
    /// clock) and keeps counting against the cap while it is booted. With `keepPending`, a lease still
    /// waiting for Xcode's boot stays (it is dropped by itself if no device shows up).
    public func releaseXcodeDevices(session: SessionID, keepPending: Bool = false) async {
        guard let keys = xcodeLeases[session], !keys.isEmpty else { return }
        let ext = await externalDevices()
        var kept: Set<String> = []
        for id in keys {
            guard let l = deviceLeases[id], l.holderSessionID == session else { continue }
            if xcodePending[id] != nil {
                if keepPending { kept.insert(id) } else { dropLease(id) }
                continue
            }
            dropLease(id)
            if isBooted(id, ext) {
                adopted[id] = DeviceLease(id: id, platform: l.platform, name: l.name)
                deviceActivity[id] = .now
            }
        }
        xcodeLeases[session] = kept.isEmpty ? nil : kept
        schedulePump()
    }

    /// Leases held for Xcode device sessions and runs by `session`.
    public func xcodeDeviceLeases(session: SessionID) -> [DeviceLease] {
        (xcodeLeases[session] ?? []).compactMap { deviceLeases[$0] }
    }

    /// A placeholder lease moves to the device Xcode booted: one booted after the grant that no lease covers.
    private func settleXcodeLeases(_ ext: [DeviceLease], now: Date) {
        for (key, before) in xcodePending {
            guard let l = deviceLeases[key] else { xcodePending[key] = nil; continue }
            guard let d = ext.first(where: { $0.platform == .ios && !before.contains($0.id) && leaseKey(for: $0) == nil })
            else { continue }
            dropLease(key)
            deviceLeases[d.id] = DeviceLease(id: d.id, platform: d.platform, name: d.name, holderSessionID: l.holderSessionID, since: l.since)
            hookLeases[d.id] = now
            deviceActivity[d.id] = now
            adopted[d.id] = nil
            if let s = l.holderSessionID { xcodeLeases[s, default: []].insert(d.id) }
            persist()
        }
    }

    private func resolveLeaseKey(_ ref: String) -> String? {
        if deviceLeases[ref] != nil || adopted[ref] != nil { return ref }
        if let a = deviceAliases[ref], deviceLeases[a] != nil { return a }
        if let d = deviceCache?.devices.first(where: { $0.id == ref }), let k = leaseKey(for: d) { return k }
        return nil
    }

    private func grant(platform: DevicePlatform, id: String, name: String, sessionID: SessionID?, viaHook: Bool = false) -> DeviceLease {
        let lease = DeviceLease(id: id, platform: platform, name: name, holderSessionID: sessionID)
        deviceLeases[id] = lease
        if viaHook { hookLeases[id] = .now }
        adopted = adopted.filter { $0.key != id && leaseKey(for: $0.value) == nil }
        persist()
        return lease
    }

    // MARK: Persistence

    private struct PersistedDevices: Codable {
        struct Entry: Codable {
            var lease: DeviceLease
            var hook: Bool
            var serial: String?
        }
        var leases: [Entry]
    }

    /// Reads the leases saved before a restart from `url`, keeps the ones whose device is still booted,
    /// adopts booted devices nobody holds, and from now on saves every lease change there.
    @discardableResult
    public func restoreDevices(from url: URL, at now: Date = .now) async -> [RestoredDevice] {
        persistenceURL = url
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PersistedDevices.self, from: $0) }?.leases ?? []
        deviceCache = nil
        let ext = await externalDevices()
        var restored: [RestoredDevice] = []
        for e in saved where deviceLeases[e.lease.id] == nil {
            if let s = e.serial { deviceAliases[s] = e.lease.id }
            guard isBooted(e.lease.id, ext) else {
                if let s = e.serial { deviceAliases[s] = nil }
                continue
            }
            deviceLeases[e.lease.id] = e.lease
            deviceActivity[e.lease.id] = now
            if e.hook { hookLeases[e.lease.id] = now } else { restoredLeases.insert(e.lease.id) }
            restored.append(RestoredDevice(lease: e.lease, hook: e.hook, serial: e.serial))
        }
        for d in ext where leaseKey(for: d) == nil && adopted[d.id] == nil {
            adopted[d.id] = DeviceLease(id: d.id, platform: d.platform, name: d.name, since: now)
            deviceActivity[d.id] = now
        }
        persist()
        return restored
    }

    private func persist() {
        guard let url = persistenceURL else { return }
        let entries = deviceLeases.values.filter { !$0.id.hasPrefix("wait-probe-") }.sorted { $0.since < $1.since }.map { l in
            PersistedDevices.Entry(lease: l, hook: hookLeases[l.id] != nil, serial: deviceAliases.first { $0.value == l.id }?.key)
        }
        guard let data = try? JSONEncoder().encode(PersistedDevices(leases: entries)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func expireDevice(_ id: UUID) {
        guard let i = deviceQueue.firstIndex(where: { $0.id == id }) else { return }
        deviceQueue.remove(at: i).slot.resolve(nil)
        stopRecheckIfIdle()
    }

    private func externalDevices() async -> [DeviceLease] {
        if let c = deviceCache, Date().timeIntervalSince(c.at) < deviceCacheSeconds { return c.devices }
        let devices = await inspector.bootedDevices()
        deviceCache = (.now, devices)
        if let f = bootedSimsObserver {
            let sims = devices.filter { $0.platform == .ios }
            Task { await f(sims) }
        }
        return devices
    }

    // MARK: Boot watch (simslim)

    /// Whether heavy work runs now (a build slot ticket, an xcodebuild outside JoinerCode, or a heavy process
    /// in an agent's tree), and the sessions doing it.
    public struct HeavyWorkState: Sendable, Equatable {
        public var busy: Bool
        public var sessions: [SessionID]
        public init(busy: Bool, sessions: [SessionID]) { self.busy = busy; self.sessions = sessions }
    }

    public func heavyWorkState() async -> HeavyWorkState {
        await refreshJobs()
        return currentHeavyWork()
    }

    private func currentHeavyWork() -> HeavyWorkState {
        var sessions: [SessionID] = []
        for s in runningTickets.compactMap(\.sessionID) + untrackedJobs.compactMap(\.session) where !sessions.contains(s) { sessions.append(s) }
        return HeavyWorkState(busy: !running.isEmpty || !externalJobs.isEmpty || !untrackedJobs.isEmpty, sessions: sessions)
    }

    /// `booted`: every fresh look at the booted simulators (the admission refresh). `idle`: the last heavy
    /// job ended.
    public func setBootWatch(booted: @escaping @Sendable ([DeviceLease]) async -> Void, idle: @escaping @Sendable () async -> Void) {
        bootedSimsObserver = booted
        heavyIdleObserver = idle
        wasHeavyBusy = currentHeavyWork().busy
    }

    /// A fresh look at the booted devices now, past the cache (a device set change was seen).
    public func refreshBootedDevices() async {
        deviceCache = nil
        _ = await externalDevices()
    }

    private func noteHeavyState() {
        signalChange()
        let busy = currentHeavyWork().busy
        defer { wasHeavyBusy = busy }
        guard wasHeavyBusy, !busy, let f = heavyIdleObserver else { return }
        Task { await f() }
    }

    /// The lease a booted device belongs to: same id, its adb serial alias, or (for leases keyed by name,
    /// as an emulator's `avd:<name>` is) the same name on the same platform.
    private func leaseKey(for d: DeviceLease) -> String? {
        if deviceLeases[d.id] != nil { return d.id }
        if let a = deviceAliases[d.id], deviceLeases[a] != nil { return a }
        let key = d.platform == .android ? "avd:" + d.name : d.name
        if deviceLeases[key]?.platform == d.platform { return key }
        return nil
    }

    /// Distinct booted devices: our leases plus anything else booted, each device once.
    private func distinctBooted(_ ext: [DeviceLease]) -> Set<String> {
        var ids = Set(deviceLeases.keys)
        for d in ext { ids.insert(leaseKey(for: d) ?? d.id) }
        return ids
    }

    /// Whether the device a lease id names is among the booted ones.
    private func isBooted(_ id: String, _ ext: [DeviceLease]) -> Bool {
        ext.contains { d in
            d.id == id || deviceAliases[d.id] == id
                || (d.platform == .android && "avd:" + d.name == id) || (d.platform == .ios && d.name == id)
        }
    }

    /// The key of the lease already held for the device `id` names, under any of its names (udid, simulator
    /// name, adb serial, `avd:<name>`), or `id` itself when none is held. Simulator names are not unique:
    /// two booted simulators with one name are taken as one.
    private func canonicalKey(_ id: String, _ ext: [DeviceLease]) -> String {
        if deviceLeases[id] != nil { return id }
        if let a = deviceAliases[id], deviceLeases[a] != nil { return a }
        for d in ext where d.id == id || deviceAliases[d.id] == id
            || (d.platform == .ios && d.name == id) || (d.platform == .android && "avd:" + d.name == id) {
            if let k = leaseKey(for: d) { return k }
        }
        return id
    }

    /// Synchronous: callers check and grant in one step with no await in between. With a memory budget
    /// (simslim installed) the first `maxBootedDevices` always fit as before; more fit while their measured
    /// footprints plus the new one and a margin stay under the budget, up to the budget's hard cap.
    private func deviceFits(id: String, platform: DevicePlatform, _ ext: [DeviceLease], _ mem: DeviceMemoryContext?) -> Bool {
        if deviceLeases[id] != nil { return false }       // someone else holds this one
        if isBooted(id, ext) { return true }
        let booted = distinctBooted(ext)
        guard let budget = memoryBudget, let mem else { return booted.count < policy.maxBootedDevices }
        let newBytes = expectedBytes(id, platform)
        guard budget.admits(booted: booted.map { footprintBytes($0, ext) }, newBytes: newBytes,
                            floor: policy.maxBootedDevices, physical: mem.physical, pressure: mem.pressure) else { return false }
        // Past the floor a device also needs room in the memory the build pool sees, and swap not growing.
        if booted.count < policy.maxBootedDevices { return true }
        return !mem.swapGrowing && mem.sharedFree >= newBytes + budget.marginBytes
    }

    // MARK: Device memory

    struct DeviceMemoryContext {
        var physical: UInt64; var pressure: MemoryPressure
        /// Memory left under the hold line after running jobs' reservations (the build pool's view).
        var sharedFree: UInt64 = .max
        var swapGrowing = false
    }

    /// Turns the memory-aware cap on (simslim installed) or off (nil: the plain count cap).
    public func setDeviceMemoryBudget(_ budget: DeviceMemoryBudget?, simslimInstalled: Bool) {
        memoryBudget = budget
        self.simslimInstalled = simslimInstalled
        schedulePump()
    }

    public var deviceMemoryBudget: DeviceMemoryBudget? { memoryBudget }

    /// Measures booted simulators by udid. Called on admission decisions; the provider caches.
    public func setFootprintProvider(_ f: @escaping @Sendable ([String]) async -> [String: DeviceFootprint]) { footprintProvider = f }

    /// A fresh measurement of one device (after a boot or a mode change); nil forgets it.
    public func noteDeviceFootprint(id: String, _ f: DeviceFootprint?) {
        footprints[id] = f
        if f != nil { expectedFootprints[id] = nil }
    }

    public func noteDeviceFootprints(_ all: [String: DeviceFootprint]) {
        for (id, f) in all { noteDeviceFootprint(id: id, f) }
    }

    /// What a device about to boot will use, until it is measured: a slim simulator is admitted as slim.
    public func expectDeviceFootprint(id: String, bytes: UInt64?) { expectedFootprints[id] = bytes }

    public func deviceFootprint(id: String) -> DeviceFootprint? { footprints[id] }

    public func setBootPreparer(_ f: @escaping @Sendable (DevicePlatform, String, SessionID?) async -> String?) { bootPreparer = f }

    /// A hook granted a lease for a shell or Xcode boot of `id`: give the host a chance to set the device
    /// up first (slim it while it is shut down). Returns a note for the agent, if any.
    public func prepareHookBoot(platform: DevicePlatform, id: String, session: SessionID?) async -> String? {
        guard let f = bootPreparer else { return nil }
        return await f(platform, id, session)
    }

    private func footprintBytes(_ key: String, _ ext: [DeviceLease]) -> UInt64 {
        if let f = footprints[key] { return f.bytes }
        if let id = ext.first(where: { leaseKey(for: $0) == key || $0.id == key })?.id, let f = footprints[id] { return f.bytes }
        if let e = expectedFootprints[key] { return e }
        let platform = deviceLeases[key]?.platform ?? ext.first { $0.id == key || leaseKey(for: $0) == key }?.platform ?? .ios
        return (memoryBudget ?? .standard).estimate(platform)
    }

    private func expectedBytes(_ id: String, _ platform: DevicePlatform) -> UInt64 {
        expectedFootprints[id] ?? footprints[id]?.bytes ?? (memoryBudget ?? .standard).estimate(platform)
    }

    /// Physical memory and pressure for a device decision, after asking the provider about the booted
    /// simulators. Nil without a memory budget, so the plain cap costs nothing.
    private func deviceMemory(_ ext: [DeviceLease]) async -> DeviceMemoryContext? {
        guard memoryBudget != nil else { return nil }
        if let provider = footprintProvider {
            let ids = ext.filter { $0.platform == .ios }.map(\.id)
            if !ids.isEmpty {
                for (id, f) in await provider(ids) { footprints[id] = f; expectedFootprints[id] = nil }
                // A shell boot by name leases and expects under the name; it is measured under its udid.
                for d in ext where footprints[d.id] != nil {
                    if let key = leaseKey(for: d) { expectedFootprints[key] = nil }
                }
            }
        }
        let snap = await monitor.snapshot()
        recordSwap(snap)
        sampleJobMemory()
        let r = poolResources(snap)
        return DeviceMemoryContext(physical: snap.memoryTotalBytes, pressure: snap.memoryPressure,
                                   sharedFree: r.free(holdAt: policy.holdAtMemoryUsedFraction, reserved: HeavyJobPool.reserved(poolMembers)),
                                   swapGrowing: r.swapGrowing)
    }

    /// Hook leases whose device is gone (after a grace for the boot) are dropped; adopted devices no
    /// longer booted are forgotten.
    static let hookLeaseGrace: TimeInterval = 180
    private func pruneDevices(_ ext: [DeviceLease], now: Date = .now) {
        if !xcodePending.isEmpty { settleXcodeLeases(ext, now: now) }
        for (id, at) in hookLeases where now.timeIntervalSince(at) > Self.hookLeaseGrace && !isBooted(id, ext) { dropLease(id) }
        let gone = adopted.keys.filter { !isBooted($0, ext) }
        for id in gone { adopted[id] = nil }
        // A measurement is only good while its device runs.
        for id in footprints.keys where !isBooted(id, ext) && deviceLeases[id] == nil { footprints[id] = nil }
    }

    // MARK: Queue health
    //
    // Found in joinerd.log (Oct 19 to Nov 25): gated Gradle commands held the only slot for 61 to 115
    // minutes with flat memory and others queued (nothing frees a live hook ticket), and the queue sat
    // idle for over an hour behind a disk or memory hold that no log line or agent message named.

    /// CPU and progress of one running gated command.
    struct JobProgress {
        var cpu: UInt64
        var checkedAt: Date
        var lastActive: Date
        var warnedStuck = false
        var warnedLong = false
    }
    private var progress: [UUID: JobProgress] = [:]
    /// Gradle and Kotlin daemons: CPU at the last look and when it last moved.
    private var daemonCPU: [Int32: (cpu: UInt64, lastActive: Date)] = [:]
    /// The resource hold on the whole queue now (disk, heat, critical pressure): its kind, since when,
    /// and the sessions already told.
    private var queueHold: (key: String, reasons: [String], since: Date, told: Set<SessionID>)?
    /// When the queue last had work waiting, nothing running and nothing holding it, yet nothing started.
    private var stalledSince: Date?
    private var lastDiskRelief: Date?
    /// Session and command pairs already told to split device work from their build (`adviseSplitOnce`).
    private var splitAdvised: Set<String> = []
    private var diskRelief: (@Sendable () async -> DiskRelief.Result)?
    private var day = DayStats()

    struct DayStats {
        var key = DayStats.key(Date())
        var grants = 0
        var waited: TimeInterval = 0
        var longestWait: TimeInterval = 0
        var held: [String: TimeInterval] = [:]
        var stuckStopped = 0
        static func key(_ d: Date) -> String { String(ISO8601DateFormatter().string(from: d).prefix(10)) }
    }

    /// How often a running gated command's CPU is compared.
    static let progressInterval: TimeInterval = 30
    /// A window counts as work when the job used at least this share of one core in it.
    static let activeCPUShare = 0.01
    /// No work for this long: the agent and the owner are told the job looks stuck.
    static let stuckWarnAfter: TimeInterval = 10 * 60
    /// No work for this long while others wait: the job is stopped and its slot freed.
    static let stuckStopAfter: TimeInterval = 20 * 60
    /// The same with nobody waiting.
    static let stuckStopAlone: TimeInterval = 45 * 60
    /// A queue hold is reported once it has lasted this long (memory holds come and go).
    static let holdReportAfter: TimeInterval = 60
    /// Within this much under the disk floor a job that would run alone still starts.
    static let diskTolerance: UInt64 = 2_000_000_000
    /// Disk relief runs at most this often.
    static let diskReliefInterval: TimeInterval = 30 * 60
    /// A build daemon whose CPU hasn't moved for this long is stopped when memory holds the queue.
    static let idleDaemonAfter: TimeInterval = 20 * 60

    /// True the first time `session` sends `command`, false when it sends the same command again: a
    /// bundled build is turned back once with advice to split it, then let through if the agent insists.
    public func adviseSplitOnce(session: SessionID, command: String) -> Bool {
        if splitAdvised.count > 500 { splitAdvised.removeAll() }
        return splitAdvised.insert(session + "\u{1}" + command).inserted
    }

    /// What frees disk when the floor holds the queue (`DiskRelief.run`); nil leaves disk alone.
    public func setDiskRelief(_ f: (@Sendable () async -> DiskRelief.Result)?) { diskRelief = f }

    /// Longer than this past its usual time, a gated command is reported as running long.
    static func overrunLimit(typical: TimeInterval) -> TimeInterval { max(typical * 3, typical + 30 * 60) }

    /// Whether `cpu` nanoseconds over `window` seconds is work rather than a process waiting.
    static func isActive(cpuDelta: UInt64, window: TimeInterval) -> Bool {
        window > 0 && Double(cpuDelta) >= window * 1e9 * activeCPUShare
    }

    /// The gated commands that hold a slot of their own (not a session's work inside its announced slot).
    private var gatedHolders: [HeavyJobTicket] {
        running.values.filter { $0.hook && $0.pid != nil && ($0.nestedIn.map { running[$0] == nil } ?? true) }
    }

    /// Compares each running gated command's CPU with the last look: warns when one has done nothing for
    /// `stuckWarnAfter`, stops it after `stuckStopAfter` (others waiting) or `stuckStopAlone`. Gradle's
    /// work runs in its daemon, outside the command's tree, so a Gradle job also counts the daemons' CPU.
    func checkProgress(now: Date = Date()) async {
        for id in progress.keys where running[id] == nil { progress[id] = nil }
        var gradleCPU: UInt64?
        var stuck: [HeavyJobTicket] = []
        for t in gatedHolders {
            let own = jobPIDs(t).compactMap { inspector.cpuNanos(ofTree: $0) }
            guard !own.isEmpty else { continue }
            var cpu = own.reduce(0, &+)
            if t.kind == .gradle {
                if gradleCPU == nil { gradleCPU = sampleDaemons(now: now).filter { !$0.ideOwned }.map(\.cpu).reduce(0, &+) }
                cpu &+= gradleCPU ?? 0
            }
            guard var p = progress[t.id] else {
                progress[t.id] = JobProgress(cpu: cpu, checkedAt: now, lastActive: now); continue
            }
            let window = now.timeIntervalSince(p.checkedAt)
            guard window >= Self.progressInterval else { continue }
            // A daemon that went away makes the sum drop: count that as work, not as a stall.
            let active = cpu < p.cpu || Self.isActive(cpuDelta: cpu - p.cpu, window: window)
            p.cpu = cpu; p.checkedAt = now
            if active {
                if p.warnedStuck { log("slot: \"\(HeavyJobClassifier.label(t.command))\" is working again") }
                p.lastActive = now; p.warnedStuck = false
            }
            let idle = now.timeIntervalSince(p.lastActive)
            if idle >= Self.stuckWarnAfter, !p.warnedStuck {
                p.warnedStuck = true
                log("slot: \"\(HeavyJobClassifier.label(t.command))\" looks stuck: no CPU for \(Int(idle / 60)) min, \(jobQueue.count) waiting")
                notify(.looksStuck(t, idleMinutes: Int(idle / 60), stopInMinutes: Int(((jobQueue.isEmpty ? Self.stuckStopAlone : Self.stuckStopAfter) - idle) / 60)))
                signalChange(force: true)
            }
            if !p.warnedLong, let typical = typicalSeconds(kind: t.kind, command: t.command),
               now.timeIntervalSince(t.since) > Self.overrunLimit(typical: typical) {
                p.warnedLong = true
                log("slot: \"\(HeavyJobClassifier.label(t.command))\" has run \(Int(now.timeIntervalSince(t.since) / 60)) min, usually \(Int((typical / 60).rounded(.up))) min")
                notify(.runningLong(t, minutes: Int(now.timeIntervalSince(t.since) / 60), usualMinutes: Int((typical / 60).rounded(.up))))
            }
            progress[t.id] = p
            if idle >= (jobQueue.isEmpty ? Self.stuckStopAlone : Self.stuckStopAfter) { stuck.append(t) }
        }
        for t in stuck { await stopStuck(t, now: now) }
    }

    /// Minutes a running ticket has shown no CPU, once it is past the warning; nil while it works.
    func stuckMinutes(_ t: HeavyJobTicket, now: Date = Date()) -> Int? {
        guard let p = progress[t.id], p.warnedStuck else { return nil }
        return Int(now.timeIntervalSince(p.lastActive) / 60)
    }

    /// Ends a job that did no work for too long, frees its slot and tells its agent. For Gradle, the
    /// daemons that sat idle as long go too: a wedged daemon holding a lock hangs the next run as well.
    private func stopStuck(_ t: HeavyJobTicket, now: Date) async {
        guard running[t.id] != nil else { return }
        var pids = Array(jobPIDs(t))
        if t.kind == .gradle {
            let idle = daemonCPU.filter { now.timeIntervalSince($0.value.lastActive) >= Self.stuckWarnAfter }.map(\.key)
            let ide = Set(inspector.buildDaemons().filter(\.ideOwned).map(\.pid))
            pids += idle.filter { !ide.contains($0) }
        }
        let idleMin = progress[t.id].map { Int(now.timeIntervalSince($0.lastActive) / 60) } ?? 0
        recordRun(t, now: now)
        running[t.id] = nil
        for (wid, p) in parked where p.id == t.id { unpark(wid) }
        progress[t.id] = nil
        day.stuckStopped += 1
        let n = await ProcessTree.terminate(pids, protect: managedRoots)
        log("slot: stopped stuck \"\(HeavyJobClassifier.label(t.command))\" after \(idleMin) min with no CPU (\(n) processes), \(jobQueue.count) waiting")
        notify(.stoppedStuck(t, idleMinutes: idleMin))
        await refreshJobs(force: true)
        signalChange(force: true)
        schedulePump()
    }

    /// Looks at the Gradle and Kotlin daemons' CPU and notes when each last moved.
    @discardableResult
    private func sampleDaemons(now: Date) -> [(pid: Int32, cpu: UInt64, ideOwned: Bool)] {
        let found = inspector.buildDaemons()
        var out: [(pid: Int32, cpu: UInt64, ideOwned: Bool)] = []
        var seen = Set<Int32>()
        for d in found {
            guard let cpu = inspector.cpuNanos(ofTree: d.pid) else { continue }
            seen.insert(d.pid)
            if let prior = daemonCPU[d.pid] {
                let moved = cpu < prior.cpu || cpu - prior.cpu >= 500_000_000
                daemonCPU[d.pid] = (cpu, moved ? now : prior.lastActive)
            } else {
                daemonCPU[d.pid] = (cpu, now)
            }
            out.append((d.pid, cpu, d.ideOwned))
        }
        for pid in daemonCPU.keys where !seen.contains(pid) { daemonCPU[pid] = nil }
        return out
    }

    /// While memory holds the queue: stops Gradle and Kotlin daemons (not an IDE's) that have done
    /// nothing for `idleDaemonAfter` and that no running Gradle job could be using. Each takes 1 to 2 GB
    /// and Gradle keeps them for three hours by default.
    private func reapIdleDaemons(now: Date) async {
        guard !running.values.contains(where: { $0.kind == .gradle }) else { return }
        let ds = sampleDaemons(now: now)
        let idle = ds.filter { !$0.ideOwned && (daemonCPU[$0.pid].map { now.timeIntervalSince($0.lastActive) >= Self.idleDaemonAfter } ?? false) }
        guard !idle.isEmpty else { return }
        let n = await ProcessTree.terminate(idle.map(\.pid), protect: managedRoots)
        for d in idle { daemonCPU[d.pid] = nil }
        log("slot: stopped \(idle.count) idle build daemon\(idle.count == 1 ? "" : "s") to free memory (\(n) processes)")
        wake()
    }

    /// The kind of a hold, without the figures that change every look ("Disk  GB free, under the  GB floor").
    static func holdKey(_ reasons: [String]) -> String {
        reasons.map { String($0.filter { !$0.isNumber && $0 != "." }) }.sorted().joined(separator: "|")
    }

    /// Notes that a resource verdict holds the whole queue: logs it, tells each waiting session once
    /// after `holdReportAfter`, and starts disk relief or the idle daemon reaper when they could help.
    private func noteHold(_ v: AdmissionVerdict, now: Date = Date()) async {
        let holding = v.reasons.filter { r in !r.hasPrefix("Thermal state is fair") }
        let key = Self.holdKey(holding)
        if queueHold?.key != key {
            if let old = queueHold { endHold(old, now: now) }
            queueHold = (key, holding, now, [])
            log("slot: queue held: \(holding.joined(separator: "; ")); \(jobQueue.count) waiting, \(running.count) running")
        } else {
            queueHold?.reasons = holding
        }
        guard var h = queueHold else { return }
        let lasted = now.timeIntervalSince(h.since)
        if lasted >= Self.holdReportAfter {
            let waiting = Set(jobQueue.compactMap(\.sessionID)).subtracting(h.told)
            if !waiting.isEmpty {
                h.told.formUnion(waiting)
                queueHold = h
                notify(.queueHeld(reasons: holding, sessionIDs: Array(waiting), nothingRunning: poolIdle))
            }
        }
        let diskFull = holding.contains { $0.hasPrefix("Disk ") }
        if diskFull, let relief = diskRelief, lastDiskRelief.map({ now.timeIntervalSince($0) >= Self.diskReliefInterval }) ?? true {
            lastDiskRelief = now
            Task { [weak self] in
                let r = await relief()
                await self?.diskReliefDone(r)
            }
        }
        if holding.contains(where: { $0.hasPrefix("RAM ") || $0.hasPrefix("Memory pressure") || $0.hasPrefix("Swap") }) {
            await reapIdleDaemons(now: now)
        }
    }

    private func diskReliefDone(_ r: DiskRelief.Result) {
        log("slot: disk relief freed \(Self.gib(r.freedBytes)) GB" + (r.removed.isEmpty ? "" : " (" + r.removed.prefix(6).joined(separator: ", ")
            + (r.removed.count > 6 ? ", \(r.removed.count - 6) more" : "") + ")"))
        if r.freedBytes > 0 { wake() }
    }

    private func endHold(_ h: (key: String, reasons: [String], since: Date, told: Set<SessionID>), now: Date) {
        let s = now.timeIntervalSince(h.since)
        day.held[h.reasons.first.map { String($0.prefix { !$0.isNumber }).trimmingCharacters(in: .whitespaces) } ?? "?", default: 0] += s
        log("slot: queue hold over after \(Int(s)) s (\(h.reasons.joined(separator: "; ")))")
    }

    private func clearHold(now: Date = Date()) {
        guard let h = queueHold else { return }
        queueHold = nil
        endHold(h, now: now)
    }

    /// The queue has work, nothing runs, nothing holds it, and still nothing started: logs why once a
    /// minute has passed and drops a reservation whose session isn't in line (the one way it can stall).
    private func checkStall(now: Date = Date()) {
        guard !jobQueue.isEmpty, poolIdle,
              jobQueue.contains(where: { announcedSlot(of: $0.sessionID) == nil }) else { stalledSince = nil; return }
        guard let since = stalledSince else { stalledSince = now; return }
        guard now.timeIntervalSince(since) >= 60 else { return }
        var why = "reservation \(reservation.map { $0.session } ?? "none")"
        if let r = reservation, !jobQueue.contains(where: { $0.sessionID == r.session }) {
            reservation = nil
            why += ", dropped (its session isn't in line)"
        }
        log("slot: ERROR queue stalled \(Int(now.timeIntervalSince(since))) s with \(jobQueue.count) waiting and nothing running; \(why)")
        stalledSince = now
        schedulePump()
    }

    /// Counts a grant for the day's summary.
    private func noteGrant(waited: TimeInterval) {
        rollDay()
        day.grants += 1
        day.waited += waited
        day.longestWait = max(day.longestWait, waited)
    }

    /// Logs the day's summary once the date changes.
    private func rollDay(now: Date = Date()) {
        let key = DayStats.key(now)
        guard key != day.key else { return }
        let d = day
        if d.grants > 0 || !d.held.isEmpty || d.stuckStopped > 0 {
            let held = d.held.sorted { $0.value > $1.value }.map { "\($0.key) \(Int($0.value / 60)) min" }.joined(separator: ", ")
            log("slot: day \(d.key): \(d.grants) granted, average wait \(d.grants > 0 ? Int(d.waited / Double(d.grants)) : 0) s, "
                + "longest \(Int(d.longestWait / 60)) min, held: \(held.isEmpty ? "never" : held), stuck jobs stopped: \(d.stuckStopped)")
        }
        day = DayStats(key: key)
    }

    // MARK: Pump

    private func schedulePump() {
        if pumping { pumpAgain = true; return }
        Task { await self.pump() }
    }

    private func pump() async {
        if pumping { pumpAgain = true; return }
        pumping = true
        defer { pumping = false }
        repeat {
            pumpAgain = false
            await pumpJobs()
            await pumpDevices()
        } while pumpAgain
        stopRecheckIfIdle()
    }

    private func pumpJobs() async {
        reapDeadTickets()
        guard !jobQueue.isEmpty else { clearHold(); stalledSince = nil; lineBlock = nil; return }
        await refreshJobs()
        sampleJobMemory()
        serveInsideSlots()
        // A kept slot goes to its session first; with that session not in the queue, nobody else takes it
        // until the reservation runs out.
        if let r = reservedSession {
            if let i = jobQueue.firstIndex(where: { $0.sessionID == r }), i > 0 { jobQueue.insert(jobQueue.remove(at: i), at: 0) }
            else if !jobQueue.contains(where: { $0.sessionID == r }) { return }
        }
        while true {
            // Waiters of a session that holds an announced slot wait for that slot, not for a free one.
            let line = jobQueue.indices.filter { announcedSlot(of: jobQueue[$0].sessionID) == nil }
            guard let head = line.first else { noteBlocked(jobQueue.first, nil); return }
            let snap = await monitor.snapshot()
            recordSwap(snap)
            let v = resourceVerdict(snap, heavy: true, firstJob: poolIdle)
            if v.level == .hold { stalledSince = nil; lineBlock = nil; await noteHold(v); return }
            clearHold()
            // State may have changed while awaiting: the line is read again from here on, with no await.
            guard let (i, rideAlong) = nextToStart(snap) else {
                noteBlocked(jobQueue.indices.contains(head) ? jobQueue[head] : jobQueue.first, snap)
                checkStall()
                return
            }
            lineBlock = nil
            stalledSince = nil
            let first = jobQueue[i]
            if let r = reservedSession, first.sessionID != r { return }
            // The places it went ahead of were passed once more (aging: `maxQuickPasses`).
            for j in jobQueue.indices where j < i && announcedSlot(of: jobQueue[j].sessionID) == nil { jobQueue[j].passedBy += 1 }
            jobQueue.remove(at: i)
            let waited = Date().timeIntervalSince(first.queuedAt)
            let ticket = admit(kind: first.kind, command: first.command,
                               sessionID: first.sessionID, pid: first.pid, announced: first.announced,
                               expectedMinutes: first.expectedMinutes, hook: first.hook, toolUseID: first.toolUseID,
                               rodeAlong: rideAlong, waited: waited, weight: first.weight)
            hand(ticket, to: first)
            noteGrant(waited: waited)
            log("slot: granted \"\(HeavyJobClassifier.label(first.command))\" after waiting \(Int(waited)) s, "
                + "\(Self.weightText(ticket.weight, given: first.weight)), \(jobQueue.count) still queued" + (first.slot == nil ? ", agent away" : "")
                + (i > 0 ? ", ahead of \(i) that can't start yet" : "") + (rideAlong ? ", riding along" : "")
                + (running.count > 1 ? ", \(running.count) running" : "")
                + ", memory \(Self.gib(snap.memoryUsedBytes)) of \(Self.gibRound(snap.memoryTotalBytes)) GB used, "
                + "expects \(Self.gib(jobEstimate(ticket))) GB")
            resetBackoff()
            // The session's own requests queued behind it now run inside the slot.
            if first.announced { serveInsideSlots() }
        }
    }

    /// Logs why the first in line can't start, once per change of reason, so a long wait in the log says
    /// what it waited for. `snap` is nil when only work inside a session's own slot is waiting.
    private func noteBlocked(_ waiter: JobWaiter?, _ snap: SystemSnapshot?) {
        guard let w = waiter else { return }
        let key: String, reason: String
        if let slot = announcedSlot(of: w.sessionID) {
            let block = insideBlock(slot, kind: w.kind, command: w.command)
            key = "inside:" + (block?.key ?? "own")
            reason = block?.reason ?? "An earlier job runs in its session's own slot"
        } else if let snap {
            guard let block = poolDecision(w, snap).block else { return }
            (key, reason) = (block.key, block.reason)
        } else { return }
        guard lineBlock?.id != w.id || lineBlock?.key != key else { return }
        lineBlock = (w.id, key)
        log("slot: \"\(HeavyJobClassifier.label(w.command))\" is first in line and waits: \(reason). "
            + "\(jobQueue.count) waiting, \(poolMembers.count) running, \(externalJobs.count) outside JoinerCode, "
            + "\(untrackedJobs.count) without a slot"
            + (snap.map { ", memory \(Self.gib($0.memoryUsedBytes)) of \(Self.gibRound($0.memoryTotalBytes)) GB used" } ?? ""))
    }

    /// The waiter that may start now and whether it rides along: the first in line that fits the pool,
    /// going ahead of earlier ones that don't fit only while each of those has been passed fewer than
    /// `maxQuickPasses` times. A waiter passed that often is next whatever comes: the pool drains for it.
    private func nextToStart(_ snap: SystemSnapshot) -> (index: Int, rideAlong: Bool)? {
        let reserved = reservedSession
        for i in jobQueue.indices {
            let w = jobQueue[i]
            if announcedSlot(of: w.sessionID) != nil { continue }
            if let reserved, w.sessionID != reserved { continue }
            let d = poolDecision(w, snap)
            if d.block == nil { return preferPresent(over: i, rideAlong: d.rideAlong, snap) }
            if w.passedBy >= Self.maxQuickPasses { return nil }
        }
        return nil
    }

    /// The waiter `i` may start, but its agent is away (a heavy_job_begin with no call waiting; a grant
    /// reaches it only as a message and went unused for 90 s 102 times in the log by Nov 25). A later waiter whose call is
    /// waiting and that may start too goes first, unless `i` has been passed `maxQuickPasses` times.
    private func preferPresent(over i: Int, rideAlong: Bool, _ snap: SystemSnapshot) -> (index: Int, rideAlong: Bool) {
        let w = jobQueue[i]
        // A hook retry was told its place is kept and comes back within seconds: it keeps it.
        guard w.slot == nil, !w.hook, !w.reservation, w.passedBy < Self.maxQuickPasses, reservedSession == nil else { return (i, rideAlong) }
        for j in jobQueue.indices where j > i {
            let c = jobQueue[j]
            guard c.slot != nil, announcedSlot(of: c.sessionID) == nil else { continue }
            let d = poolDecision(c, snap)
            if d.block == nil {
                log("slot: \"\(HeavyJobClassifier.label(c.command))\" goes ahead of \"\(HeavyJobClassifier.label(w.command, limit: 40))\" (its agent is away)")
                return (j, d.rideAlong)
            }
        }
        return (i, rideAlong)
    }

    // MARK: Pool

    /// The jobs that take a place in the pool: tickets of their own (not a session's work inside its slot).
    private var poolMembers: [HeavyJobPool.Member] {
        running.values.filter { t in t.nestedIn.map { running[$0] == nil } ?? true }
            .map { HeavyJobPool.Member(weight: $0.weight, label: $0.command.isEmpty ? $0.kind.rawValue : HeavyJobClassifier.label($0.command),
                                        rodeAlong: $0.rodeAlong, expectedBytes: jobEstimate($0), measuredBytes: jobMemory[$0.id]?.now) }
    }

    /// The one memory view jobs and devices are admitted against: what is used, what booting devices and
    /// running jobs will still take, pressure and swap growth.
    private func poolResources(_ snap: SystemSnapshot) -> HeavyJobPool.Resources {
        HeavyJobPool.Resources(totalBytes: snap.memoryTotalBytes, usedBytes: snap.memoryUsedBytes, pressure: snap.memoryPressure,
                               swapGrowing: swapGrowth(snap) >= Self.swapGrowthHoldBytes / 4, pendingDeviceBytes: pendingDeviceBytes)
    }

    /// Devices leased whose footprint isn't measured yet (booting): what they are expected to use.
    private var pendingDeviceBytes: UInt64 {
        deviceLeases.keys.filter { footprints[$0] == nil }.map { expectedFootprints[$0] ?? 0 }.reduce(0, +)
    }

    private func poolDecision(kind: HeavyJobKind, command: String, announced: Bool, expectedMinutes: Int?, hook: Bool,
                              weight given: HeavyJobWeight? = nil, session: SessionID? = nil, _ snap: SystemSnapshot) -> (block: HeavyJobPool.Block?, rideAlong: Bool) {
        let weight = HeavyJobPool.weight(kind: kind, command: command, announced: announced, given: given)
        let quick = HeavyJobPool.isQuick(kind: kind, command: command,
                                         expected: expectedSeconds(expectedMinutes, kind: kind, command: command, hook: hook))
        return HeavyJobPool.decide(weight: weight, quick: quick, running: poolMembers,
                                   others: externalJobs.count + untrackedJobs.count, policy: policy, resources: poolResources(snap),
                                   need: jobEstimate(kind: kind, command: command, hook: hook, announced: announced,
                                                     session: session, weight: weight))
    }

    private func poolDecision(_ w: JobWaiter, _ snap: SystemSnapshot) -> (block: HeavyJobPool.Block?, rideAlong: Bool) {
        if let next = nextAloneInside, next.id != w.id { return (.exclusiveNext(HeavyJobClassifier.label(next.command)), false) }
        return poolDecision(kind: w.kind, command: w.command, announced: w.announced, expectedMinutes: w.expectedMinutes, hook: w.hook,
                     weight: w.weight, session: w.sessionID, snap)
    }

    /// Serves waiters of sessions that hold an announced slot, in arrival order: a second announce gets
    /// the slot itself, other work runs in it once the session's earlier job there has ended.
    private func serveInsideSlots() {
        var i = 0
        while i < jobQueue.count {
            let w = jobQueue[i]
            guard let slot = announcedSlot(of: w.sessionID) else { i += 1; continue }
            if w.announced {
                jobQueue.remove(at: i)
                slotTaken(slot.id)
                hand(slot, to: w, shared: true)
                continue
            }
            if nestedJob(in: slot) != nil || insideBlock(slot, kind: w.kind, command: w.command) != nil { i += 1; continue }
            jobQueue.remove(at: i)
            let t = admitInside(slot, kind: w.kind, command: w.command, sessionID: w.sessionID, pid: w.pid,
                                expectedMinutes: w.expectedMinutes, hook: w.hook, toolUseID: w.toolUseID)
            hand(t, to: w)
            resetBackoff()
        }
    }

    /// Serves every waiter that fits now, in arrival order. A waiter for a device someone else holds
    /// doesn't hold up the ones behind it.
    private func pumpDevices() async {
        guard !deviceQueue.isEmpty else { return }
        let ext = await externalDevices()
        let mem = await deviceMemory(ext)
        // Synchronous from here: each grant is counted before the next waiter is looked at.
        pruneDevices(ext)
        var i = 0
        while i < deviceQueue.count {
            let w = deviceQueue[i]
            let key = canonicalKey(w.deviceID, ext)
            if let l = deviceLeases[key], l.holderSessionID == w.sessionID {
                deviceQueue.remove(at: i); w.slot.resolve(l); continue
            }
            if deviceFits(id: key, platform: w.platform, ext, mem) {
                deviceQueue.remove(at: i)
                w.slot.resolve(grant(platform: w.platform, id: w.deviceID, name: w.name, sessionID: w.sessionID, viaHook: w.viaHook))
                resetBackoff()
                continue
            }
            i += 1
        }
    }

    /// While anyone waits: wake on memory pressure changes and on the exit of every process that holds a
    /// slot, and recheck on a timer that backs off from `recheckInterval` to 15 s for the rest.
    private func startRecheck() {
        guard !(jobQueue.isEmpty && deviceQueue.isEmpty) else { return }
        if pressureSource == nil {
            let src = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
            src.setEventHandler { [weak self] in Task { await self?.wake() } }
            src.resume()
            pressureSource = src
        }
        watchHolderExits()
        guard recheckTask == nil else { return }
        let first = recheckInterval
        let longest = min(Duration.seconds(15), recheckInterval * 64)
        recheckTask = Task { [weak self] in
            var delay = first
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                await self.pump()
                delay = min(delay * 2, longest)
            }
        }
    }

    /// One process-exit source per pid that occupies a slot (tickets, outside jobs, ungated agent jobs).
    private func watchHolderExits() {
        let pids = Set(running.values.compactMap(\.pid) + externalJobs.map(\.pid) + untrackedJobs.map(\.proc.pid))
        for (pid, src) in exitSources where !pids.contains(pid) { src.cancel(); exitSources[pid] = nil }
        for pid in pids where exitSources[pid] == nil {
            let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
            src.setEventHandler { [weak self] in Task { await self?.wake() } }
            src.resume()
            exitSources[pid] = src
        }
    }

    private func wake() {
        scanCache = nil
        schedulePump()
    }

    /// Something was granted: start the backoff over for whoever still waits.
    private func resetBackoff() {
        recheckTask?.cancel()
        recheckTask = nil
    }

    private func stopRecheckIfIdle() {
        if jobQueue.isEmpty, deviceQueue.isEmpty {
            recheckTask?.cancel()
            recheckTask = nil
            pressureSource?.cancel()
            pressureSource = nil
            for src in exitSources.values { src.cancel() }
            exitSources = [:]
        } else {
            startRecheck()
        }
    }

    // MARK: Verdicts

    private func recordSwap(_ snap: SystemSnapshot, now: Date = Date()) {
        swapSamples.append((snap.timestamp, snap.swapUsedBytes))
        swapSamples.removeAll { snap.timestamp.timeIntervalSince($0.at) > 120 }
        if let bytes = swapCounter() {
            swapOutSamples.append((now, bytes))
            // Keep the window plus the newest sample older than it, the baseline for sparse looks.
            if let base = swapOutSamples.lastIndex(where: { now.timeIntervalSince($0.at) >= 120 }), base > 0 {
                swapOutSamples.removeFirst(base)
            }
            if swapOutSamples.count > 64 { swapOutSamples.removeFirst(swapOutSamples.count - 64) }
        }
    }

    /// Growth of swap over the last two minutes: the larger of the swap-in-use samples (against the
    /// lowest in the window) and the kernel's cumulative swap-out counter, which works however far apart
    /// the looks are (a gap longer than two minutes is scaled down to a two-minute rate).
    private func swapGrowth(_ snap: SystemSnapshot) -> UInt64 {
        let sampled: UInt64 = swapSamples.map(\.bytes).min().map { snap.swapUsedBytes > $0 ? snap.swapUsedBytes - $0 : 0 } ?? 0
        return max(sampled, Self.counterGrowth(swapOutSamples))
    }

    static func counterGrowth(_ samples: [(at: Date, bytes: UInt64)]) -> UInt64 {
        guard let last = samples.last, let first = samples.first else { return 0 }
        let base = samples.last(where: { last.at.timeIntervalSince($0.at) >= 120 }) ?? first
        guard last.bytes > base.bytes else { return 0 }
        let span = last.at.timeIntervalSince(base.at)
        let grown = Double(last.bytes - base.bytes)
        return UInt64(span > 120 ? grown * 120 / span : grown)
    }

    static let swapGrowthHoldBytes: UInt64 = 256 * 1_048_576
    /// At the sticky "warning" level, heavy work holds only when less than 30% of RAM is free.
    static let warnHoldUsedFraction = 0.70

    /// Nothing heavy runs: no ticket of its own, no outside or ungated heavy process.
    private var poolIdle: Bool { poolMembers.isEmpty && externalJobs.isEmpty && untrackedJobs.isEmpty }

    /// `firstJob`: nothing heavy runs, so a job would start alone. The memory line, elevated pressure and
    /// swap growth then only caution (a job never waits for room it can't get with the Mac idle); only
    /// critical pressure holds it. They hold second and later jobs. Disk and heat hold either way.
    private func resourceVerdict(_ snap: SystemSnapshot, heavy: Bool, firstJob: Bool = false) -> AdmissionVerdict {
        var level = AdmissionVerdict.Level.go
        var reasons: [String] = []
        func raise(_ l: AdmissionVerdict.Level, _ why: String) {
            reasons.append(why)
            if l == .hold || (l == .caution && level == .go) { level = l }
        }
        /// A memory hold that a first job starts through.
        func raiseMemory(_ l: AdmissionVerdict.Level, _ why: String) { raise(firstJob && l == .hold ? .caution : l, why) }
        let total = Double(snap.memoryTotalBytes)
        let fraction = total > 0 ? Double(snap.memoryUsedBytes) / total : 0
        let ram = "RAM \(Self.gib(snap.memoryUsedBytes)) of \(Self.gibRound(snap.memoryTotalBytes)) GB used"
        let holdAt = heavy ? policy.holdAtMemoryUsedFraction : min(1, policy.holdAtMemoryUsedFraction + 0.05)
        if fraction >= holdAt { raiseMemory(.hold, ram) }
        else if fraction >= holdAt - 0.07 { raise(.caution, ram) }

        // macOS can leave the pressure level at "warning" for hours once swap is in use, even with RAM to
        // spare and nothing running (46% free on Nov 1). Alone it means caution. It holds heavy work only
        // with free memory under 30% (same rule as scripts/with-build-lock.sh) or swap still growing.
        let swapGrowing = heavy && swapGrowth(snap) >= Self.swapGrowthHoldBytes / 4
        switch snap.memoryPressure {
        case .critical: raise(.hold, "Memory pressure is critical")
        case .warning: raiseMemory(heavy && (fraction >= Self.warnHoldUsedFraction || swapGrowing) ? .hold : .caution, "Memory pressure is elevated")
        case .normal: break
        }
        if heavy {
            let growth = swapGrowth(snap)
            if growth >= Self.swapGrowthHoldBytes {
                raiseMemory(.hold, "Swap grew by \(growth / 1_048_576) MB in the last two minutes (\(Self.gb(snap.swapUsedBytes)) GB in use)")
            }
        }
        if snap.diskFreeBytes < policy.minFreeDiskBytes {
            let msg = "Disk \(Self.gbRound(snap.diskFreeBytes)) GB free, under the \(Self.gbRound(policy.minFreeDiskBytes)) GB floor"
            // A job that would run alone still starts just under the floor: one build doesn't fill a
            // couple of GB, and holding the whole queue for 0.2 GB (Nov 25) helped nobody.
            let nearFloor = firstJob && snap.diskFreeBytes + Self.diskTolerance >= policy.minFreeDiskBytes
            raise(heavy && !nearFloor ? .hold : .caution, msg)
        }
        switch snap.thermal {
        case .critical: raise(.hold, "Thermal state is critical, the Mac is throttling")
        case .serious: raise(heavy ? .hold : .caution, "Thermal state is serious, the Mac is throttling")
        case .fair: if heavy { raise(.caution, "Thermal state is fair") }
        case .nominal: break
        }
        return AdmissionVerdict(level: level, reasons: reasons)
    }

    /// "\"Ember test pass\" (other) running 82 min of about 20 for Agent 1 (bible)"
    private func describe(_ t: HeavyJobTicket) -> String {
        let who = t.sessionID.map { " for " + (sessionNamer?($0) ?? $0) } ?? ""
        let mins = Int(Date().timeIntervalSince(t.since) / 60)
        let label = t.command.isEmpty ? t.kind.rawValue : "\"\(t.command)\" (\(t.kind.rawValue))"
        return "\(label) running \(mins) min" + (t.expectedMinutes.map { " of about \($0)" } ?? "") + who
            + (stuckMinutes(t).map { ", no CPU for \($0) min, looks stuck" } ?? "")
    }

    private func describeExternal(_ p: HeavyProcess) -> String {
        "\(p.kind.rawValue) (\(p.name), pid \(p.pid)) is running outside JoinerCode"
    }

    /// A heavy process an agent started without a hook (counted, not held back).
    private func describeUngated(_ j: (session: SessionID?, proc: HeavyProcess)) -> String {
        let who = j.session.map { " for " + (sessionNamer?($0) ?? $0) } ?? " for an agent"
        return "\(j.proc.kind.rawValue) (\(j.proc.name), pid \(j.proc.pid)) is running\(who) without the build gate"
    }

    /// Verdict for starting heavy work now. `kind` is accepted for future per-kind rules.
    /// With `session`: a session that holds an announced slot is told about that slot, not the others.
    public func verdict(forHeavyWork kind: HeavyJobKind? = nil, session: SessionID? = nil) async -> AdmissionVerdict {
        let snap = await monitor.snapshot()
        if announcedSlot(of: session) != nil {
            reapDeadTickets()
            await refreshJobs()
            if let slot = announcedSlot(of: session) {
                if let n = nestedJob(in: slot) {
                    return AdmissionVerdict(level: .hold, reasons: [
                        "This session's heavy-job slot is busy with its own earlier job: \(describe(n)). "
                            + "This one starts when that one ends (one heavy job at a time per slot)."])
                }
                return AdmissionVerdict(level: .go, reasons: ["Runs inside this session's slot: \(describe(slot))"])
            }
        }
        return await heavyVerdict(snap, kind: kind)
    }

    private func heavyVerdict(_ snap: SystemSnapshot, kind: HeavyJobKind? = nil) async -> AdmissionVerdict {
        reapDeadTickets()
        await refreshJobs()
        sampleJobMemory()
        recordSwap(snap)
        var v = resourceVerdict(snap, heavy: true, firstJob: poolIdle)
        let busy = runningTickets.map(describe) + externalJobs.map(describeExternal) + untrackedJobs.map(describeUngated)
        // Whether a job of this kind (a standard one when unknown) could start beside the running ones.
        let d = poolDecision(kind: kind ?? .xcodebuild, command: "", announced: false, expectedMinutes: nil, hook: false, snap)
        if let block = d.block {
            v.reasons.insert(contentsOf: busy, at: 0)
            if case .full = block {} else { v.reasons.append(block.reason) }
            v.level = .hold
        } else if !busy.isEmpty {
            v.reasons.append(contentsOf: busy)
            if v.level == .go { v.level = .caution }
        }
        if !jobQueue.isEmpty {
            v.reasons.append("\(jobQueue.count) heavy job(s) already queued")
            if v.level == .go { v.level = .caution }
        }
        return v
    }

    public func verdictForNewAgent() async -> AdmissionVerdict {
        let snap = await monitor.snapshot()
        var v = resourceVerdict(snap, heavy: false)
        if let cap = policy.maxConcurrentAgents, activeAgents >= cap {
            v.reasons.append("\(activeAgents) of \(cap) allowed agents are already running")
            v.level = .hold
        }
        return v
    }

    public func currentSnapshot() async -> SystemSnapshot {
        await currentSnapshot(base: await monitor.snapshot())
    }

    /// The admission snapshot built on a sample the caller already took (the governor's stream gets one
    /// from `ResourceMonitor.updates`), so a tick samples the system once.
    public func currentSnapshot(base: SystemSnapshot) async -> SystemSnapshot {
        var snap = base
        let external = await externalDevices()
        pruneDevices(external)
        // Each device once: an emulator booted under `avd:<name>` is not listed again by its serial. A lease
        // waiting for the device Xcode boots counts but is not listed (there is no device to show yet).
        let devices = leases.filter { xcodePending[$0.id] == nil } + external.filter { leaseKey(for: $0) == nil }
        let waitingForXcode = xcodePending.keys.filter { deviceLeases[$0] != nil }.count
        await refreshJobs()
        var jobs = runningTickets.map {
            var j = HeavyJob(id: $0.id.uuidString, kind: $0.kind, command: $0.command, sessionID: $0.sessionID,
                     pid: $0.pid, phase: .running, startedAt: $0.since, expectedMinutes: $0.expectedMinutes,
                     weight: $0.nestedIn == nil ? $0.weight : nil,
                     reservedBytes: $0.nestedIn == nil && policy.heavyJobMode == .shared ? jobEstimate($0) : nil,
                     typicalSeconds: expectedSeconds($0.expectedMinutes, kind: $0.kind, command: $0.command, hook: $0.hook),
                     rodeAlong: $0.rodeAlong ? true : nil)
            j.stuckMinutes = stuckMinutes($0)
            return j
        }
        jobs += externalJobs.map {
            HeavyJob(id: "external-\($0.pid)", kind: $0.kind, command: "\($0.name) (outside JoinerCode)",
                     sessionID: nil, pid: $0.pid, phase: .running)
        }
        jobs += untrackedJobs.map {
            HeavyJob(id: "agent-\($0.proc.pid)", kind: $0.proc.kind, command: "\($0.proc.name) (no build gate)",
                     sessionID: $0.session, pid: $0.proc.pid, phase: .running)
        }
        var verdict = await heavyVerdict(snap)
        jobs += queuedJobs(snap, verdict: verdict)
        let deviceCount = devices.count + waitingForXcode
        // With a memory budget the cap is how many fit now: the booted ones plus slim simulators that would.
        var maxDevices = policy.maxBootedDevices
        if let budget = memoryBudget {
            let used = distinctBooted(external).map { footprintBytes($0, external) }
            maxDevices = budget.capacity(booted: used, floor: policy.maxBootedDevices, physical: snap.memoryTotalBytes,
                                         pressure: snap.memoryPressure)
            snap.devicesMemoryBytes = used.reduce(0, +)
            snap.deviceMemoryBudgetBytes = budget.budget(physical: snap.memoryTotalBytes, pressure: snap.memoryPressure)
        }
        snap.simslimInstalled = simslimInstalled
        if deviceCount > maxDevices {
            let unleased = external.filter { leaseKey(for: $0) == nil }.map(\.name)
            verdict.reasons.append("Devices \(deviceCount)/\(maxDevices) booted, over the limit by "
                + "\(deviceCount - maxDevices)"
                + (unleased.isEmpty ? "" : " (booted without a lease: \(unleased.joined(separator: ", ")))")
                + ". No more simulators or emulators until some are shut down")
        } else if deviceCount >= maxDevices {
            verdict.reasons.append("Devices \(deviceCount)/\(maxDevices) booted, no more simulators or emulators"
                + (memoryBudget != nil ? " (by memory: \(Self.gib(snap.devicesMemoryBytes ?? 0)) of \(Self.gib(snap.deviceMemoryBudgetBytes ?? 0)) GB in use)" : ""))
        }
        snap.devices = devices.map { d in
            var d = d
            if let f = footprints[d.id] ?? footprints[leaseKey(for: d) ?? d.id] {
                d.simMode = f.mode; d.keptCategories = f.kept
                d.memoryBytes = f.bytes; d.memoryMeasuredAt = f.at
            }
            return d
        }
        snap.maxDevices = maxDevices
        snap.heavyJobs = jobs
        snap.recentHeavyJobs = recent
        snap.verdict = verdict
        return snap
    }

    /// The line as the apps show it: each entry's weight, what it will be given, when it should start and
    /// why it waits. Start times are rounded to the minute so a snapshot doesn't change every tick.
    private func queuedJobs(_ snap: SystemSnapshot, verdict: AdmissionVerdict, now: Date = Date()) -> [HeavyJob] {
        let resources = resourceVerdict(snap, heavy: true, firstJob: poolIdle)
        let held = verdict.level == .hold && resources.level == .hold
        let resourceReason = held ? resources.reasons.first : nil
        return jobQueue.enumerated().map { i, w in
            let weight = HeavyJobPool.weight(kind: w.kind, command: w.command, announced: w.announced, given: w.weight)
            let est = estimate(beforeIndex: i, now: now)
            let start = now.addingTimeInterval(est.seconds)
            let rounded = Date(timeIntervalSince1970: (start.timeIntervalSince1970 / 60).rounded(.up) * 60)
            let reason: String
            if let slot = announcedSlot(of: w.sessionID), let block = insideBlock(slot, kind: w.kind, command: w.command) {
                reason = block.reason
            } else if announcedSlot(of: w.sessionID) != nil {
                reason = "Runs in its session's own slot once its earlier job there ends"
            } else if let r = resourceReason {
                reason = "Holding all heavy work: " + r
            } else if let block = poolDecision(w, snap).block {
                if case .full = block, i > 0 { reason = "In line behind \(i); " + block.reason.prefix(1).lowercased() + block.reason.dropFirst() }
                else { reason = block.reason }
            } else {
                reason = i == 0 ? "Starting" : "In line behind \(i) that start first"
            }
            return HeavyJob(id: w.id.uuidString, kind: w.kind, command: w.command, sessionID: w.sessionID,
                            pid: w.pid, phase: .queued, startedAt: w.queuedAt, expectedMinutes: w.expectedMinutes,
                            weight: weight, reservedBytes: policy.heavyJobMode == .shared
                                ? jobEstimate(kind: w.kind, command: w.command, hook: w.hook, announced: w.announced,
                                              session: w.sessionID, weight: weight) : nil,
                            typicalSeconds: expectedSeconds(w), estimatedStartAt: rounded,
                            estimateUnknownJobs: est.unknownJobs, waitReason: reason)
        }
    }

    // MARK: Formatting

    static func gib(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_073_741_824) }
    static func gibRound(_ bytes: UInt64) -> Int { Int((Double(bytes) / 1_073_741_824).rounded()) }
    static func gb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_000_000_000) }
    static func gbRound(_ bytes: UInt64) -> Int { Int((Double(bytes) / 1_000_000_000).rounded()) }
}
