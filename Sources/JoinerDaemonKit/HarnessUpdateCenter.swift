import Foundation
import JoinerProtocol

// Harness update center. `.updateHarness` and the per-harness auto-update setting both end up in
// `requestHarnessUpdate`: it updates right away when no agent of that harness is working, otherwise it
// queues the update and `runQueuedHarnessUpdates` (called from `commit` whenever a session changes)
// starts it once they have all finished. After an update the agents still on the old version go
// through the existing `updateWaiting` / `restartPending` flow: idle ones restart now, working ones
// when they next go idle. Nothing here polls; every step is driven by a command, a session change or a
// finished version check.

struct HarnessUpdateTracker {
    struct Failure { var version: String?; var note: String }
    /// Waiting for working agents, with the note shown to the user.
    var queued: [HarnessID: String] = [:]
    var running: Set<HarnessID> = []
    var failed: [HarnessID: Failure] = [:]
    /// An automatic update that found the CLI already updating itself waits until then (not a failure).
    var busyRetryAt: [HarnessID: Date] = [:]
    var busyRetries: [HarnessID: Int] = [:]
}

extension Daemon {
    /// States in which replacing the binary would hurt: the agent is mid-turn or waiting on the user.
    static func isBusyForUpdate(_ s: SessionState) -> Bool {
        switch s {
        case .starting, .working, .needsInput, .waitingForResources: return true
        default: return false
        }
    }

    /// Agents of the harness an update would hurt: terminal ones by their state, chat ones (driven by the
    /// daemon, not in `live`) by their state or a turn still running.
    func workingSessionCount(_ harnessID: HarnessID) -> Int {
        let terminal = live.values.filter { l in
            !l.exited && sessions[l.id].map { $0.harnessID == harnessID && Self.isBusyForUpdate($0.state) } ?? false
        }.count
        let driven = chat.sessions.filter { id, st in
            sessions[id].map { $0.harnessID == harnessID && Self.chatIsBusy(st, $0) } ?? false
        }.count
        return terminal + driven
    }

    private func waitNote(_ n: Int) -> String {
        "Waiting for \(n) working agent\(n == 1 ? "" : "s") to finish."
    }

    /// Puts update state onto the infos clients see.
    func decorateHarnessInfos(_ infos: [HarnessInfo]) -> [HarnessInfo] {
        let t = status.harnessUpdates
        return infos.map { i in
            var i = i
            i.updateState = nil; i.updateNote = nil
            // Chat-first (DaemonFeature.chatFirst): what can run as a chat, and where a new agent starts.
            let driver = config.terminalFirst ? nil : ChatDriverKind.forHarness(i.id)
            i.chatDriver = driver?.rawValue
            i.startsInChat = driver != nil && ChatModePolicy.startsInChat(harness: i.id, project: nil, global: i.launchDefaults)
            if t.running.contains(i.id) {
                i.updateState = .updating
            } else if let note = t.queued[i.id] {
                i.updateState = .queued; i.updateNote = note
            } else if let f = t.failed[i.id], f.version == i.latestVersion {
                i.updateState = .failed; i.updateNote = f.note
            }
            return i
        }
    }

    /// New infos from the catalog (version check, watcher): store, tell clients, mark agents on an old
    /// version, and start any automatic update that is due.
    func adoptHarnessInfos(_ raw: [HarnessInfo]) {
        harnessInfos = decorateHarnessInfos(raw)
        broadcast(.harnesses(harnessInfos))
        markSessionsWaitingForUpdates()
        autoUpdateDueHarnesses()
    }

    /// The tracker changed (queued, running, failed): refresh what clients see.
    func publishHarnessUpdateState() {
        harnessInfos = decorateHarnessInfos(harnessInfos)
        broadcast(.harnesses(harnessInfos))
    }

    func autoUpdateDueHarnesses() {
        let failed = failedAutoUpdates()
        for i in harnessInfos where i.autoUpdate == true && i.installed && i.updateAvailable && i.updateMethod != nil
            && i.updateState == nil {
            // An update to this version already failed (this run or an earlier one): wait for a newer
            // version or an update the person asks for, instead of failing again on every restart.
            if let v = i.latestVersion, failed[i.id] == v { continue }
            if let at = status.harnessUpdates.busyRetryAt[i.id], at > Date() { continue }
            log("auto-updating \(i.id) \(i.installedVersion ?? "?") to \(i.latestVersion ?? "?")")
            requestHarnessUpdate(i.id, done: nil)
        }
    }

