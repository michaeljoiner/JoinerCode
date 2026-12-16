import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

@Suite struct WorktreeMergeTests {
    let mgr = WorktreeManager(git: Git(runner: realRunner))

    private func branches(_ root: String) async -> [String] {
        await sh(root, "branch", "--format=%(refname:short)").split(separator: "\n").map(String.init)
    }

    @Test func discardRemovesTheWorktreeAndItsUnmergedBranch() async throws {
        let root = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Loser"))
        write(wt.path + "/new.txt", "work\n")
        await sh(wt.path, "add", ".")
        await sh(wt.path, "commit", "-q", "-m", "loser work")
        #expect(await branches(root).contains(wt.branch))

        await mgr.discard(wt, rootPath: root)

        #expect(!FileManager.default.fileExists(atPath: wt.path))
        #expect(!(await branches(root).contains(wt.branch)))
        #expect(!(await sh(root, "worktree", "list", "--porcelain")).contains(wt.path))
    }

    @Test func createFromAStartPointStartsThereNotAtTheBase() async throws {
        let root = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/a.txt", "changed\n")
        await sh(root, "commit", "-qam", "second")
        let second = await sh(root, "rev-parse", "HEAD").trimmed
        write(root + "/a.txt", "third\n")
        await sh(root, "commit", "-qam", "third")
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Fork", startPoint: second))
        #expect((try? String(contentsOfFile: wt.path + "/a.txt", encoding: .utf8)) == "changed\n")
        #expect(await sh(wt.path, "rev-parse", "HEAD").trimmed == second)
    }

    @Test func mergesUncommittedCandidateWorkAndLeavesACleanBase() async throws {
        let root = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Winner"))
        write(wt.path + "/result.txt", "good\n")   // never committed, like an agent's edits

        let out = await mgr.mergeBranch(wt, rootPath: root, message: "Merge winner")
        #expect(out.merged && out.target == "main")
        #expect((try? String(contentsOfFile: root + "/result.txt", encoding: .utf8)) == "good\n")
        #expect(await sh(root, "status", "--porcelain").trimmed.isEmpty)
        // A second merge has nothing left to bring in.
        let again = await mgr.mergeBranch(wt, rootPath: root, message: "Merge winner")
        #expect(again.merged)
    }

    @Test func refusesADirtyBaseCheckout() async throws {
        let root = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Winner"))
        write(wt.path + "/result.txt", "good\n")
        write(root + "/a.txt", "edited by hand\n")

        let out = await mgr.mergeBranch(wt, rootPath: root, message: "m")
        #expect(!out.merged && out.note.contains("uncommitted"))
        #expect((try? String(contentsOfFile: root + "/a.txt", encoding: .utf8)) == "edited by hand\n")
        #expect(!FileManager.default.fileExists(atPath: root + "/result.txt"))
    }

    @Test func refusesOnConflictsAndLeavesTheBaseUntouched() async throws {
        let root = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Winner"))
        write(wt.path + "/a.txt", "from the candidate\n")
        write(root + "/a.txt", "from the base\n")
        await sh(root, "commit", "-qam", "base moved")
        let before = await sh(root, "rev-parse", "HEAD").trimmed

        let out = await mgr.mergeBranch(wt, rootPath: root, message: "m")
        #expect(!out.merged && out.note.contains("conflicts") && out.note.contains("a.txt"))
        #expect(await sh(root, "rev-parse", "HEAD").trimmed == before)
        #expect(await sh(root, "status", "--porcelain").trimmed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root + "/.git/MERGE_HEAD"))
    }

    @Test func refusesADetachedBase() async throws {
        let root = await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Winner"))
        write(wt.path + "/result.txt", "good\n")
        await sh(root, "checkout", "-q", "--detach")
        let out = await mgr.mergeBranch(wt, rootPath: root, message: "m")
        #expect(!out.merged && out.note.contains("not on a branch"))
    }
}
