import Foundation
import Darwin
import JoinerProtocol

// Subagents a session's harness spawns on its own. They have no PTY, so the daemon follows them
// through the harness's files: Claude Code writes one transcript per subagent at
// `<projects>/<cwd>/<conversation id>/subagents/agent-<id>.jsonl` plus `agent-<id>.meta.json`
// (agentType, description, toolUseId, spawnDepth).
//
// Event driven: hooks (Task/Agent tool use, SubagentStart/Stop, Stop) trigger a rescan, a vnode
// watch on the subagents folder catches nested ones, and each running subagent's transcript is
// tailed by a `ReadableSource`. Nothing runs while no subagent is running.

/// Per-session subagent state. Queue-confined (the daemon queue).
final class SubagentTracker {
    static let maxKept = 30

    struct Entry {
        var info: Subagent
        var path: String
        var source: ReadableSource?
        /// Set by SubagentStop for this agent.
        var stopped = false
        /// Tool call ids seen (event-stream harnesses report each call several times).
        var seenCalls: Set<String> = []
        /// The meta file's modification date when it was last read (it is re-read only when it changes).
        var metaModified: Date?
        var metaFinished = false
    }

    let sessionID: SessionID
    let conversationID: String
    let directory: String
    var entries: [String: Entry] = [:]
    var dirSource: DispatchSourceFileSystemObject?
    var settleWork: DispatchWorkItem?
    /// Event-stream harnesses: coalesced transcript-changed broadcasts.
    var pendingTurns: Set<String> = []
    var turnsWork: DispatchWorkItem?
    var lastBroadcast: [Subagent] = []
    /// Coalesced state refresh (`scheduleSubagentStates`).
    var statesWork: DispatchWorkItem?
    /// Ids dropped by the `maxKept` trim, so a rescan doesn't add them back.
    var trimmed: Set<String> = []

    init(sessionID: SessionID, conversationID: String, directory: String) {
        self.sessionID = sessionID; self.conversationID = conversationID; self.directory = directory
    }

    var list: [Subagent] {
        entries.values.map(\.info).sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }

    var anyRunning: Bool { entries.values.contains { $0.info.isRunning } }

    func stop() {
        dirSource?.cancel(); dirSource = nil
        settleWork?.cancel(); settleWork = nil
        turnsWork?.cancel(); turnsWork = nil
        statesWork?.cancel(); statesWork = nil
        for e in entries.values { e.source?.stop() }
    }
}

final class SubagentHub {
    var trackers: [SessionID: SubagentTracker] = [:]
}

extension Daemon {
    /// Claude Code tools that start a subagent.
    static let subagentTools: Set<String> = ["Task", "Agent"]

    /// Called after every hook. Cheap unless the event concerns subagents.
    func subagentHook(event: String, payload: Data, sessionID sid: SessionID) {
        guard let s = sessions[sid], s.harnessID == "claude" else { return }
        switch event {
        case "SubagentStart":
            rescanSubagents(sid)
        case "SubagentStop":
            let json = HookJSON.object(payload) ?? [:]
            rescanSubagents(sid)
            if let aid = json["agent_id"] as? String, let t = subagents.trackers[sid], t.entries[aid] != nil {
                t.entries[aid]?.stopped = true
                scheduleSubagentStates(sid)
            }
        case "PreToolUse", "PostToolUse", "PostToolUseFailure":
            let json = HookJSON.object(payload) ?? [:]
            if let tool = json["tool_name"] as? String, Self.subagentTools.contains(tool) {
                rescanSubagents(sid)
            } else if subagents.trackers[sid]?.anyRunning == true {
                // Refreshes states only, at most once per 250 ms (a subagent's own tool calls fire hooks too).
                scheduleSubagentStates(sid)
            }
        case "Stop", "StopFailure", "SessionEnd":
            if subagents.trackers[sid] != nil { rescanSubagents(sid) }
        default:
            break
        }
    }

