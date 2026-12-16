import Foundation
import Synchronization
import JoinerProtocol
import JoinerProcess

// Best-of-N cross-harness Tournament Runner.
// Fans one hard task across N harnesses/models in isolated APFS worktrees, runs deterministic
// build-locked verification gates BEFORE invoking the blind second-model judge (so zero judge tokens
// are wasted on broken diffs), ranks passing candidates, and auto-cleans losing worktrees.

public struct TournamentSlotSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var harnessID: HarnessID
    public var model: String?
    public var effort: String?

    public init(id: String = UUID().uuidString, harnessID: HarnessID, model: String? = nil, effort: String? = nil) {
        self.id = id; self.harnessID = harnessID; self.model = model; self.effort = effort
    }
}

public struct TournamentCandidateOutcome: Sendable, Equatable, Identifiable {
    public var id: String { spec.id }
    public var spec: TournamentSlotSpec
    public var worktreePath: String
    public var branch: String
    public var diffBytes: Int
    public var testPassed: Bool
    public var testOutputTail: String
    public var elapsedSeconds: Double
    public var estimatedCostUSD: Double
    public var judgeScore: Double?
    public var judgeNotes: String?
    public var failureReason: String?

    public var eligible: Bool { testPassed && failureReason == nil && diffBytes > 0 }

    public init(spec: TournamentSlotSpec, worktreePath: String, branch: String, diffBytes: Int,
                testPassed: Bool, testOutputTail: String = "", elapsedSeconds: Double = 0,
                estimatedCostUSD: Double = 0, judgeScore: Double? = nil, judgeNotes: String? = nil,
                failureReason: String? = nil) {
        self.spec = spec; self.worktreePath = worktreePath; self.branch = branch; self.diffBytes = diffBytes
        self.testPassed = testPassed; self.testOutputTail = testOutputTail; self.elapsedSeconds = elapsedSeconds
        self.estimatedCostUSD = estimatedCostUSD; self.judgeScore = judgeScore; self.judgeNotes = judgeNotes
        self.failureReason = failureReason
    }
}

public struct TournamentResult: Sendable, Equatable {
    public var taskPrompt: String
    public var ranked: [TournamentCandidateOutcome]
    public var winner: TournamentCandidateOutcome? { ranked.first(where: \.eligible) }
    public var judgeInvokedCount: Int
    public var cleanedWorktrees: [String]
}

/// Pluggable hooks so `TournamentRunner` runs cleanly against real `WorktreeManager` + `BuildSlot` +
/// `CoordinationVerifier` in production and deterministic fakes in tests.
public struct TournamentCallbacks: Sendable {
    /// Creates an isolated worktree and runs one candidate harness/model to completion.
    public var runCandidate: @Sendable (TournamentSlotSpec, String) async -> (worktreePath: String, branch: String, diffBytes: Int, elapsedSeconds: Double, costUSD: Double, error: String?)
    /// Runs the deterministic test/build command sequentially inside the build slot.
    public var runDeterministicGate: @Sendable (_ worktreePath: String) async -> (passed: Bool, outputTail: String)
    /// Blind second-model judge scoring ONLY candidates that passed the deterministic gate (0...100).
    public var runBlindJudge: @Sendable (_ taskPrompt: String, _ candidates: [TournamentCandidateOutcome]) async -> [String: (score: Double, notes: String)]
    /// Removes losing worktrees to reclaim disk immediately.
    public var cleanupWorktree: @Sendable (_ worktreePath: String) async -> Void

    public init(
        runCandidate: @escaping @Sendable (TournamentSlotSpec, String) async -> (worktreePath: String, branch: String, diffBytes: Int, elapsedSeconds: Double, costUSD: Double, error: String?),
        runDeterministicGate: @escaping @Sendable (_ worktreePath: String) async -> (passed: Bool, outputTail: String),
        runBlindJudge: @escaping @Sendable (_ taskPrompt: String, _ candidates: [TournamentCandidateOutcome]) async -> [String: (score: Double, notes: String)],
        cleanupWorktree: @escaping @Sendable (_ worktreePath: String) async -> Void
    ) {
        self.runCandidate = runCandidate
        self.runDeterministicGate = runDeterministicGate
        self.runBlindJudge = runBlindJudge
        self.cleanupWorktree = cleanupWorktree
    }
}

