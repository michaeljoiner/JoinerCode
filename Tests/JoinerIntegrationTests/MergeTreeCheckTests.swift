import Testing
import Foundation
import JoinerProtocol
import JoinerWorkspace
@testable import JoinerIntegration

/// `git merge-tree --write-tree` on a real throwaway repository: two branches that both change a file.
@Suite struct MergeTreeCheckTests {
    func sh(_ dir: String, _ script: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    func repo() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appending(path: "mt\(UInt32.random(in: 0..<10_000_000))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try sh(dir, """
            git init -q -b main && git config user.email t@t && git config user.name t &&
            printf 'a\\nb\\nc\\n' > Foo.swift && echo x > Bar.swift && echo k > Keep.swift && git add . && git commit -qm init &&
            git checkout -qb shop && printf 'a\\nSHOP\\nc\\n' > Foo.swift && echo y > Bar.swift && git commit -qam shop &&
            git checkout -q main && git checkout -qb mowers && printf 'a\\nMOW\\nc\\n' > Foo.swift && echo z > Bar.swift &&
            echo n > New.swift && git add . && git commit -qm mowers &&
            git checkout -q main && git checkout -qb side && echo other > Keep.swift && git commit -qam side &&
            git checkout -q main && git worktree add -q ../\(URL(fileURLWithPath: dir).lastPathComponent)-wt shop 2>/dev/null || true
            """)
        return dir
    }

    let adapter = WorkspaceAdapter(workspace: Workspace(runner: ProcessShellRunner(pathProvider: { "/usr/bin:/bin" })))

    @Test func conflictingBranchesListTheirPaths() async throws {
        let dir = try repo()
        #expect(await adapter.mergeConflicts(cwd: dir, ours: "shop", theirs: "mowers") == ["Bar.swift", "Foo.swift"])
        #expect(await adapter.mergeConflicts(cwd: dir, ours: "shop", theirs: "side") == [])
        #expect(await adapter.mergeConflicts(cwd: dir, ours: "shop", theirs: "no-such-branch") == nil)
    }

    @Test func aLinkedWorktreeIsCheckedAndABusyOneSkipped() async throws {
        let dir = try repo()
        let wt = dir + "-wt"
        #expect(FileManager.default.fileExists(atPath: wt + "/.git"))
        #expect(await adapter.mergeConflicts(cwd: wt, ours: "shop", theirs: "mowers") == ["Bar.swift", "Foo.swift"])
        #expect(!MergeTreeCheck.gitBusy(worktree: wt))
        // git holds the index lock of that worktree (a commit running): skip.
        let gitFile = try String(contentsOfFile: wt + "/.git", encoding: .utf8)
        let gitDir = gitFile.replacingOccurrences(of: "gitdir:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        FileManager.default.createFile(atPath: gitDir + "/index.lock", contents: Data())
        #expect(MergeTreeCheck.gitBusy(worktree: wt))
        #expect(await adapter.mergeConflicts(cwd: wt, ours: "shop", theirs: "mowers") == nil)
        // Not a git checkout at all.
        #expect(MergeTreeCheck.gitBusy(worktree: FileManager.default.temporaryDirectory.path + "/nowhere"))
    }

    @Test func parsing() {
        let oid = String(repeating: "a", count: 40)
        #expect(MergeTreeCheck.parse(exitCode: 0, timedOut: false, out: oid + "\n") == [])
        #expect(MergeTreeCheck.parse(exitCode: 1, timedOut: false, out: oid + "\nA.swift\nB.swift\n\nCONFLICT (content)") == ["A.swift", "B.swift"])
        #expect(MergeTreeCheck.parse(exitCode: 1, timedOut: false, out: "") == nil)
        #expect(MergeTreeCheck.parse(exitCode: 1, timedOut: true, out: oid + "\nA.swift") == nil)
        #expect(MergeTreeCheck.parse(exitCode: 128, timedOut: false, out: oid) == nil)
    }
}