    /// The parent session changed state (exited, interrupted): settle its running subagents.
    func subagentParentChanged(_ sid: SessionID) {
        guard subagents.trackers[sid]?.anyRunning == true else { return }
        scheduleSubagentStates(sid)
    }

    /// One trailing state refresh per session 250 ms after the first request; requests in between
    /// ride along. Event driven: nothing is scheduled unless something asked.
    func scheduleSubagentStates(_ sid: SessionID) {
        guard let t = subagents.trackers[sid], t.statesWork == nil else { return }
        let w = DispatchWorkItem { [weak self, weak t] in
            t?.statesWork = nil
            self?.updateSubagentStates(sid)
        }
        t.statesWork = w
        queue.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    func subagentSessionRemoved(_ sid: SessionID) {
        subagents.trackers.removeValue(forKey: sid)?.stop()
        for key in readable.subagentSources.keys where key.hasPrefix(sid + "/") {
            readable.subagentSources.removeValue(forKey: key)?.stop()
        }
    }

    // MARK: Scanning

    private func subagentTracker(_ sid: SessionID) -> SubagentTracker? {
        guard let s = sessions[sid], s.harnessID == "claude", let cid = status.conversationIDs[sid] else { return nil }
        if let t = subagents.trackers[sid], t.conversationID == cid { return t }
        subagents.trackers.removeValue(forKey: sid)?.stop()
        let configDir = s.accountID.flatMap { accounts[$0]?.configDir }
        guard let parent = Self.claudeTranscriptPath(configDir: configDir, cwd: s.cwd, conversationID: cid,
                                                    defaultConfigDir: readable.defaultConfigDir) else { return nil }
        let dir = (parent as NSString).deletingPathExtension + "/subagents"
        let t = SubagentTracker(sessionID: sid, conversationID: cid, directory: dir)
        subagents.trackers[sid] = t
        return t
    }

    func rescanSubagents(_ sid: SessionID) {
        guard let t = subagentTracker(sid) else { return }
        let fm = FileManager.default
        // Nested subagents sit flat in the same folder; Workflow agents in workflows/<run>/.
        var folders = [t.directory]
        let wf = t.directory + "/workflows"
        for run in (try? fm.contentsOfDirectory(atPath: wf)) ?? [] { folders.append(wf + "/" + run) }
        for folder in folders {
            for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix("agent-") && name.hasSuffix(".jsonl") {
                let id = String(name.dropFirst("agent-".count).dropLast(".jsonl".count))
                guard t.entries[id] == nil, !id.isEmpty, !t.trimmed.contains(id) else { continue }
                let path = folder + "/" + name
                var meta = Self.readSubagentMeta(Self.metaPath(path))
                let started = ((try? fm.attributesOfItem(atPath: path))?[.creationDate] as? Date) ?? Date()
                // Left over from an earlier run that was killed before it could mark the subagent finished.
                if !meta.finished, let m = Self.modified(path), Date().timeIntervalSince(m) > 600 { meta.finished = true }
                let info = Subagent(id: id, sessionID: sid, title: meta.description ?? "Subagent", kind: meta.agentType,
                                    state: meta.finished ? .done : .running, startedAt: started,
                                    endedAt: meta.finished ? Self.modified(path) : nil,
                                    depth: max(1, meta.depth ?? 1), parentID: meta.parentID)
                t.entries[id] = SubagentTracker.Entry(info: info, path: path)
                // Finished ones are read on demand; only running ones are tailed.
                if !meta.finished { attachSubagentSource(t, id) }
            }
        }
        // A subagent marked done whose transcript grew afterwards, and that Claude hasn't marked
        // finished, is running again: the parent sent it more work (after a resume it continues the
        // same subagents rather than starting new ones).
        let now = Date()
        for (id, e) in t.entries where !e.info.isRunning && !e.path.isEmpty {
            guard let ended = e.info.endedAt, let m = Self.modified(e.path), m.timeIntervalSince(ended) > 5,
                  now.timeIntervalSince(m) < 600, !Self.readSubagentMeta(Self.metaPath(e.path)).finished else { continue }
            t.entries[id]?.info.state = .running
            t.entries[id]?.info.endedAt = nil
            t.entries[id]?.stopped = false
            attachSubagentSource(t, id)
            log("subagent \(id) of \(sid.prefix(8)) is running again")
        }
        // Oldest finished ones go first once the list is long.
        if t.entries.count > SubagentTracker.maxKept {
            let finished = t.entries.values.filter { !$0.info.isRunning }.sorted { $0.info.startedAt < $1.info.startedAt }
            for e in finished.prefix(t.entries.count - SubagentTracker.maxKept) {
                e.source?.stop()
                t.entries[e.info.id] = nil
                t.trimmed.insert(e.info.id)
            }
        }
        watchSubagentDirectory(t)
        scheduleSubagentStates(sid)
    }

    struct SubagentMeta {
        var agentType: String?
        var description: String?
        var depth: Int?
        var parentID: String?
        /// Written as true by Claude Code when the subagent completes (absent while it runs).
        var finished = false
    }

    static func metaPath(_ jsonl: String) -> String { (jsonl as NSString).deletingPathExtension + ".meta.json" }

    static func readSubagentMeta(_ path: String) -> SubagentMeta {
        guard let data = FileManager.default.contents(atPath: path),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return SubagentMeta() }
        let desc = (json["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SubagentMeta(agentType: json["agentType"] as? String,
                            description: desc?.isEmpty == false ? desc : nil,
                            depth: json["spawnDepth"] as? Int,
                            parentID: json["parentAgentId"] as? String,
                            finished: json["finished"] as? Bool == true)
    }

    /// Tails one subagent transcript while it runs (and while a client is looking at it).
    private func attachSubagentSource(_ t: SubagentTracker, _ id: String) {
        guard let e = t.entries[id], e.source == nil else { return }
        let sid = t.sessionID
        let src = ReadableSource(sessionID: sid, conversationID: id, path: e.path, queue: queue,
                                 parser: ClaudeTurnParser(sidechain: true)) { [weak self] _ in
            self?.subagentTranscriptChanged(sid, id)
        }
        t.entries[id]?.source = src
        readable.subagentSources[sid + "/" + id] = src
        src.renewLease()
        src.refresh()
    }

    private func subagentTranscriptChanged(_ sid: SessionID, _ id: String) {
        broadcast(.subagentTurnsChanged(sessionID: sid, subagentID: id))
        guard let t = subagents.trackers[sid], t.entries[id]?.info.isRunning == true else { return }
        t.entries[id]?.source?.renewLease()
        scheduleSubagentStates(sid)
    }

    private func watchSubagentDirectory(_ t: SubagentTracker) {
        guard t.dirSource == nil, t.anyRunning || sessions[t.sessionID]?.state == .working else { return }
        let fd = open(t.directory, O_EVTONLY)
        guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: queue)
        let sid = t.sessionID
        s.setEventHandler { [weak self] in self?.rescanSubagents(sid) }
        s.setCancelHandler { close(fd) }
        t.dirSource = s
        s.resume()
    }