public struct TournamentRunner: Sendable {
    public let maxParallelCandidates: Int
    public let autoCleanupLosers: Bool
    private let callbacks: TournamentCallbacks

    public init(maxParallelCandidates: Int = 4, autoCleanupLosers: Bool = true, callbacks: TournamentCallbacks) {
        self.maxParallelCandidates = max(1, maxParallelCandidates)
        self.autoCleanupLosers = autoCleanupLosers
        self.callbacks = callbacks
    }

    public func run(taskPrompt: String, candidates: [TournamentSlotSpec]) async -> TournamentResult {
        guard !candidates.isEmpty else {
            return TournamentResult(taskPrompt: taskPrompt, ranked: [], judgeInvokedCount: 0, cleanedWorktrees: [])
        }

        // Phase 1: Fan out candidate agents concurrently (bounded by `maxParallelCandidates`).
        let rawRuns: [(TournamentSlotSpec, String, String, Int, Double, Double, String?)] = await withTaskGroup(
            of: (Int, TournamentSlotSpec, String, String, Int, Double, Double, String?).self
        ) { group in
            var nextIdx = 0
            let limit = min(maxParallelCandidates, candidates.count)
            for _ in 0..<limit {
                let i = nextIdx; nextIdx += 1
                let spec = candidates[i]
                group.addTask {
                    let r = await callbacks.runCandidate(spec, taskPrompt)
                    return (i, spec, r.worktreePath, r.branch, r.diffBytes, r.elapsedSeconds, r.costUSD, r.error)
                }
            }
            var out: [(Int, TournamentSlotSpec, String, String, Int, Double, Double, String?)] = []
            while let item = await group.next() {
                out.append(item)
                if nextIdx < candidates.count {
                    let i = nextIdx; nextIdx += 1
                    let spec = candidates[i]
                    group.addTask {
                        let r = await callbacks.runCandidate(spec, taskPrompt)
                        return (i, spec, r.worktreePath, r.branch, r.diffBytes, r.elapsedSeconds, r.costUSD, r.error)
                    }
                }
            }
            return out.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2, $0.3, $0.4, $0.5, $0.6, $0.7) }
        }

        // Phase 2: Run deterministic build/test gates SEQUENTIALLY (obeying the build lock!).
        var outcomes: [TournamentCandidateOutcome] = []
        for (spec, wt, branch, diffBytes, elapsed, cost, err) in rawRuns {
            if let err {
                outcomes.append(TournamentCandidateOutcome(
                    spec: spec, worktreePath: wt, branch: branch, diffBytes: diffBytes,
                    testPassed: false, elapsedSeconds: elapsed, estimatedCostUSD: cost, failureReason: err
                ))
                continue
            }
            guard diffBytes > 0 else {
                outcomes.append(TournamentCandidateOutcome(
                    spec: spec, worktreePath: wt, branch: branch, diffBytes: 0,
                    testPassed: false, elapsedSeconds: elapsed, estimatedCostUSD: cost, failureReason: "Candidate produced an empty diff."
                ))
                continue
            }
            let gate = await callbacks.runDeterministicGate(wt)
            outcomes.append(TournamentCandidateOutcome(
                spec: spec, worktreePath: wt, branch: branch, diffBytes: diffBytes,
                testPassed: gate.passed, testOutputTail: gate.outputTail,
                elapsedSeconds: elapsed, estimatedCostUSD: cost
            ))
        }

        // Phase 3: Only wake the blind second-model judge if >= 2 candidates passed deterministic tests!
        // (Zero judge tokens wasted when 0 pass or when only 1 candidate passes!)
        let passing = outcomes.filter(\.eligible)
        var judgeInvoked = 0
        if passing.count >= 2 {
            judgeInvoked = 1
            let verdicts = await callbacks.runBlindJudge(taskPrompt, passing)
            for i in outcomes.indices where outcomes[i].eligible {
                if let v = verdicts[outcomes[i].id] {
                    outcomes[i].judgeScore = v.score
                    outcomes[i].judgeNotes = v.notes
                }
            }
        }

        // Phase 4: Rank deterministically: eligible first -> highest judge score -> lower cost -> smaller clean diff -> faster.
        outcomes.sort { a, b in
            if a.eligible != b.eligible { return a.eligible }
            let sa = a.judgeScore ?? 0, sb = b.judgeScore ?? 0
            if sa != sb { return sa > sb }
            if a.estimatedCostUSD != b.estimatedCostUSD { return a.estimatedCostUSD < b.estimatedCostUSD }
            if a.diffBytes != b.diffBytes { return a.diffBytes < b.diffBytes }
            return a.elapsedSeconds < b.elapsedSeconds
        }

        // Phase 5: Auto-clean losing worktrees to preserve disk.
        var cleaned: [String] = []
        if autoCleanupLosers {
            let winnerID = outcomes.first(where: \.eligible)?.id
            for c in outcomes where c.id != winnerID && !c.worktreePath.isEmpty {
                await callbacks.cleanupWorktree(c.worktreePath)
                cleaned.append(c.worktreePath)
            }
        }

        return TournamentResult(taskPrompt: taskPrompt, ranked: outcomes, judgeInvokedCount: judgeInvoked, cleanedWorktrees: cleaned)
    }
}

