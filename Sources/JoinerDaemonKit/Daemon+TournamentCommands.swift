import Foundation
import Synchronization
import JoinerProtocol

/// What merging a tournament winner needs from the workspace.
public protocol TournamentMergeWorkspace: WorkspaceService {
    /// Merges the candidate's branch into the branch the project's own checkout is on, then removes the
    /// candidate's worktree when it is clean. Never forces: a dirty base or a conflict is reported, not fixed.
    func mergeTournamentBranch(project: Project, worktree: WorktreeInfo, message: String) async -> TournamentMergeResult
}

/// The most recent tournament runs: in memory, and in a small JSON file next to `state.json` so they
/// survive a restart. Bounded by `limit`; nothing here runs on a timer.
final class TournamentRunStore: @unchecked Sendable {
    static let limit = 20
    private let runs = Mutex<[TournamentRunSummary]>([])   // oldest first
    private let url: URL?

    init(url: URL?) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url),
              var loaded = try? JoinerWire.decoder.decode([TournamentRunSummary].self, from: data) else { return }
        // A run that was still going when the daemon stopped will never finish.
        for i in loaded.indices where loaded[i].status == "running" { loaded[i].status = "failed" }
        runs.withLock { $0 = Array(loaded.suffix(Self.limit)) }
    }

    func upsert(_ run: TournamentRunSummary) {
        let snapshot: [TournamentRunSummary] = runs.withLock { all in
            if let id = run.runID, let i = all.firstIndex(where: { $0.runID == id }) { all[i] = run } else { all.append(run) }
            if all.count > Self.limit { all.removeFirst(all.count - Self.limit) }
            return all
        }
        // Progress updates stay in memory; a finished run is the one worth a disk write.
        if run.status != "running" { persist(snapshot) }
    }

    /// Newest first.
    func list() -> [TournamentRunSummary] { runs.withLock { Array($0.reversed()) } }
    func run(_ id: String) -> TournamentRunSummary? { runs.withLock { $0.first { $0.runID == id } } }

    private func persist(_ snapshot: [TournamentRunSummary]) {
        guard let url, let data = try? JoinerWire.encoder.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

extension Daemon {
    private static let tournamentStores = Mutex<[String: TournamentRunStore]>([:])

    /// This daemon's run history (`tournaments.json` beside the state file).
    func tournamentStore() -> TournamentRunStore {
        let url = config.stateURL.deletingLastPathComponent().appending(path: "tournaments.json")
        return Self.tournamentStores.withLock { stores in
            if let s = stores[url.path] { return s }
            let s = TournamentRunStore(url: url)
            stores[url.path] = s
            return s
        }
    }

    /// Why a candidate can't be merged, or nil when it can.
    static func mergeRefusal(run: TournamentRunSummary, candidate: TournamentCandidateSummary) -> String? {
        if run.status == "running" { return "The tournament is still running." }
        if let why = candidate.failureReason { return "That candidate was ruled out: " + why }
        if !candidate.testPassed { return "That candidate did not pass its checks." }
        if candidate.worktreePath.isEmpty || run.cleanedWorktrees.contains(candidate.worktreePath)
            || !FileManager.default.fileExists(atPath: candidate.worktreePath) {
            return "That candidate's worktree is gone, so there is nothing left to merge."
        }
        return nil
    }

    /// listTournaments and mergeTournamentWinner.
    func handleTournamentCommand(_ c: Connection, _ rid: String, _ command: Command) {
        let store = tournamentStore()
        switch command {
        case .listTournaments:
            let json = try? Self.encodeCheckpointPayload(store.list())
            reply(c, rid, json != nil, json == nil ? "could not encode the result" : nil, payload: json)
        case .mergeTournamentWinner(let runID, let candidateID):
            guard let run = store.run(runID) else { reply(c, rid, false, "No such tournament run. It may have been forgotten."); return }
            guard let candidate = run.ranked.first(where: { $0.id == candidateID }) else {
                reply(c, rid, false, "That candidate is not in this run."); return
            }
            if let why = Self.mergeRefusal(run: run, candidate: candidate) { reply(c, rid, false, why); return }
            guard let pid = run.projectID, let project = projects[pid] else { reply(c, rid, false, "The run's project is gone."); return }
            guard let ws = workspace as? any TournamentMergeWorkspace else {
                reply(c, rid, false, "Merging is not available in this daemon."); return
            }
            guard Self.tournamentMerging.withLock({ $0.insert(runID).inserted }) else {
                reply(c, rid, false, "A merge for this run is already under way."); return
            }
            let wt = WorktreeInfo(path: candidate.worktreePath, branch: candidate.branch, baseRef: "HEAD")
            let message = "Merge " + candidate.branch + " (" + candidate.slot.harnessID + " tournament winner)"
            Task { [self] in
                let result = await ws.mergeTournamentBranch(project: project, worktree: wt, message: message)
                Self.tournamentMerging.withLock { _ = $0.remove(runID) }
                if result.merged {
                    var updated = run
                    updated.cleanedWorktrees.append(candidate.worktreePath)
                    let done = updated
                    store.upsert(done)
                    queue.async { self.broadcast(.tournamentUpdated(done)) }
                }
                let json = try? Self.encodeCheckpointPayload(result)
                queue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode the result" : nil, payload: json) }
            }
        default:
            reply(c, rid, false, "This daemon doesn't support that yet.")
        }
    }

    private static let tournamentMerging = Mutex<Set<String>>([])
}