    /// Recomputes each subagent's state, activity and tool count; broadcasts when the list changed.
    func updateSubagentStates(_ sid: SessionID) {
        guard let t = subagents.trackers[sid] else { return }
        t.statesWork?.cancel(); t.statesWork = nil
        let parent = sessions[sid]
        let parentGone = parent == nil || parent?.state == .exited || parent?.state == .error
        let now = Date()
        var needSettle = false
        for (id, e) in t.entries {
            var info = e.info
            if let src = e.source {
                src.refresh()
                let p = src.parser
                info.toolCount = p.toolCount
                info.activity = p.lastToolLine
                if info.title == "Subagent", let first = p.firstOwnerText {
                    info.title = String(first.split(whereSeparator: \.isNewline).first ?? "").prefix(80).description
                }
            }
            if info.isRunning, e.path.isEmpty {
                // Event-stream harnesses report their own finish; only a gone parent settles them here.
                if parentGone { info.state = .failed }
            } else if info.isRunning {
                // The meta file's `finished` flag is the source of truth. Background subagents keep
                // running after the parent's turn ends, so the parent stopping says nothing.
                // Read the meta file only when it changed since the last read.
                let metaPath = Self.metaPath(e.path)
                let mm = Self.modified(metaPath)
                if mm == nil || mm != e.metaModified {
                    t.entries[id]?.metaModified = mm
                    t.entries[id]?.metaFinished = Self.readSubagentMeta(metaPath).finished
                }
                let metaFinished = t.entries[id]?.metaFinished ?? false
                if metaFinished || e.stopped {
                    info.state = .done
                } else if parentGone {
                    info.state = e.source?.parser.endsWithAnswer == true ? .done : .failed
                } else if e.source?.parser.endsWithAnswer == true {
                    // SubagentStop or the meta rewrite should follow; check again shortly in case neither does.
                    let quiet = now.timeIntervalSince(Self.modified(e.path) ?? now)
                    if quiet >= 60 { info.state = .done } else { needSettle = true }
                }
            }
            if !info.isRunning, info.endedAt == nil {
                info.endedAt = Self.modified(e.path) ?? now
                e.source?.stop()
                t.entries[id]?.source = nil
                readable.subagentSources[sid + "/" + id] = nil
            }
            t.entries[id]?.info = info
        }
        if !t.anyRunning, parent?.state != .working { t.dirSource?.cancel(); t.dirSource = nil }
        // Finished transcripts nobody has looked at for a while.
        for (key, src) in readable.subagentSources where key.hasPrefix(sid + "/") && !src.leaseActive {
            let id = String(key.dropFirst(sid.count + 1))
            if t.entries[id]?.info.isRunning != true { src.stop(); readable.subagentSources[key] = nil }
        }
        t.settleWork?.cancel(); t.settleWork = nil
        if needSettle {
            let w = DispatchWorkItem { [weak self] in self?.updateSubagentStates(sid) }
            t.settleWork = w
            queue.asyncAfter(deadline: .now() + 15, execute: w)
        }
        let list = t.list
        if list != t.lastBroadcast {
            t.lastBroadcast = list
            broadcast(.subagents(sessionID: sid, list))
        }
    }