// MARK: Live wiring

extension TournamentSlotSpec {
    init(_ slot: TournamentSlot) {
        self.init(id: slot.id, harnessID: slot.harnessID, model: slot.model, effort: slot.effort)
    }
}

extension TournamentCandidateOutcome {
    var summary: TournamentCandidateSummary {
        TournamentCandidateSummary(
            slot: TournamentSlot(id: spec.id, harnessID: spec.harnessID, model: spec.model, effort: spec.effort),
            worktreePath: worktreePath, branch: branch, diffBytes: diffBytes, testPassed: testPassed,
            testOutputTail: testOutputTail.isEmpty ? nil : testOutputTail, elapsedSeconds: elapsedSeconds,
            estimatedCostUSD: estimatedCostUSD, judgeScore: judgeScore, judgeNotes: judgeNotes,
            failureReason: failureReason)
    }
}

/// What one candidate harness run reported.
public struct TournamentHarnessRun: Sendable {
    public var elapsedSeconds: Double
    public var costUSD: Double
    public var error: String?
    public init(elapsedSeconds: Double = 0, costUSD: Double = 0, error: String? = nil) {
        self.elapsedSeconds = elapsedSeconds; self.costUSD = costUSD; self.error = error
    }
}

/// Everything a live tournament needs from the outside. The daemon fills it with the real
/// `WorktreeManager`, build slot, resource governor and headless harness processes; tests fill it with
/// fakes (and the real worktree manager).
public struct TournamentEnvironment: Sendable {
    /// A fresh isolated worktree for one slot. Nil when the project is not a git repository.
    public var createWorktree: @Sendable (_ slot: TournamentSlot, _ title: String) async throws -> WorktreeInfo?
    /// Removes a loser's worktree (forced: the work is not wanted) and its branch.
    public var removeWorktree: @Sendable (WorktreeInfo) async -> Void
    /// The candidate's changes against its base, as unified diff text.
    public var diff: @Sendable (_ cwd: String, _ base: String?) async -> String
    /// Runs the slot's harness headless in the worktree until it finishes.
    public var runHarness: @Sendable (_ slot: TournamentSlot, _ prompt: String, _ cwd: String) async -> TournamentHarnessRun
    /// Waits for the build slot. Nil when it could not be taken.
    public var beginBuildSlot: @Sendable (_ label: String) async -> String?
    public var endBuildSlot: @Sendable (_ jobID: String) async -> Void
    /// Nil when the machine can take another agent now, else why not.
    public var admit: @Sendable () async -> String?
    /// The project's test command, run in each candidate's worktree inside the build slot. Nil: no
    /// command, so the fast checks alone decide.
    public var testCommand: String?
    public var testTimeoutSeconds: Int
    /// A quick check (a type check) run before the test command, in the same build slot. A failure ends the
    /// candidate there. Nil: none. See `FastCheckConfig`.
    public var fastCheckCommand: String?
    /// Blind second model. Receives the task and the diffs labelled by slot id; gives scores by slot id.
    public var judge: @Sendable (_ task: String, _ candidates: [(id: String, diff: String)]) async -> [String: (score: Double, notes: String)]

