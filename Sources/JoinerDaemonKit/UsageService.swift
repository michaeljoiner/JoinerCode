import Foundation
import Darwin
import Synchronization
import JoinerProtocol

// Owns the usage ledger on its own utility queue, so reading transcripts never blocks the daemon's
// queue. Claude transcript reads are driven by hooks (turn Stop, subagent stop, compaction, session
// end) and by the process exiting; Codex rollout reads by a Codex session leaving "working" and by its
// process exiting; chat drivers of the other harnesses report their usage as it comes. Nothing polls. On start the saved file is loaded and every known transcript is
// caught up from its saved offset in the background, at most `slice` bytes per work item, so a report
// or a live read waits at most for one slice. Stop is prompt: reads end between 1 MB pieces at the last
// complete line, the rest of the catch-up is dropped and nothing new is scheduled. Saves go through `StateFileWriter.durableReplace` to
// `usage.json` beside state.json, at most once per `saveDelay`.

final class UsageService: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "joinerd.usage", qos: .utility)
    private let log: @Sendable (String) -> Void
    private let saveDelay: TimeInterval
    /// Set by `saveNow` (daemon stop). Read between pieces of a transcript read, from the usage queue.
    private let stopped = Mutex(false)
    private var isStopped: Bool { stopped.withLock { $0 } }
    /// Bytes one work item reads at most before it yields the queue.
    static let slice: UInt64 = 32 << 20

    // Confined to `queue`.
    private var dirty = false
    private var catchUpRunning = false
    /// The catch-up in progress, for the line logged when it ends.
    private var catchUpStats: (started: Date, files: Int, requests: Int)?
    private var ledger = UsageLedger()
    private var loaded = false
    private var saveWork: DispatchWorkItem?
    private var lastPrune = Date.distantPast
    /// Files left to catch up, one per work item.
    private var catchUp: [(path: String, session: SessionID, subagent: Bool)] = []

    init(url: URL, saveDelay: TimeInterval = 30, log: @escaping @Sendable (String) -> Void) {
        self.url = url; self.saveDelay = saveDelay; self.log = log
    }

    // MARK: Lifecycle

    /// Loads `usage.json`, records `known` sessions (Claude sessions in the daemon's state, with their
    /// transcript when known) and catches every tracked file up in the background.
    func start(known: [SessionID: (info: UsageSessionInfo, locator: UsageLocator?)], now: Date = Date()) {
        queue.async { [self] in
            guard !isStopped else { return }
            loadIfNeeded()
            prune(now: now)
            for (sid, k) in known { merge(sid, k.info, path: nil, locator: k.locator) }
            for (sid, info) in ledger.sessions.sorted(by: { $0.key < $1.key }) where Self.readsFiles(info.harness) {
                for f in info.files where !catchUp.contains(where: { $0.path == f }) { catchUp.append((f, sid, false)) }
            }
            log("usage: catching up \(catchUp.count) transcripts")
            catchUpStats = (Date(), 0, 0)
            nextCatchUp()
        }
    }

    /// Runs the catch-up list one slice per work item, so reports and live reads get the queue in between.
    private func nextCatchUp() {
        guard !catchUp.isEmpty, !isStopped else { catchUpRunning = false; catchUpFinished(); return }
        catchUpRunning = true
        queue.async(qos: .background) { [self] in
            guard !catchUp.isEmpty, !isStopped else { catchUpRunning = false; return }
            let item = catchUp.removeFirst()
            let r = readSlice(item.path, session: item.session, subagent: item.subagent)
            catchUpStats?.requests += r.requests
            if !r.more { catchUpStats?.files += 1 }
            if r.more {
                if !isStopped { catchUp.insert(item, at: 0) }
            } else if !item.subagent, format(item.path, session: item.session) == .claude {
                for f in UsageTranscript.subagentFiles(of: item.path) { catchUp.insert((f, item.session, true), at: 0) }
            }
            nextCatchUp()
        }
    }

    private func catchUpFinished() {
        guard let s = catchUpStats else { return }
        catchUpStats = nil
        let secs = String(format: "%.1f", Date().timeIntervalSince(s.started))
        log("usage: catch-up \(isStopped ? "stopped" : "finished"): \(s.files) files read, \(s.requests) requests counted, \(secs) s")
    }

    /// Harnesses whose own files the ledger reads.
    static func readsFiles(_ harness: HarnessID) -> Bool { harness == "claude" || harness == "codex" }

    /// How to read a session's file: a Codex session's files are rollouts, every other a Claude transcript.
    private func format(_ path: String, session: SessionID) -> UsageTranscript.Format? {
        guard ledger.sessions[session]?.harness == "codex" else { return .claude }
        return UsageTranscript.codexThread(ofRollout: path).map { .codexRollout(thread: $0) }
    }

    private func readSlice(_ path: String, session: SessionID, subagent: Bool, now: Date = Date()) -> UsageTranscript.ReadResult {
        guard let format = format(path, session: session) else { return UsageTranscript.ReadResult() }
        let r = UsageTranscript.read(path, session: session, subagent: subagent, into: &ledger, format: format, now: now,
                                     maxBytes: Self.slice, shouldStop: { self.isStopped })
        if r.changed { scheduleSave() }
        return r
    }

    /// A live read that hit the slice limit: finish the file in the background like the catch-up.
    private func continueLater(_ path: String, session: SessionID, subagent: Bool) {
        guard !isStopped else { return }
        if !catchUp.contains(where: { $0.path == path }) { catchUp.insert((path, session, subagent), at: 0) }
        if !catchUpRunning { nextCatchUp() }
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            if !StateFile.isMissing(error) { log("usage: can't read \(url.lastPathComponent): \(error)") }
            return
        }
        do {
            ledger = try JoinerWire.decoder.decode(UsageLedgerFile.self, from: data).ledger
        } catch {
            // The ledger only holds what the transcripts say, so starting over loses nothing that can't be read again.
            let bad = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".bad-\(Int(Date().timeIntervalSince1970))")
            let moved = rename(url.path, bad.path) == 0
            log("usage: \(url.lastPathComponent) doesn't decode (\(error)); \(moved ? "moved it to \(bad.lastPathComponent) and " : "")starting over")
        }
    }

    // MARK: Updates

    /// Records the session and its transcript. Without a path, the locator finds it (off the daemon
    /// queue: it may list the config dir's project folders) unless the ledger already has that file.
    private func merge(_ sid: SessionID, _ info: UsageSessionInfo, path: String?, locator: UsageLocator? = nil) {
        var merged = info
        merged.files = ledger.sessions[sid]?.files ?? []
        var path = path
        if path == nil, let loc = locator, !merged.files.contains(where: { loc.matches($0) }) {
            path = loc.resolve()
        }
        if let path, !merged.files.contains(path) { merged.files.append(path) }
        ledger.sessions[sid] = merged
    }

    /// A hook said the session has new transcript lines: read its files.
    func note(session sid: SessionID, info: UsageSessionInfo, path: String?, locator: UsageLocator? = nil, now: Date = Date()) {
        queue.async { [self] in
            guard !isStopped else { return }
            loadIfNeeded()
            merge(sid, info, path: path, locator: locator)
            scanNow(sid, now: now)
        }
    }

    /// Reads whatever is new in the session's main and subagent transcripts.
    func scan(session sid: SessionID, now: Date = Date()) {
        queue.async { [self] in
            guard !isStopped else { return }
            loadIfNeeded()
            scanNow(sid, now: now)
        }
    }

    private func scanNow(_ sid: SessionID, now: Date) {
        guard let info = ledger.sessions[sid] else { return }
        for f in info.files {
            if readSlice(f, session: sid, subagent: false, now: now).more { continueLater(f, session: sid, subagent: false); continue }
            guard format(f, session: sid) == .claude else { continue }
            for sub in UsageTranscript.subagentFiles(of: f) where readSlice(sub, session: sid, subagent: true, now: now).more {
                continueLater(sub, session: sid, subagent: true)
            }
        }
        if now.timeIntervalSince(lastPrune) > 3600 { prune(now: now); scheduleSave() }
    }

    /// A chat driver of a non-Claude harness reported usage (`UsageLedger.addReported`).
    func reported(_ amount: UsageReportedAmount, session sid: SessionID, info: UsageSessionInfo, thread: String?,
                  model: String, context: Int?, at: Date = Date()) {
        queue.async { [self] in
            guard !isStopped else { return }
            loadIfNeeded()
            if ledger.addReported(amount, session: sid, info: info, thread: thread, model: model, context: context, at: at, now: at) {
                scheduleSave()
            }
        }
    }

    func limitChanged(session sid: SessionID, info: UsageSessionInfo, limited: Bool, now: Date = Date()) {
        queue.async { [self] in
            guard !isStopped else { return }
            loadIfNeeded()
            if limited, ledger.sessions[sid] == nil { merge(sid, info, path: nil) }
            if ledger.limitChanged(session: sid, limited: limited, now: now) { scheduleSave() }
        }
    }

    private func prune(now: Date) {
        ledger.prune(now: now)
        lastPrune = now
    }

    // MARK: Reports

    func report(_ req: UsageReportRequest, projectNames: [ProjectID: String], sessionTitles: [SessionID: String],
                now: Date = Date(), completion: @escaping @Sendable (UsageReport) -> Void) {
        queue.async { [self] in
            loadIfNeeded()
            var r = ledger.report(req, projectNames: projectNames, sessionTitles: sessionTitles, now: now)
            // Answer from what has been read so far rather than wait for the catch-up.
            if !catchUp.isEmpty { r.note = Self.catchingUpNote }
            completion(r)
        }
    }

    static let catchingUpNote = "Still reading older transcripts, so these totals may grow."

    // MARK: Saving

    private func scheduleSave() {
        dirty = true
        guard saveWork == nil, !isStopped else { return }
        let work = DispatchWorkItem { [self] in saveWork = nil; write() }
        saveWork = work
        queue.asyncAfter(deadline: .now() + saveDelay, execute: work)
    }

    /// Daemon stop: ends any read in progress at its last complete line (between 1 MB pieces), drops
    /// the rest of the catch-up, writes what changed and returns once it is on disk. Nothing new is
    /// scheduled afterwards.
    func saveNow() {
        stopped.withLock { $0 = true }
        queue.sync {
            catchUp.removeAll()
            saveWork?.cancel(); saveWork = nil
            if dirty { write() }
        }
    }

    private func write() {
        dirty = false
        do {
            let data = try JoinerWire.encoder.encode(UsageLedgerFile(ledger))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try StateFileWriter.durableReplace(url, with: data, backup: nil)
        } catch {
            log("usage: save failed: \(error)")
        }
    }

    /// Waits for queued work (tests).
    func drain() { queue.sync {} }
    /// The catch-up still has files to read (tests).
    var isCatchingUp: Bool { queue.sync { catchUpRunning || !catchUp.isEmpty } }
    /// Runs `body` on the usage queue (tests).
    func onQueue<T>(_ body: (inout UsageLedger) -> T) -> T { queue.sync { body(&ledger) } }
    /// The ledger as it is now (tests).
    func snapshot() -> UsageLedger { queue.sync { ledger } }
}