    /// Whether a subagent of this session is still running. Queue-confined.
    func hasRunningSubagents(_ sid: SessionID) -> Bool {
        subagents.trackers[sid]?.entries.values.contains { $0.info.isRunning } ?? false
    }

    /// Running subagents per agent ("kernel (atlas)", 3), for system_status.
    public func runningSubagents() -> [(String, Int)] {
        queue.sync {
            subagents.trackers.compactMap { sid, t in
                let n = t.entries.values.filter { $0.info.isRunning }.count
                guard n > 0 else { return nil }
                let title = sessions[sid].map { s in s.title + (projects[s.projectID].map { " (\($0.name))" } ?? "") } ?? sid
                return (title, n)
            }.sorted { $0.1 > $1.1 }
        }
    }

    static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    var allSubagents: [SessionID: [Subagent]] {
        var out: [SessionID: [Subagent]] = [:]
        for (sid, t) in subagents.trackers where !t.entries.isEmpty { out[sid] = t.list }
        return out
    }

    // MARK: Event-stream harnesses (OpenCode)

    func applySubagentSignals(_ signals: [SubagentSignal], to sid: SessionID) {
        guard sessions[sid] != nil else { return }
        let t: SubagentTracker
        if let existing = subagents.trackers[sid] { t = existing } else {
            t = SubagentTracker(sessionID: sid, conversationID: "", directory: "")
            subagents.trackers[sid] = t
        }
        var listChanged = false
        for sig in signals {
            switch sig {
            case .started(let id, let title, let kind, let parentID, let at):
                guard t.entries[id] == nil else { continue }
                let depth = parentID.flatMap { t.entries[$0]?.info.depth }.map { $0 + 1 } ?? 1
                // OpenCode serves child transcripts over its API; Antigravity stores them as protobuf.
                let readable = sessions[sid]?.harnessID.hasPrefix("opencode") == true
                t.entries[id] = SubagentTracker.Entry(
                    info: Subagent(id: id, sessionID: sid, title: title, kind: kind, startedAt: at, depth: depth,
                                   parentID: parentID, hasTranscript: readable),
                    path: "")
                listChanged = true
            case .activity(let id, let line, let callID):
                guard var e = t.entries[id] else { continue }
                if let callID, e.seenCalls.insert(callID).inserted { e.info.toolCount += 1 }
                if e.info.activity != line { e.info.activity = line }
                t.entries[id] = e
                listChanged = true
            case .finished(let id, let failed):
                guard var e = t.entries[id], e.info.isRunning else { continue }
                e.info.state = failed ? .failed : .done
                e.info.endedAt = Date()
                t.entries[id] = e
                listChanged = true
            case .turnsChanged(let id):
                t.pendingTurns.insert(id)
            }
        }
        if t.entries.count > SubagentTracker.maxKept {
            let finished = t.entries.values.filter { !$0.info.isRunning }.sorted { $0.info.startedAt < $1.info.startedAt }
            for e in finished.prefix(t.entries.count - SubagentTracker.maxKept) {
                t.entries[e.info.id] = nil
                t.trimmed.insert(e.info.id)
            }
        }
        if !t.pendingTurns.isEmpty, t.turnsWork == nil {
            let w = DispatchWorkItem { [weak self, weak t] in
                guard let self, let t else { return }
                t.turnsWork = nil
                for id in t.pendingTurns { self.broadcast(.subagentTurnsChanged(sessionID: sid, subagentID: id)) }
                t.pendingTurns.removeAll()
            }
            t.turnsWork = w
            queue.asyncAfter(deadline: .now() + 0.3, execute: w)
        }
        if listChanged {
            let list = t.list
            if list != t.lastBroadcast { t.lastBroadcast = list; broadcast(.subagents(sessionID: sid, list)) }
        }
    }