    public init(
        createWorktree: @escaping @Sendable (TournamentSlot, String) async throws -> WorktreeInfo?,
        removeWorktree: @escaping @Sendable (WorktreeInfo) async -> Void,
        diff: @escaping @Sendable (String, String?) async -> String,
        runHarness: @escaping @Sendable (TournamentSlot, String, String) async -> TournamentHarnessRun,
        beginBuildSlot: @escaping @Sendable (String) async -> String?,
        endBuildSlot: @escaping @Sendable (String) async -> Void,
        admit: @escaping @Sendable () async -> String? = { nil },
        testCommand: String? = nil, testTimeoutSeconds: Int = 20 * 60, fastCheckCommand: String? = nil,
        judge: @escaping @Sendable (String, [(id: String, diff: String)]) async -> [String: (score: Double, notes: String)]
    ) {
        self.createWorktree = createWorktree; self.removeWorktree = removeWorktree; self.diff = diff
        self.runHarness = runHarness; self.beginBuildSlot = beginBuildSlot; self.endBuildSlot = endBuildSlot
        self.admit = admit; self.testCommand = testCommand; self.testTimeoutSeconds = testTimeoutSeconds
        self.fastCheckCommand = fastCheckCommand
        self.judge = judge
    }
}

public enum TournamentOrchestrator {
    /// Candidates running at once when the request does not say. The agents are model calls but they
    /// build and test in their own worktrees, so two is the ceiling on this class of machine.
    public static let defaultMaxParallel = 2