/// Finds a Claude transcript (or, with `codex`, a Codex rollout) by conversation id. Resolved on the usage queue.
struct UsageLocator: Sendable, Equatable {
    /// Claude's config dir, or Codex's home (nil: `~/.codex`).
    var configDir: String?
    var cwd: String
    var conversationID: String
    var codex = false

    func resolve() -> String? {
        if codex { return Daemon.codexRolloutPath(home: configDir, conversationID: conversationID) }
        guard let p = Daemon.claudeTranscriptPath(configDir: configDir, cwd: cwd, conversationID: conversationID),
              FileManager.default.fileExists(atPath: p) else { return nil }
        return p
    }

    /// `path` is this conversation's file.
    func matches(_ path: String) -> Bool {
        codex ? path.lowercased().hasSuffix("-" + conversationID.lowercased() + ".jsonl")
              : path.hasSuffix("/" + conversationID + ".jsonl")
    }
}

// MARK: Daemon glue

extension Daemon {
    /// Hooks after which a Claude transcript has new requests to read.
    static let usageEvents: Set<String> = ["Stop", "StopFailure", "SessionEnd", "SubagentStop", "PreCompact"]

    static func usageFileURL(stateURL: URL) -> URL { stateURL.deletingLastPathComponent().appending(path: "usage.json") }

