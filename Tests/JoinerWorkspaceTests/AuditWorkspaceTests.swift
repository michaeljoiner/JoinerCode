import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

/// Audit 2026-11-09, coordination-workspace lane: worktrees, repo locks, diffs, globs, instruction reads,
/// lint fixes and the process runner.
@Suite struct AuditWorkspaceTests {
    let mgr = WorktreeManager(git: Git(runner: realRunner))

    // MARK: Repo locks and worktrees

    actor Peak {
        var now = 0, peak = 0
        func enter() { now += 1; peak = max(peak, now) }
        func leave() { now -= 1 }
    }

    @Test func repoLockRunsOneHolderAtATimePerKey() async throws {
        let locks = RepoLocks()
        let peak = Peak()
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<8 {
                g.addTask {
                    await locks.withLock("repo") {
                        await peak.enter()
                        try? await Task.sleep(for: .milliseconds(5))
                        await peak.leave()
                    }
                }
            }
        }
        #expect(await peak.peak == 1)
    }

    @Test func repoLockReleasesOnThrow() async throws {
        let locks = RepoLocks()
        struct Boom: Error {}
        await #expect(throws: Boom.self) { try await locks.withLock("k") { () async throws -> Int in throw Boom() } }
        // Would hang forever if the throw had kept the lock.
        let v = await locks.withLock("k") { 7 }
        #expect(v == 7)
    }

    @Test func parallelCreatesWithOneTitleAllSucceedWithDistinctNames() async throws {
        let root = await makeRepo()
        let m = mgr
        let made = try await withThrowingTaskGroup(of: WorktreeInfo?.self) { g in
            for i in 0..<4 { g.addTask { try await m.create(rootPath: root, sessionID: "sess\(i)abcd", title: "Same Title") } }
            var out: [WorktreeInfo] = []
            for try await w in g { if let w { out.append(w) } }
            return out
        }
        #expect(made.count == 4)
        #expect(Set(made.map(\.path)).count == 4)
        #expect(Set(made.map(\.branch)).count == 4)
        for w in made { #expect(FileManager.default.fileExists(atPath: w.path + "/a.txt")) }
    }

    @Test func createSkipsABranchNameTakenOutsideJoinerCode() async throws {
        let root = await makeRepo()
        await sh(root, "branch", "joiner/taken")
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "zz99", title: "Taken"))
        #expect(wt.branch != "joiner/taken")
        #expect(wt.branch.hasPrefix("joiner/taken-"))
    }

    @Test func repoInfoIsOneCallAndNilWithoutCommits() async throws {
        let root = await makeRepo()
        let info = try #require(await mgr.repoInfo(root + "/"))
        #expect(info.top == root)
        #expect(info.commonDir == root + "/.git")
        #expect(info.head.count == 40)
        let empty = tempDir("empty")
        await sh(empty, "init", "-q")
        #expect(await mgr.repoInfo(empty) == nil)
    }

    @Test func includePathspecsCoverFoldersAndUnanchoredNames() {
        let specs = WorktreeManager.pathspecs(forIncludePatterns: [".env", "config/local.json", "# note", "!skip", "cache/"])
        #expect(specs.contains(":(glob)**/.env"))
        #expect(specs.contains(":(glob)config/local.json"))
        #expect(specs.contains(":(glob)**/cache/**"))
        #expect(!specs.contains { $0.contains("skip") || $0.contains("note") })
    }

    // MARK: Diffs

    @Test func diffAgainstAMovingBaseShowsNoPhantomChanges() async throws {
        let root = await makeRepo()
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "base1", title: "Moving"))
        write(wt.path + "/a.txt", "one\ntwo\nthree\n")
        // The base branch moves on (what a fetch does to origin/main).
        write(root + "/upstream.txt", "new upstream file\n")
        await sh(root, "add", ".")
        await sh(root, "commit", "-q", "-m", "upstream")
        let diff = GitDiff(git: Git(runner: realRunner))
        let changes = try await diff.list(cwd: wt.path, base: "main")
        #expect(changes.map(\.path) == ["a.txt"])
        let summary = try #require(await diff.summary(cwd: wt.path, base: "main"))
        #expect(summary.filesChanged == 1 && summary.insertions == 1 && summary.deletions == 0)
    }

    @Test func fileDiffTreatsBracketsLiterally() async throws {
        let root = await makeRepo()
        write(root + "/a[1].txt", "x\n")
        write(root + "/a1.txt", "y\n")
        await sh(root, "add", ".")
        await sh(root, "commit", "-q", "-m", "two")
        write(root + "/a1.txt", "changed\n")
        // As a pattern, `a[1].txt` would select a1.txt.
        let d = try await GitDiff(git: Git(runner: realRunner)).fileDiff(cwd: root, base: "HEAD", path: "a[1].txt")
        #expect(!d.contains("changed"))
    }

    // MARK: Globs

    @Test func bracketNegationAndInvalidPatterns() {
        let m = GlobMatcher(patterns: ["file[!ab].txt"])
        #expect(m.matches("filec.txt"))
        #expect(!m.matches("filea.txt"))
        #expect(GlobMatcher(patterns: ["# comment", ""]).invalidPatterns.isEmpty)
    }

    // MARK: Instruction files

    @Test func readRefusesFifosAndDevicesAndCapsSize() throws {
        let dir = tempDir("fifo")
        let fifo = dir + "/pipe.md"
        #expect(mkfifo(fifo, 0o600) == 0)
        // Without the regular-file check, this read would block forever.
        #expect(InstructionText.read(fifo) == nil)
        #expect(!InstructionText.exists(fifo))
        #expect(InstructionText.read("/dev/zero") == nil)
        #expect(!InstructionText.exists("/dev/zero"))
        let big = dir + "/big.md"
        try Data(repeating: 0x61, count: InstructionText.maxReadBytes + 10).write(to: URL(fileURLWithPath: big))
        #expect(InstructionText.read(big)?.utf8.count == InstructionText.maxReadBytes)
    }

    @Test func removeLineFixRefusesAChangedLine() async throws {
        let root = await makeRepo()
        let path = root + "/CLAUDE.md"
        write(path, "keep\nSee `missing/file.swift`.\nlast\n")
        let linter = InstructionLinter(git: Git(runner: realRunner), home: tempDir("home"))
        let hash = InstructionLinter.lineHash("See `missing/file.swift`.")
        // The file changed after the check: line 2 is now something else.
        write(path, "keep\nimportant rule\nlast\n")
        #expect(throws: WorkspaceError.self) { try linter.apply(project: project(root), fixID: "remove-line:2@\(hash):\(path)") }
        // A fix id with no hash (the old format) is refused too.
        #expect(throws: WorkspaceError.self) { try linter.apply(project: project(root), fixID: "remove-line:2:\(path)") }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep\nimportant rule\nlast\n")
        // Unchanged: removed.
        try linter.apply(project: project(root), fixID: "remove-line:2@\(InstructionLinter.lineHash("important rule")):\(path)")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep\nlast\n")
    }

    // MARK: Process runner

    @Test func timeoutKillsTheGroupEvenWhenAGrandchildHoldsThePipe() async throws {
        let start = Date()
        let r = try await realRunner.run("sh", ["-c", "sleep 30 & sleep 30"], cwd: nil, stdin: nil, timeout: 0.5)
        #expect(r.timedOut)
        #expect(!r.ok)
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func runnerPassesStdinAndReportsMissingTools() async throws {
        let r = try await realRunner.run("cat", [], cwd: nil, stdin: Data("hello".utf8), timeout: 10)
        #expect(r.ok && r.out == "hello")
        await #expect(throws: WorkspaceError.self) { _ = try await realRunner.run("no-such-tool-xyz", []) }
    }
}