    private var failedUpdatesURL: URL {
        config.stateURL.deletingLastPathComponent().appending(path: "harness-update-failures.json")
    }

    /// Harness id to the version whose update failed, kept across restarts.
    func failedAutoUpdates() -> [HarnessID: String] {
        guard let data = try? Data(contentsOf: failedUpdatesURL),
              let map = try? JSONDecoder().decode([HarnessID: String].self, from: data) else { return [:] }
        return map
    }

    private func recordFailedUpdate(_ id: HarnessID, version: String?) {
        var map = failedAutoUpdates()
        map[id] = version
        if let data = try? JSONEncoder().encode(map) { try? data.write(to: failedUpdatesURL, options: .atomic) }
    }

    /// Updates now, or queues behind working agents. `done` gets the outcome of an update that runs
    /// now (nil error is success); a queued update completes it right away with success.
    func requestHarnessUpdate(_ id: HarnessID, done: (@Sendable (String?) -> Void)?) {
        guard let info = harnessInfos.first(where: { $0.id == id }) else { done?("unknown harness"); return }
        guard info.installed else { done?("\(info.displayName) is not installed"); return }
        if status.harnessUpdates.running.contains(id) { done?("An update is already running"); return }
        if status.harnessUpdates.queued[id] != nil { done?(nil); return }
        status.harnessUpdates.failed[id] = nil
        // Asked for by hand: try again even if this version failed before.
        if done != nil, failedAutoUpdates()[id] != nil { recordFailedUpdate(id, version: nil) }
        let n = workingSessionCount(id)
        if n > 0 {
            status.harnessUpdates.queued[id] = waitNote(n)
            log("\(id) update queued behind \(n) working agent(s)")
            publishHarnessUpdateState()
            done?(nil)
            return
        }
        startHarnessUpdate(id, done: done)
    }

    private func startHarnessUpdate(_ id: HarnessID, done: (@Sendable (String?) -> Void)?) {
        status.harnessUpdates.queued[id] = nil
        status.harnessUpdates.running.insert(id)
        publishHarnessUpdateState()
        let catalog = harnesses
        Task { [self] in
            do {
                try await catalog.update(id)
                let infos = await catalog.checkUpdates()
                queue.async {
                    self.status.harnessUpdates.running.remove(id)
                    self.status.harnessUpdates.busyRetries[id] = nil
                    if self.failedAutoUpdates()[id] != nil { self.recordFailedUpdate(id, version: nil) }
                    self.log("\(id) updated")
                    self.adoptHarnessInfos(infos)
                    self.restartSessionsOntoNewVersion(id)
                    done?(nil)
                }
            } catch {
                queue.async {
                    let text = "\(error)"
                    let first = text.split(separator: "\n").first.map(String.init) ?? "Update failed"
                    let version = self.harnessInfos.first { $0.id == id }?.latestVersion
                    self.status.harnessUpdates.running.remove(id)
                    if done == nil, Self.isBusyUpdateFailure(text) {
                        self.deferBusyHarnessUpdate(id)
                        return
                    }
                    self.status.harnessUpdates.failed[id] = .init(version: version, note: String(first.prefix(300)))
                    self.recordFailedUpdate(id, version: version)
                    // The whole error: its first line is often just "Exit 1."
                    self.log("\(id) update to \(version ?? "?") failed: \(String(text.suffix(800)).replacingOccurrences(of: "\n", with: " | "))")
                    self.publishHarnessUpdateState()
                    done?("\(error)")
                }
            }
        }
    }

    /// The CLI said another update is running (Antigravity's own updater: "update already in progress").
    /// That is not a failure of this version, so it is retried later instead of recorded.
    static func isBusyUpdateFailure(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("already in progress") || t.contains("update is already running")
    }

    /// Delays before retrying a busy automatic update: 15 min, 1 h, 4 h. After that the next version
    /// check (every 24 hours) starts again from the first delay.
    static let busyRetryDelays: [TimeInterval] = [15 * 60, 3600, 4 * 3600]