    func usageInfo(_ s: Session) -> UsageSessionInfo {
        UsageSessionInfo(title: s.title, project: s.projectID,
                         role: s.role == .coordinator ? UsageRole.coordinator : UsageRole.worker,
                         harness: s.harnessID, updatedAt: Date())
    }

    /// Daemon start: hand the ledger the Claude sessions it knows, for a background catch-up.
    func startUsage() {
        var known: [SessionID: (info: UsageSessionInfo, locator: UsageLocator?)] = [:]
        let cutoff = Date().addingTimeInterval(-UsageLedger.retention)
        for s in sessions.values where UsageService.readsFiles(s.harnessID) && s.updatedAt >= cutoff {
            known[s.id] = (usageInfo(s), usageLocator(s))
        }
        usage.start(known: known)
    }

    func usageHook(event: String, payload: Data, sessionID sid: SessionID) {
        guard Self.usageEvents.contains(event), let s = sessions[sid], s.harnessID == "claude" else { return }
        let hookPath = (HookJSON.object(payload)?["transcript_path"] as? String)
            .flatMap { Self.usageMainTranscript($0, configDir: claudeConfigDir(s)) }
        usage.note(session: sid, info: usageInfo(s), path: hookPath, locator: hookPath == nil ? usageLocator(s) : nil)
    }

