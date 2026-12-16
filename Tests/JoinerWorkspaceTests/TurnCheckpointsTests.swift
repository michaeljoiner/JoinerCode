import Foundation
import Testing
@testable import JoinerWorkspace

@Suite struct TurnCheckpointsTests {
    private func makeRepo() async throws -> (URL, Git, TurnCheckpointStore) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc-cp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let runner = ProcessShellRunner { "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" }
        let git = Git(runner: runner)
        _ = try await git.out(["init", "-q"], cwd: dir.path)
        _ = try await git.out(["config", "user.name", "Test"], cwd: dir.path)
        _ = try await git.out(["config", "user.email", "test@example.com"], cwd: dir.path)
        try Data("v0\n".utf8).write(to: dir.appending(path: "a.txt"))
        try Data("ignored.bin\n".utf8).write(to: dir.appending(path: ".gitignore"))
        _ = try await git.out(["add", "."], cwd: dir.path)
        _ = try await git.out(["commit", "-q", "-m", "init"], cwd: dir.path)
        return (dir, git, TurnCheckpointStore(git: git))
    }

    @Test func captureDiffRestoreSafetyAndBoundedGC() async throws {
        let (dir, git, store) = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Turn 1: modify tracked file, create small untracked file, create ignored file, create oversized (>1 KB cap in test) file.
        try Data("v1\n".utf8).write(to: dir.appending(path: "a.txt"))
        try Data("hello\n".utf8).write(to: dir.appending(path: "new.txt"))
        try Data("secret\n".utf8).write(to: dir.appending(path: "ignored.bin"))
        try Data(repeating: 0x41, count: 4096).write(to: dir.appending(path: "big.dat"))

        let clock = ContinuousClock()
        let t0 = clock.now
        let cp1 = try await store.capture(cwd: dir.path, sessionID: "sess-1", turn: 1, maxUntrackedBytes: 1024)
        let elapsed = clock.now - t0
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[PERF] TurnCheckpointStore.capture: %.2f ms", ms))

        // Verify real git index was NOT touched (`git diff --cached` is empty!).
        let staged = try await git.out(["diff", "--cached"], cwd: dir.path)
        #expect(staged.isEmpty)

        // Turn 2: edit a.txt again.
        try Data("v2\n".utf8).write(to: dir.appending(path: "a.txt"))
        let cp2 = try await store.capture(cwd: dir.path, sessionID: "sess-1", turn: 2, maxUntrackedBytes: 1024)

        let patch = try await store.diff(cwd: dir.path, from: cp1, to: cp2)
        #expect(patch.contains("-v1") && patch.contains("+v2"))
        #expect(!patch.contains("big.dat") && !patch.contains("ignored.bin"))

        // Safe restore MUST refuse if conversation rollback is not supported.
        await #expect(throws: WorkspaceError.self) {
            try await store.restore(cwd: dir.path, checkpoint: cp1, conversationRollbackSupported: false)
        }
        #expect((try String(contentsOf: dir.appending(path: "a.txt"), encoding: .utf8)) == "v2\n")

        // When supported, restore cleanly reverts tracked file to turn 1.
        try await store.restore(cwd: dir.path, checkpoint: cp1, conversationRollbackSupported: true)
        #expect((try String(contentsOf: dir.appending(path: "a.txt"), encoding: .utf8)) == "v1\n")

        // Turn 3 + bounded GC keeping only 2 checkpoints per session.
        _ = try await store.capture(cwd: dir.path, sessionID: "sess-1", turn: 3, maxUntrackedBytes: 1024)
        let report = try await store.prune(cwd: dir.path, maxAgeDays: 30, maxPerSession: 2, maxTotal: 10)
        #expect(report.inspected == 3 && report.deleted == 1 && report.kept == 2)
        let remaining = try await store.list(cwd: dir.path, sessionID: "sess-1")
        #expect(remaining.map(\.turn) == [2, 3])
    }
}