    /// Runs a whole tournament: worktrees, candidates, serial fast-fail and test gates, the blind judge
    /// only when two or more passed, then loser cleanup. Never throws; a slot that cannot start is
    /// reported as a failed candidate.
    public static func run(_ request: TournamentRequest, env: TournamentEnvironment, runID: String = UUID().uuidString,
                           onUpdate: (@Sendable (TournamentRunSummary) -> Void)? = nil) async -> TournamentRunSummary {
        // What the clients see while it runs: candidates in the order they finish, unjudged.
        let partials = Mutex<[TournamentCandidateSummary]>([])
        @Sendable func snapshot(_ status: String) -> TournamentRunSummary {
            TournamentRunSummary(prompt: request.prompt, ranked: partials.withLock { $0 }, runID: runID, status: status,
                                 projectID: request.projectID)
        }
        onUpdate?(snapshot("running"))
        // Worktree infos by path, for the cleanup callback and for diffs at gate time.
        let trees = Mutex<[String: WorktreeInfo]>([:])
        let diffs = Mutex<[String: String]>([:])   // worktree path to its diff text

        let callbacks = TournamentCallbacks(
            runCandidate: { spec, prompt in
                let slot = TournamentSlot(id: spec.id, harnessID: spec.harnessID, model: spec.model, effort: spec.effort)
                if let why = await env.admit() {
                    return ("", "", 0, 0, 0, "Held by the resource governor: " + why)
                }
                let wt: WorktreeInfo
                do {
                    guard let made = try await env.createWorktree(slot, "tournament-" + spec.harnessID) else {
                        return ("", "", 0, 0, 0, "The project is not a git repository, so there is nowhere to isolate the candidate.")
                    }
                    wt = made
                } catch {
                    return ("", "", 0, 0, 0, "Could not create a worktree: \(error.localizedDescription)")
                }
                trees.withLock { $0[wt.path] = wt }
                let run = await env.runHarness(slot, prompt, wt.path)
                let diff = await env.diff(wt.path, wt.baseRef)
                diffs.withLock { $0[wt.path] = diff }
                partials.withLock {
                    $0.append(TournamentCandidateSummary(slot: slot, worktreePath: wt.path, branch: wt.branch, diffBytes: diff.utf8.count,
                                                         testPassed: false, elapsedSeconds: run.elapsedSeconds,
                                                         estimatedCostUSD: run.costUSD, failureReason: run.error))
                }
                onUpdate?(snapshot("running"))
                return (wt.path, wt.branch, diff.utf8.count, run.elapsedSeconds, run.costUSD, run.error)
            },
            runDeterministicGate: { path in
                // Fast checks read the diff text: no process, no build slot.
                let diff = diffs.withLock { $0[path] } ?? ""
                let quick = FastFail.problems(inDiff: diff)
                if !quick.isEmpty { return (false, quick.joined(separator: "\n")) }
                let fast = env.fastCheckCommand, command = env.testCommand
                if fast == nil, command == nil { return (true, "Passed the fast checks (no test command is set).") }
                guard let job = await env.beginBuildSlot("tournament: " + String((fast ?? command ?? "").prefix(60))) else {
                    return (false, "Could not take the build slot.")
                }
                // One slot for both commands: the type check first, so a broken candidate never pays for the tests.
                var result: (passed: Bool, outputTail: String) = (true, "")
                if let fast {
                    let run = await TournamentGate.shell(fast, cwd: path, timeoutSeconds: env.testTimeoutSeconds)
                    result = (run.passed, run.passed ? "" : "Fast check failed: " + fast + "\n" + run.output)
                }
                if result.passed, let command {
                    let run = await TournamentGate.shell(command, cwd: path, timeoutSeconds: env.testTimeoutSeconds)
                    result = (run.passed, run.output)
                }
                await env.endBuildSlot(job)
                return result
            },
            runBlindJudge: { task, candidates in
                let items = candidates.map { c in (id: c.id, diff: diffs.withLock { $0[c.worktreePath] } ?? "") }
                return await env.judge(task, items)
            },
            cleanupWorktree: { path in
                guard let wt = trees.withLock({ $0[path] }) else { return }
                await env.removeWorktree(wt)
            })

        let runner = TournamentRunner(maxParallelCandidates: request.maxParallel ?? defaultMaxParallel,
                                      autoCleanupLosers: request.cleanupLosers ?? true, callbacks: callbacks)
        let result = await runner.run(taskPrompt: request.prompt, candidates: request.slots.map(TournamentSlotSpec.init))
        // A slot that failed before it had a worktree has nothing on disk; the runner skips empty paths.
        let finished = TournamentRunSummary(prompt: result.taskPrompt, ranked: result.ranked.map(\.summary),
                                         winnerID: result.winner?.id, judgeInvokedCount: result.judgeInvokedCount,
                                         cleanedWorktrees: result.cleanedWorktrees, runID: runID,
                                         status: result.winner == nil ? "failed" : "done", projectID: request.projectID)
        onUpdate?(finished)
        return finished
    }
}

enum TournamentGate {
    struct Run { var passed: Bool; var output: String }

    /// The command through `/bin/sh`, stdout and stderr together, last 8 KB kept.
    static func shell(_ command: String, cwd: String, timeoutSeconds: Int) async -> Run {
        guard FileManager.default.fileExists(atPath: cwd) else { return Run(passed: false, output: "The checkout is gone: \(cwd)") }
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") || key.hasPrefix("JOINER_") { env[key] = nil }
        env["PATH"] = LoginEnvironment.cachedPATH
        let r = await ChildProcess.run(ChildProcessSpec(
            executable: "/bin/sh", arguments: ["-c", "exec 2>&1\n" + command], environment: env, currentDirectory: cwd,
            timeout: .seconds(timeoutSeconds), outputLimit: 4 * Daemon.testOutputTail))
        if let e = r.launchError { return Run(passed: false, output: "The test command could not start: " + e) }
        let out = String(String(decoding: r.stdout, as: UTF8.self).suffix(Daemon.testOutputTail))
        if r.timedOut { return Run(passed: false, output: "Timed out after \(timeoutSeconds / 60) minutes.\n" + out) }
        return Run(passed: r.exitCode == 0, output: out)
    }
}