    /// The process ended: read the last lines it wrote.
    func usageSessionEnded(_ s: Session) {
        guard UsageService.readsFiles(s.harnessID) else { return }
        usage.note(session: s.id, info: usageInfo(s), path: nil, locator: usageLocator(s))
    }

    /// A session was committed. A Codex session that stops working has finished a turn: read its rollout.
    /// Codex has no hooks, so this is what a terminal Codex session's usage waits for.
    func usageSessionCommitted(old: Session?, new s: Session) {
        guard s.harnessID == "codex", old?.state == .working, s.state != .working, s.state != .exited else { return }
        guard let loc = usageLocator(s) else { return }
        usage.note(session: s.id, info: usageInfo(s), path: nil, locator: loc)
    }

    /// Usage a chat driver reported. Claude's is never taken here: its transcript counts it.
    func usageDriverReported(_ sid: SessionID, _ r: DriverLedgerUsage, model: String?, context: Int?) {
        guard let s = sessions[sid], s.harnessID != "claude" else { return }
        let m = [r.model, model, s.metrics?.model, s.model].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        usage.reported(r.amount, session: sid, info: usageInfo(s), thread: status.conversationIDs[sid], model: m,
                       context: r.context ?? context)
    }

    func usageStateChanged(_ sid: SessionID, from old: SessionState, to new: SessionState) {
        // Working again also ends a stop whose way out didn't pass through here (a state set elsewhere).
        guard old != new, old == .rateLimited || new == .rateLimited || new == .working, let s = sessions[sid] else { return }
        usage.limitChanged(session: sid, info: usageInfo(s), limited: new == .rateLimited)
    }

    /// How to find the session's current transcript from its conversation id (nil when none is known yet).
    func usageLocator(_ s: Session) -> UsageLocator? {
        guard let cid = status.conversationIDs[s.id] else { return nil }
        if s.harnessID == "codex" {
            let home = s.accountID.flatMap { accounts[$0]?.configDir } ?? readable.defaultCodexHome
            return UsageLocator(configDir: home, cwd: s.cwd, conversationID: cid, codex: true)
        }
        return UsageLocator(configDir: claudeConfigDir(s), cwd: s.cwd, conversationID: cid)
    }

    /// `path` if it is a transcript under `<configDir>/projects/`, mapped from a subagent's to its parent's.
    static func usageMainTranscript(_ path: String, configDir: String) -> String? {
        var p = NSString(string: path).standardizingPath
        guard p.hasSuffix(".jsonl"), !p.contains("/../") else { return nil }
        if let r = p.range(of: "/subagents/") { p = String(p[..<r.lowerBound]) + ".jsonl" }
        let base = NSString(string: NSString(string: configDir).expandingTildeInPath).standardizingPath + "/projects/"
        if p.hasPrefix(base) { return p }
        // The config dir may be reached through a symlink on one side.
        let realBase = URL(fileURLWithPath: base).resolvingSymlinksInPath().path + "/"
        let realP = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        return realP.hasPrefix(realBase) ? p : nil
    }

    func handleUsageReport(_ c: Connection, _ rid: String, _ req: UsageReportRequest) {
        guard req.to > req.from else { reply(c, rid, false, "empty range"); return }
        var names: [ProjectID: String] = [:]
        for p in projects.values { names[p.id] = p.name }
        var titles: [SessionID: String] = [:]
        for s in sessions.values { titles[s.id] = s.title }
        usage.report(req, projectNames: names, sessionTitles: titles) { [self] report in
            let json = (try? JoinerWire.encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) }
            queue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
        }
    }
}
