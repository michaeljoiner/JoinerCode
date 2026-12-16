import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerDaemonKit

/// Checkpoint fork, tournament history and merge, and telemetry rows, against fake workspaces. No model is called.
final class FakeForkWorkspace: CheckpointForkWorkspace, TournamentMergeWorkspace, @unchecked Sendable {
    private let inner: FakeCheckpointWorkspace
    let forked = Mutex<[(ref: String, newSession: String, title: String)]>([])
    let merges = Mutex<[String]>([])
    var mergeResult = TournamentMergeResult(merged: true, branch: "main", note: "Merged.")
    let forkDir: String

    init(sessionID: SessionID) {
        inner = FakeCheckpointWorkspace(sessionID: sessionID)
        forkDir = FileManager.default.temporaryDirectory.appending(path: "fork\(UInt32.random(in: 0..<1_000_000))").path
        try? FileManager.default.createDirectory(atPath: forkDir, withIntermediateDirectories: true)
    }

    func forkWorktree(project: Project, cwd: String, sessionID: SessionID, refName: String, newSessionID: SessionID, title: String) async throws -> WorktreeInfo {
        forked.withLock { $0.append((refName, newSessionID, title)) }
        return WorktreeInfo(path: forkDir, branch: "joiner/fork", baseRef: "HEAD")
    }
    func mergeTournamentBranch(project: Project, worktree: WorktreeInfo, message: String) async -> TournamentMergeResult {
        merges.withLock { $0.append(worktree.branch) }
        return mergeResult
    }

    func turnCheckpoints(cwd: String, sessionID: SessionID) async throws -> [TurnCheckpointSummary] { try await inner.turnCheckpoints(cwd: cwd, sessionID: sessionID) }
    func checkpointDiff(cwd: String, sessionID: SessionID, fromRef: String, toRef: String?) async throws -> CheckpointDiffReply { try await inner.checkpointDiff(cwd: cwd, sessionID: sessionID, fromRef: fromRef, toRef: toRef) }
    func restoreTurnCheckpoint(cwd: String, sessionID: SessionID, refName: String, conversationRollbackSupported: Bool) async throws -> Int { 0 }
    func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo? { nil }
    func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws {}
    func changeSummary(cwd: String, base: String?) async -> ChangeSummary? { nil }
    func listChanges(cwd: String, base: String?) async throws -> [FileChange] { [] }
    func fileDiff(cwd: String, base: String?, path: String) async throws -> String { "" }
    func prStatus(cwd: String, branch: String) async -> PRStatus? { nil }
    func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? { nil }
    func failingChecksLog(cwd: String, branch: String) async -> String? { nil }
    func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack {
        InstructionStack(projectID: project.id, harnessID: harnessID, accountID: account?.id, sources: [], launchTokens: 0)
    }
    func lintInstructions(project: Project) async -> [LintFinding] { [] }
    func applyLintFix(project: Project, fixID: String) async throws {}
}

private func candidate(_ id: String, harness: HarnessID = "claude", passed: Bool = true, cost: Double = 0.5,
                       failure: String? = nil, path: String = "/nonexistent") -> TournamentCandidateSummary {
    TournamentCandidateSummary(slot: TournamentSlot(id: id, harnessID: harness), worktreePath: path, branch: "joiner/" + id,
                               diffBytes: 10, testPassed: passed, estimatedCostUSD: cost, failureReason: failure)
}

@Suite(.serialized) struct ReaderV2DaemonTests {
    private func reply(_ c: TestClient, _ id: String) -> (ok: Bool, error: String?, payload: String?)? {
        if case .reply(_, let ok, let err, let payload) = c.waitEvent({ if case .reply(let rid, _, _, _) = $0 { return rid == id }; return false }) {
            return (ok, err, payload)
        }
        return nil
    }

    private func start(_ ws: FakeForkWorkspace) throws -> (Daemon, TestClient, Session, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: ClosureLauncher(make: { _ in ("/bin/sleep", ["30"]) }), workspace: ws,
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"), loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        let c = try TestClient(path: sock.path)
        let s = try #require(startSession(c))
        return (d, c, s, dir)
    }

    // MARK: Fork

