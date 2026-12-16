import Testing
import Foundation
import Synchronization
import JoinerProtocol
import JoinerWorkspace
@testable import JoinerDaemonKit

/// A whole tournament on a real throwaway git repository with the real `WorktreeManager`, fake
/// harnesses (they just write files), a fake build slot that records overlap, and a fake judge.
/// No model is ever called.
@Suite(.serialized) struct TournamentLiveTests {
    private let scratch = "/private/tmp/claude-501/s/520650903201/scratchpad"

    private func sh(_ dir: String, _ script: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    private func repo() throws -> String {
        let dir = scratch + "/tour-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try sh(dir, "git init -q -b main && git config user.email t@t && git config user.name t && echo base > a.txt && git add . && git commit -qm init")
        return dir
    }

    final class Probe: @unchecked Sendable {
        let inSlot = Mutex(0), maxInSlot = Mutex(0), slots = Mutex(0), judgeCalls = Mutex(0), judgeLabels = Mutex<[String]>([])
    }

    private func environment(workspace: Workspace, root: String, probe: Probe, harness: @escaping @Sendable (TournamentSlot, String) -> String,
                             judge: @escaping @Sendable ([(id: String, diff: String)]) -> [String: (score: Double, notes: String)]) -> TournamentEnvironment {
        TournamentEnvironment(
            createWorktree: { s, title in try await workspace.worktrees.create(rootPath: root, sessionID: "t-" + s.id, title: title) },
            removeWorktree: { wt in try? await workspace.worktrees.remove(wt, rootPath: root, force: true) },
            diff: { cwd, base in
                var out = ""
                for ch in (try? await workspace.diff.list(cwd: cwd, base: base)) ?? [] {
                    out += (try? await workspace.diff.fileDiff(cwd: cwd, base: base, path: ch.path)) ?? ""
                }
                return out
            },
            runHarness: { s, _, cwd in
                try? harness(s, cwd).write(toFile: cwd + "/result.txt", atomically: true, encoding: .utf8)
                return TournamentHarnessRun(elapsedSeconds: 1, costUSD: s.harnessID == "claude" ? 0.4 : 0.3)
            },
            beginBuildSlot: { _ in
                let n = probe.inSlot.withLock { $0 += 1; return $0 }
                probe.maxInSlot.withLock { $0 = max($0, n) }
                probe.slots.withLock { $0 += 1 }
                try? await Task.sleep(for: .milliseconds(20))
                return UUID().uuidString
            },
            endBuildSlot: { _ in probe.inSlot.withLock { $0 -= 1 } },
            testCommand: "grep -q good result.txt",
            judge: { _, c in probe.judgeCalls.withLock { $0 += 1 }; probe.judgeLabels.withLock { $0 = c.map(\.id) }; return judge(c) })
    }

    private func workspace() -> Workspace {
        Workspace(runner: ProcessShellRunner(pathProvider: { "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" }))
    }

    @Test func oneFailureMeansNoJudgeAndLoserIsCleaned() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let probe = Probe()
        let env = environment(workspace: workspace(), root: root, probe: probe,
                              harness: { s, _ in s.harnessID == "claude" ? "good" : "broken" }, judge: { _ in [:] })
        let req = TournamentRequest(projectID: "p", prompt: "Write result.txt",
                                    slots: [TournamentSlot(id: "c", harnessID: "claude"), TournamentSlot(id: "x", harnessID: "codex")], maxParallel: 2)
        let run = await TournamentOrchestrator.run(req, env: env)

        #expect(probe.judgeCalls.withLock { $0 } == 0)
        #expect(run.judgeInvokedCount == 0)
        #expect(run.winnerID == "c")
        #expect(probe.maxInSlot.withLock { $0 } == 1)       // gates ran one after the other
        #expect(probe.slots.withLock { $0 } == 2)
        let winner = try #require(run.ranked.first)
        let loser = try #require(run.ranked.last)
        #expect(winner.testPassed && !loser.testPassed)
        #expect(FileManager.default.fileExists(atPath: winner.worktreePath))
        #expect(!FileManager.default.fileExists(atPath: loser.worktreePath))
        #expect(run.cleanedWorktrees == [loser.worktreePath])
    }

    @Test func twoPassingCandidatesWakeTheJudgeOnceWithBlindInput() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let probe = Probe()
        let env = environment(workspace: workspace(), root: root, probe: probe,
                              harness: { s, _ in "good " + s.harnessID }, judge: { c in
                                  ["c": (60, "fine"), "x": (90, "cleaner")].filter { k, _ in c.contains { $0.id == k } }
                              })
        let req = TournamentRequest(projectID: "p", prompt: "Write result.txt",
                                    slots: [TournamentSlot(id: "c", harnessID: "claude"), TournamentSlot(id: "x", harnessID: "codex")])
        let run = await TournamentOrchestrator.run(req, env: env)
        #expect(probe.judgeCalls.withLock { $0 } == 1)
        #expect(Set(probe.judgeLabels.withLock { $0 }) == ["c", "x"])
        #expect(run.winnerID == "x")
        #expect(run.ranked.map(\.id) == ["x", "c"])
        #expect(run.ranked.first?.judgeNotes == "cleaner")
        #expect(probe.maxInSlot.withLock { $0 } == 1)
        #expect(run.cleanedWorktrees.count == 1)
    }

    @Test func conflictMarkersFailBeforeAnyBuildSlotIsTaken() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let probe = Probe()
        let env = environment(workspace: workspace(), root: root, probe: probe,
                              harness: { _, _ in "good\n<<<<<<< HEAD\nx\n>>>>>>> other\n" }, judge: { _ in [:] })
        let req = TournamentRequest(projectID: "p", prompt: "t",
                                    slots: [TournamentSlot(id: "c", harnessID: "claude"), TournamentSlot(id: "x", harnessID: "codex")])
        let run = await TournamentOrchestrator.run(req, env: env)
        #expect(probe.slots.withLock { $0 } == 0)
        #expect(run.winnerID == nil)
        #expect(probe.judgeCalls.withLock { $0 } == 0)
        #expect(run.cleanedWorktrees.count == 2)
    }
}
