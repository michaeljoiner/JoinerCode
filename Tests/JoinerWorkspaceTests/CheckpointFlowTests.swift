import Foundation
import Testing
@testable import JoinerWorkspace

@Suite(.serialized) struct CheckpointFlowTests {
    @Test func listDiffRestoreRefusalAndSuccess() async throws {
        let dir = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = TurnCheckpointStore(git: Git(runner: realRunner))

        write(dir + "/a.txt", "one\ntwo\nthree\n")
        write(dir + "/new1.txt", "made in turn 1\n")
        let cp1 = try await store.capture(cwd: dir, sessionID: "s1", turn: 1)
        write(dir + "/a.txt", "one\nTWO\nthree\n")
        write(dir + "/new2.txt", "made in turn 2\n")
        let cp2 = try await store.capture(cwd: dir, sessionID: "s1", turn: 2)
        // Another session's checkpoint must never show up or be reachable.
        _ = try await store.capture(cwd: dir, sessionID: "other", turn: 1)

        // list with stats
        let rows = try await store.listWithStats(cwd: dir, sessionID: "s1")
        #expect(rows.map(\.checkpoint.turn) == [1, 2])
        #expect(rows[0].files == 2 && (rows[0].additions ?? 0) >= 2)
        #expect(rows[1].files == 2 && rows[1].deletions == 1)

        // diff: turn 2 against turn 1, HEAD against checkpoint, and the live working tree
        let turn2 = try await store.diffText(cwd: dir, sessionID: "s1", fromRef: cp1.refName, toRef: cp2.refName)
        #expect(turn2.diff.contains("+TWO") && turn2.diff.contains("new2.txt") && !turn2.truncated)
        let sinceHead = try await store.diffText(cwd: dir, sessionID: "s1", fromRef: "HEAD", toRef: nil)
        #expect(sinceHead.diff.contains("new1.txt") && sinceHead.diff.contains("new2.txt"))
        write(dir + "/live.txt", "typed just now\n")
        let live = try await store.diffText(cwd: dir, sessionID: "s1", fromRef: cp2.refName, toRef: nil)
        #expect(live.diff.contains("live.txt") && !live.diff.contains("new2.txt"))

        // size cap cuts on a line boundary and says so
        let capped = try await store.diffText(cwd: dir, sessionID: "s1", fromRef: "HEAD", toRef: cp2.refName, maxBytes: 60)
        #expect(capped.truncated && capped.diff.utf8.count <= 60)

        // refs from another session or free-form input are refused
        let other = TurnCheckpointStore.refName(sessionID: "other", turn: 1)
        await #expect(throws: WorkspaceError.self) {
            _ = try await store.diffText(cwd: dir, sessionID: "s1", fromRef: other, toRef: nil)
        }
        await #expect(throws: WorkspaceError.self) {
            _ = try await store.checkpoint(cwd: dir, sessionID: "s1", refName: "refs/heads/main")
        }

        // refusal leaves every file alone
        await #expect(throws: WorkspaceError.self) {
            try await store.restore(cwd: dir, checkpoint: cp1, conversationRollbackSupported: false)
        }
        #expect(FileManager.default.fileExists(atPath: dir + "/new2.txt"))
        #expect((try String(contentsOfFile: dir + "/a.txt", encoding: .utf8)) == "one\nTWO\nthree\n")

        // success: files return to turn 1, files made later are removed, the real index stays clean
        let removed = try await store.restore(cwd: dir, checkpoint: cp1, conversationRollbackSupported: true)
        #expect(removed == 2)
        #expect((try String(contentsOfFile: dir + "/a.txt", encoding: .utf8)) == "one\ntwo\nthree\n")
        #expect(FileManager.default.fileExists(atPath: dir + "/new1.txt"))
        #expect(!FileManager.default.fileExists(atPath: dir + "/new2.txt"))
        #expect(!FileManager.default.fileExists(atPath: dir + "/live.txt"))
        let staged = await sh(dir, "diff", "--cached", "--name-only")
        #expect(staged.isEmpty)

        // the pre-rewind state is kept in one bounded ref so the rewind can be undone
        let saved = await sh(dir, "for-each-ref", "refs/joiner/restore/")
        #expect(saved.contains("refs/joiner/restore/s1"))
        let tree = await sh(dir, "ls-tree", "-r", "--name-only", "refs/joiner/restore/s1")
        #expect(tree.contains("new2.txt") && tree.contains("live.txt"))
    }
}