    /// Schedules one retry of an automatic update that found the CLI busy updating itself. A single
    /// one-shot timer per attempt; nothing runs while it waits.
    func deferBusyHarnessUpdate(_ id: HarnessID) {
        let attempt = status.harnessUpdates.busyRetries[id] ?? 0
        guard attempt < Self.busyRetryDelays.count else {
            status.harnessUpdates.busyRetries[id] = nil
            status.harnessUpdates.busyRetryAt[id] = nil
            log("\(id) update still busy after \(attempt) retries; trying again at the next version check")
            publishHarnessUpdateState()
            return
        }
        let delay = Self.busyRetryDelays[attempt]
        status.harnessUpdates.busyRetries[id] = attempt + 1
        status.harnessUpdates.busyRetryAt[id] = Date().addingTimeInterval(delay)
        log("\(id) is already updating itself; trying again in \(Int(delay / 60)) min")
        publishHarnessUpdateState()
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            status.harnessUpdates.busyRetryAt[id] = nil
            // The CLI may have finished its own update meanwhile; only go on if one is still due.
            guard let i = harnessInfos.first(where: { $0.id == id }), i.autoUpdate == true, i.updateAvailable,
                  i.updateState == nil else { status.harnessUpdates.busyRetries[id] = nil; return }
            requestHarnessUpdate(id, done: nil)
        }
    }

    /// Called from `commit`: a queued update starts when the last working agent of its harness is done.
    func runQueuedHarnessUpdates() {
        guard !status.harnessUpdates.queued.isEmpty else { return }
        var changed = false
        for (id, note) in status.harnessUpdates.queued {
            let n = workingSessionCount(id)
            if n == 0 {
                startHarnessUpdate(id, done: nil)
            } else if note != waitNote(n) {
                status.harnessUpdates.queued[id] = waitNote(n)
                changed = true
            }
        }
        if changed { publishHarnessUpdateState() }
    }

    /// Agents still on the old version: idle ones restart now, working ones when they next go idle.
    func restartSessionsOntoNewVersion(_ id: HarnessID) {
        for s in sessions.values where s.harnessID == id && s.updateWaiting == true && s.state != .exited {
            if let st = chat.sessions[s.id] {
                // A chat agent: the same rule, through the driver's restart.
                guard !st.handingOff else { continue }
                if !Self.chatIsBusy(st, s) {
                    let sid = s.id
                    chatRestartNow(sid) { [weak self] problem in
                        if let problem { self?.log("session \(sid.prefix(8)): restart onto the new version failed: \(problem)") }
                    }
                } else if !st.restartWhenIdle || s.restartPending != true {
                    st.restartWhenIdle = true
                    if s.restartPending != true { var t = s; t.restartPending = true; commit(t) }
                }
                continue
            }
            guard let l = live[s.id], !l.exited else { continue }
            if Self.isIdle(s.state) {
                restartNow(l)
            } else if s.restartPending != true {
                status.restartWhenIdle.insert(s.id)
                var t = s; t.restartPending = true; commit(t)
            }
        }
    }

    func handleHarnessReleaseNotes(_ c: Connection, _ rid: String, _ id: HarnessID) {
        let catalog = harnesses
        Task { [self] in
            do {
                let notes = try await catalog.releaseNotes(id)
                let payload = String(decoding: try JoinerWire.encoder.encode(notes), as: UTF8.self)
                queue.async { self.reply(c, rid, true, payload: payload) }
            } catch {
                queue.async { self.reply(c, rid, false, "\(error)") }
            }
        }
    }

    func handleSetHarnessAutoUpdate(_ c: Connection, _ rid: String, _ id: HarnessID, _ enabled: Bool) {
        guard harnessInfos.contains(where: { $0.id == id }) else { reply(c, rid, false, "unknown harness"); return }
        let infos = harnesses.setAutoUpdate(id, enabled: enabled)
        adoptHarnessInfos(infos)
        reply(c, rid, true)
    }

    /// Global model, effort and compaction defaults for one harness. New agents use them; running ones
    /// keep what they started with.
    func handleSetHarnessLaunchDefaults(_ c: Connection, _ rid: String, _ id: HarnessID, _ defaults: HarnessLaunchDefaults?) {
        guard harnessInfos.contains(where: { $0.id == id }) else { reply(c, rid, false, "unknown harness"); return }
        let levels = harnessInfos.first { $0.id == id }?.effortLevels ?? []
        if let problem = defaults?.problem(effortLevels: levels) { reply(c, rid, false, problem); return }
        adoptHarnessInfos(harnesses.setLaunchDefaults(id, defaults))
        reply(c, rid, true)
    }
}