    // MARK: Command

    func handleSubagentTurns(_ c: Connection, _ rid: String, _ sid: SessionID, subagentID: String, after: String?) {
        func respond(_ page: ReadableTurnsPage) {
            let json = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
            reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json)
        }
        if let s = sessions[sid], s.harnessID != "claude" {
            guard subagents.trackers[sid]?.entries[subagentID] != nil else {
                respond(.unavailable("This subagent is no longer listed.")); return
            }
            let launcher = launcher
            Task { [self] in
                let turns = try? await launcher.subagentTurns(session: s, subagentID: subagentID)
                let page = turns.map { ReadableServedTurns(turns: $0).page(after: after) }
                    ?? .unavailable("This agent doesn't share its subagents' conversations.")
                let json = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
                queue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
            }
            return
        }
        if subagents.trackers[sid] == nil { rescanSubagents(sid) }
        guard let t = subagents.trackers[sid], let e = t.entries[subagentID] else {
            respond(.unavailable("This subagent is no longer listed.")); return
        }
        let key = sid + "/" + subagentID
        let src: ReadableSource
        if let existing = readable.subagentSources[key] {
            src = existing
        } else {
            // Finished: read it once more, and keep it fresh while someone is looking.
            src = ReadableSource(sessionID: sid, conversationID: subagentID, path: e.path, queue: queue,
                                 parser: ClaudeTurnParser(sidechain: true)) { [weak self] _ in
                self?.broadcast(.subagentTurnsChanged(sessionID: sid, subagentID: subagentID))
            }
            readable.subagentSources[key] = src
        }
        guard src.fileExists else { respond(.unavailable("This subagent's transcript is gone.")); return }
        src.renewLease()
        src.refresh()
        if let before = ReadableCursor.beforeID(after) {
            respond(src.earlier(before: before, limit: ReadableCursor.earlierLimit)); return
        }
        respond(src.parser.page(after: after))
    }
}