    @Test func forkStartsANewSessionOnTheCheckpointWithTheSameHarness() throws {
        let ws = FakeForkWorkspace(sessionID: "x")
        let (d, c, s, _) = try start(ws)
        defer { d.stop(); try? FileManager.default.removeItem(atPath: ws.forkDir) }
        let ref = "refs/joiner/turns/x/000002"
        c.send(.forkFromCheckpoint(sessionID: s.id, refName: ref), id: "f")
        let r = try #require(reply(c, "f"))
        #expect(r.ok, "\(r.error ?? "")")
        let fork = try JoinerWire.decoder.decode(ForkResult.self, from: Data(try #require(r.payload).utf8))
        #expect(fork.sessionID != s.id)
        let made = d.queue.sync { d.sessions[fork.sessionID] }
        let session = try #require(made)
        #expect(session.harnessID == s.harnessID && session.projectID == s.projectID)
        #expect(session.cwd == ws.forkDir && session.worktree?.branch == "joiner/fork")
        #expect(session.title.contains("turn 2"))
        #expect(ws.forked.withLock { $0.map(\.ref) } == [ref])
        #expect(ws.forked.withLock { $0.first?.newSession } == fork.sessionID)
    }

    @Test func forkRefusesAnUnknownCheckpointAndCreatesNothing() throws {
        let ws = FakeForkWorkspace(sessionID: "x")
        let (d, c, s, _) = try start(ws)
        defer { d.stop(); try? FileManager.default.removeItem(atPath: ws.forkDir) }
        c.send(.forkFromCheckpoint(sessionID: s.id, refName: "refs/joiner/turns/x/000099"), id: "f")
        let r = try #require(reply(c, "f"))
        #expect(!r.ok && r.error?.contains("No such checkpoint") == true)
        #expect(ws.forked.withLock { $0.isEmpty })
        #expect(d.queue.sync { d.sessions.count } == 1)
    }

    @Test func forkSeedNamesTheTurn() {
        let text = Daemon.forkSeedPrompt(turn: 4, parentTitle: "Auth work")
        #expect(text.contains("turn 4") && text.contains("Auth work") && !text.contains("\u{2014}"))
    }

    // MARK: Tournament history and merge

    @Test func listAndMergeFollowTheStoredRuns() throws {
        let ws = FakeForkWorkspace(sessionID: "x")
        let (d, c, s, _) = try start(ws)
        defer { d.stop(); try? FileManager.default.removeItem(atPath: ws.forkDir) }
        let store = d.tournamentStore()
        let live = ws.forkDir   // exists on disk
        store.upsert(TournamentRunSummary(prompt: "p", ranked: [candidate("a", path: live), candidate("b", passed: false, failure: "no")],
                                          winnerID: "a", runID: "run1", status: "done", projectID: s.projectID))

        c.send(.listTournaments, id: "l")
        let l = try #require(reply(c, "l"))
        let runs = try JoinerWire.decoder.decode([TournamentRunSummary].self, from: Data(try #require(l.payload).utf8))
        #expect(runs.map(\.runID) == ["run1"])

        c.send(.mergeTournamentWinner(runID: "nope", candidateID: "a"), id: "m0")
        #expect(try #require(reply(c, "m0")).ok == false)
        c.send(.mergeTournamentWinner(runID: "run1", candidateID: "b"), id: "m1")
        let ruledOut = try #require(reply(c, "m1"))
        #expect(!ruledOut.ok && ruledOut.error?.contains("ruled out") == true)
        #expect(ws.merges.withLock { $0.isEmpty })

        c.send(.mergeTournamentWinner(runID: "run1", candidateID: "a"), id: "m2")
        let merged = try #require(reply(c, "m2"))
        #expect(merged.ok)
        let result = try JoinerWire.decoder.decode(TournamentMergeResult.self, from: Data(try #require(merged.payload).utf8))
        #expect(result.merged)
        #expect(ws.merges.withLock { $0 } == ["joiner/a"])
        // Merged: the worktree is no longer offered.
        #expect(store.run("run1")?.cleanedWorktrees == [live])
        c.send(.mergeTournamentWinner(runID: "run1", candidateID: "a"), id: "m3")
        #expect(try #require(reply(c, "m3")).ok == false)
    }

    @Test func aFailedMergeKeepsTheCandidate() throws {
        let ws = FakeForkWorkspace(sessionID: "x")
        ws.mergeResult = TournamentMergeResult(merged: false, branch: "joiner/a", note: "conflicts with main in a.txt")
        let (d, c, s, _) = try start(ws)
        defer { d.stop(); try? FileManager.default.removeItem(atPath: ws.forkDir) }
        let store = d.tournamentStore()
        store.upsert(TournamentRunSummary(prompt: "p", ranked: [candidate("a", path: ws.forkDir)], winnerID: "a", runID: "r", status: "done", projectID: s.projectID))
        c.send(.mergeTournamentWinner(runID: "r", candidateID: "a"), id: "m")
        let r = try #require(reply(c, "m"))
        #expect(r.ok)
        let result = try JoinerWire.decoder.decode(TournamentMergeResult.self, from: Data(try #require(r.payload).utf8))
        #expect(!result.merged && result.note?.contains("conflicts") == true)
        #expect(store.run("r")?.cleanedWorktrees.isEmpty == true)
    }

    @Test func storeKeepsTheNewestTwentyAndSurvivesARestart() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tour\(UInt32.random(in: 0..<1_000_000)).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = TournamentRunStore(url: url)
        for i in 0..<25 { store.upsert(TournamentRunSummary(prompt: "p\(i)", ranked: [], runID: "r\(i)", status: "done", projectID: "p")) }
        store.upsert(TournamentRunSummary(prompt: "going", ranked: [], runID: "live", status: "running", projectID: "p"))
        #expect(store.list().count == TournamentRunStore.limit)
        #expect(store.list().first?.runID == "live" && store.run("r0") == nil)
        // A running run replaced by its final summary is one entry, not two.
        store.upsert(TournamentRunSummary(prompt: "going", ranked: [], runID: "live", status: "done", projectID: "p"))
        #expect(store.list().filter { $0.runID == "live" }.count == 1)

        let reloaded = TournamentRunStore(url: url)
        #expect(reloaded.list().count == TournamentRunStore.limit)
        #expect(reloaded.run("live")?.status == "done")
        // One that was cut off by a restart reads as failed.
        let cut = TournamentRunStore(url: url)
        cut.upsert(TournamentRunSummary(prompt: "x", ranked: [], runID: "cut", status: "done", projectID: "p"))
        var raw = try String(contentsOf: url, encoding: .utf8)
        raw = raw.replacingOccurrences(of: "\"status\":\"done\"", with: "\"status\":\"running\"")
        try raw.write(to: url, atomically: true, encoding: .utf8)
        #expect(TournamentRunStore(url: url).list().allSatisfy { $0.status == "failed" })
    }

    // MARK: Telemetry

    @Test func telemetryRowsCarryPercentsPassesAndLatency() {
        var session = TelemetryTotals()
        session.add(TelemetrySample(session: "claude-1", harness: "anthropic", model: nil, input: 100, output: 50, cacheRead: 300,
                                    cacheCreation: 100, overhead: 100, costUSD: 1, latencyMs: 400, at: 0))
        session.add(TelemetrySample(session: "claude-1", harness: "anthropic", model: nil, input: 100, output: 50, cacheRead: 300,
                                    cacheCreation: 100, overhead: 100, costUSD: 1, latencyMs: 800, at: 0))
        let report = TelemetryReport(byHarness: ["anthropic": session], bySession: ["claude-1": session])
        let runs = [TournamentRunSummary(prompt: "p", ranked: [candidate("a", cost: 1.0), candidate("b", passed: false, cost: 1.0),
                                                                candidate("c", harness: "codex", cost: 0.25)],
                                         runID: "r", status: "done", projectID: "p")]
        let out = Daemon.buildTelemetryReport(report, sessionAliases: ["claude-1": "mine"], sessionHarness: ["mine": "claude"],
                                              knownHarnesses: ["claude", "codex"], tournaments: runs, only: nil)
        let s = out.rows.first { $0.kind == "session" && $0.key == "mine" }
        #expect(s?.harnessID == "claude" && s?.turns == 2 && s?.meanTurnLatencyMs == 600)
        #expect(s?.cacheHitPercent == 60 && s?.harnessTaxPercent == 20)   // 600 of 1000 prompt tokens; 200 of 1000 overhead
        let h = out.rows.first { $0.kind == "harness" && $0.key == "anthropic" }
        #expect(h?.harnessID == "claude" && h?.passes == 1 && h?.costPerPass == 2.0)
        let codex = out.rows.first { $0.kind == "harness" && $0.key == "codex" }
        #expect(codex?.passes == 1 && codex?.costPerPass == 0.25)
        #expect(out.rows.allSatisfy { ($0.cacheHitPercent ?? 0) <= 100 && ($0.harnessTaxPercent ?? 0) <= 100 })

        let only = Daemon.buildTelemetryReport(report, sessionAliases: ["claude-1": "mine"], sessionHarness: ["mine": "claude"],
                                               knownHarnesses: ["claude"], tournaments: runs, only: "mine")
        #expect(only.rows.map(\.key) == ["mine"] && only.rows.allSatisfy { $0.kind == "session" })
    }

    @Test func telemetryCommandRepliesWithRows() throws {
        let ws = FakeForkWorkspace(sessionID: "x")
        let (d, c, s, _) = try start(ws)
        defer { d.stop(); try? FileManager.default.removeItem(atPath: ws.forkDir) }
        c.send(.telemetryReport(sessionID: s.id), id: "t")
        let r = try #require(reply(c, "t"))
        #expect(r.ok)
        _ = try JoinerWire.decoder.decode(JoinerProtocol.TelemetryReport.self, from: Data(try #require(r.payload).utf8))
        c.send(.telemetryReport(sessionID: "ghost"), id: "t2")
        #expect(try #require(reply(c, "t2")).ok == false)
    }

    // MARK: Fast check

    @Test func fastCheckConfigIsStrict() throws {
        #expect(FastCheckConfig.parse("  swift build --target App ") == "swift build --target App")
        #expect(FastCheckConfig.parse("") == nil && FastCheckConfig.parse(5) == nil && FastCheckConfig.parse(nil) == nil)
        #expect(FastCheckConfig.parse(String(repeating: "x", count: 501)) == nil)
        let root = FileManager.default.temporaryDirectory.appending(path: "fc\(UInt32.random(in: 0..<1_000_000))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: ".joiner"), withIntermediateDirectories: true)
        #expect(FastCheckConfig.command(root: root.path) == nil)
        try #"{"fastCheck": "tsc --noEmit"}"#.write(to: root.appending(path: ".joiner/verify.json"), atomically: true, encoding: .utf8)
        #expect(FastCheckConfig.command(root: root.path) == "tsc --noEmit")
    }
}
