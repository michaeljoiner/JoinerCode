import Testing
import Foundation
import Synchronization
import JoinerProtocol
import JoinerWorkspace
@testable import JoinerDaemonKit
@testable import JoinerIntegration

/// Tournament run history events, loser cleanup down to the branch, the fast check, merging the winner
/// and forking from a checkpoint, all on throwaway git repositories with fake harnesses and a fake judge.
@Suite(.serialized) struct TournamentV2Tests {
    private let scratch = "/private/tmp/claude-501/s/520650903201/scratchpad"

    private func git(_ dir: String, _ script: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func repo() throws -> String {
        let dir = scratch + "/tv2-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        _ = try git(dir, "git init -q -b main && git config user.email t@t && git config user.name t && echo base > a.txt && git add . && git commit -qm init")
        return dir
    }

    private func workspace() -> Workspace {
        Workspace(runner: ProcessShellRunner(pathProvider: { "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" }))
    }

    private func env(_ ws: Workspace, root: String, fast: String? = nil,
                     harness: @escaping @Sendable (TournamentSlot) -> String) -> TournamentEnvironment {
        TournamentEnvironment(
            createWorktree: { s, title in try await ws.worktrees.create(rootPath: root, sessionID: "t-" + s.id, title: title) },
            removeWorktree: { wt in await ws.worktrees.discard(wt, rootPath: root) },
            diff: { cwd, base in
                var out = ""
                for ch in (try? await ws.diff.list(cwd: cwd, base: base)) ?? [] {
                    out += (try? await ws.diff.fileDiff(cwd: cwd, base: base, path: ch.path)) ?? ""
                }
                return out
            },
            runHarness: { s, _, cwd in
                try? harness(s).write(toFile: cwd + "/result.txt", atomically: true, encoding: .utf8)
                return TournamentHarnessRun(elapsedSeconds: 1, costUSD: 0.3)
            },
            beginBuildSlot: { _ in "job" },
            endBuildSlot: { _ in },
            testCommand: "grep -q good result.txt", fastCheckCommand: fast,
            judge: { _, c in Dictionary(uniqueKeysWithValues: c.map { ($0.id, (score: $0.id == "a" ? 90.0 : 50.0, notes: "n")) }) })
    }

    private let request = TournamentRequest(projectID: "proj", prompt: "Write result.txt",
                                            slots: [TournamentSlot(id: "a", harnessID: "claude"), TournamentSlot(id: "b", harnessID: "codex")],
                                            maxParallel: 2)

    @Test func updatesCarryTheRunIDAndEndDone_andTheLoserBranchIsDeleted() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let updates = Mutex<[TournamentRunSummary]>([])
        let e = env(workspace(), root: root) { $0.id == "a" ? "good a" : "broken" }
        let run = await TournamentOrchestrator.run(request, env: e, runID: "run-1") { u in updates.withLock { $0.append(u) } }

        let seen = updates.withLock { $0 }
        #expect(seen.first?.status == "running" && seen.first?.ranked.isEmpty == true)
        #expect(seen.contains { $0.status == "running" && $0.ranked.count == 1 })
        #expect(seen.contains { $0.status == "running" && $0.ranked.count == 2 })
        #expect(seen.last?.status == "done" && seen.last == run)
        #expect(seen.allSatisfy { $0.runID == "run-1" && $0.projectID == "proj" })
        #expect(run.winnerID == "a")

        let loser = try #require(run.ranked.first(where: { $0.id == "b" }))
        #expect(run.cleanedWorktrees == [loser.worktreePath])
        #expect(!FileManager.default.fileExists(atPath: loser.worktreePath))
        let branches = try git(root, "git branch --format='%(refname:short)'")
        #expect(!branches.contains(loser.branch), "loser branch should be gone, branches: \(branches)")
        let winner = try #require(run.ranked.first(where: { $0.id == "a" }))
        #expect(branches.contains(winner.branch))
    }

    @Test func noWinnerEndsFailed() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let e = env(workspace(), root: root) { _ in "broken" }
        let run = await TournamentOrchestrator.run(request, env: e, runID: "r")
        #expect(run.status == "failed" && run.winnerID == nil)
    }

    @Test func aFailingFastCheckStopsTheCandidateBeforeTheTestsAndTheJudge() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let e = env(workspace(), root: root, fast: "grep -q marker result.txt") { $0.id == "a" ? "good marker" : "good plain" }
        let run = await TournamentOrchestrator.run(request, env: e, runID: "r")
        #expect(run.winnerID == "a" && run.judgeInvokedCount == 0)
        let b = try #require(run.ranked.first(where: { $0.id == "b" }))
        #expect(!b.testPassed && b.testOutputTail?.contains("Fast check failed") == true)
    }

    @Test func theWinnerMergesIntoTheBaseAndItsWorktreeGoes() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let ws = workspace()
        let e = env(ws, root: root) { _ in "good" }
        let run = await TournamentOrchestrator.run(request, env: e, runID: "r")
        let winner = try #require(run.ranked.first(where: { $0.id == run.winnerID }))
        let project = Project(name: "p", kind: .other, rootPath: root)
        let result = await WorkspaceAdapter(workspace: ws).mergeTournamentBranch(
            project: project, worktree: WorktreeInfo(path: winner.worktreePath, branch: winner.branch, baseRef: "HEAD"), message: "Merge")
        #expect(result.merged && result.branch == "main", "\(result.note ?? "")")
        #expect((try? String(contentsOfFile: root + "/result.txt", encoding: .utf8)) == "good")
        #expect(!FileManager.default.fileExists(atPath: winner.worktreePath))
        #expect(try git(root, "git status --porcelain").isEmpty)
    }

    @Test func forkWorktreeStartsAtTheCheckpointFiles() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let ws = workspace()
        try "turn one\n".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        let cp = try await ws.checkpoints.capture(cwd: root, sessionID: "sess", turn: 1)
        try "turn two\n".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        _ = try await ws.checkpoints.capture(cwd: root, sessionID: "sess", turn: 2)

        let project = Project(name: "p", kind: .other, rootPath: root)
        let wt = try await WorkspaceAdapter(workspace: ws).forkWorktree(project: project, cwd: root, sessionID: "sess",
                                                                       refName: cp.refName, newSessionID: "new1", title: "Fork of x, turn 1")
        defer { Task { await ws.worktrees.discard(wt, rootPath: root) } }
        #expect((try? String(contentsOfFile: wt.path + "/a.txt", encoding: .utf8)) == "turn one\n")
        #expect(wt.branch.hasPrefix("joiner/"))
        // The original checkout is as the agent left it.
        #expect((try? String(contentsOfFile: root + "/a.txt", encoding: .utf8)) == "turn two\n")
    }
}
