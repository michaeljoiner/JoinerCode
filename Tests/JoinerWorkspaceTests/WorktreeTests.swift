import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

@Suite struct WorktreeTests {
    let mgr = WorktreeManager(git: Git(runner: realRunner))

    @Test func slugs() {
        #expect(WorktreeManager.slug(from: "Fix the Login Bug!!") == "fix-the-login-bug")
        #expect(WorktreeManager.slug(from: "***") == "session")
    }

    @Test func xcodeGenOnlyWhenTheProjectIsMissing() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("xcg-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        #expect(!WorktreeManager.needsXcodeGen(dir))
        fm.createFile(atPath: dir + "/project.yml", contents: Data("name: X\n".utf8))
        #expect(WorktreeManager.needsXcodeGen(dir))
        try fm.createDirectory(atPath: dir + "/X.xcodeproj", withIntermediateDirectories: true)
        #expect(!WorktreeManager.needsXcodeGen(dir))
    }

    @Test func nonRepoReturnsNil() async throws {
        let dir = tempDir("plain")
        #expect(try await mgr.create(rootPath: dir, sessionID: "s1", title: "x") == nil)
    }

    @Test func createIncludeRemove() async throws {
        let root = await makeRepo()
        write(root + "/.env", "SECRET=1\n")
        write(root + "/.worktreeinclude", ".env\n")
        write(root + "/node_modules/pkg/index.js", "x\n")
        write(root + "/.joiner/worktree.json", #"{"clone": ["node_modules"]}"#)
        write(root + "/ignored-other.log", "nope")

        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "abcd1234", title: "Add Feature"))
        #expect(wt.branch == "joiner/add-feature")
        #expect(wt.path == root + "/.joiner/worktrees/add-feature")
        #expect(FileManager.default.fileExists(atPath: wt.path + "/a.txt"))
        #expect((try? String(contentsOfFile: wt.path + "/.env", encoding: .utf8)) == "SECRET=1\n")
        #expect(FileManager.default.fileExists(atPath: wt.path + "/node_modules/pkg/index.js"))
        #expect(!FileManager.default.fileExists(atPath: wt.path + "/ignored-other.log"))
        let exclude = try String(contentsOfFile: root + "/.git/info/exclude", encoding: .utf8)
        #expect(exclude.contains(".joiner/"))
        let list = await sh(root, "worktree", "list", "--porcelain")
        #expect(list.contains("locked"))

        // Same title gets a unique slug.
        let wt2 = try #require(try await mgr.create(rootPath: root, sessionID: "abcd1234", title: "Add Feature"))
        #expect(wt2.path != wt.path)

        // Uncommitted change blocks removal.
        write(wt.path + "/new.txt", "hi\n")
        await #expect(throws: WorkspaceError.self) { try await mgr.remove(wt, rootPath: root, force: false) }
        try FileManager.default.removeItem(atPath: wt.path + "/new.txt")

        // Unmerged commit blocks removal.
        write(wt.path + "/new.txt", "hi\n")
        await sh(wt.path, "add", ".")
        await sh(wt.path, "commit", "-q", "-m", "work")
        await #expect(throws: WorkspaceError.self) { try await mgr.remove(wt, rootPath: root, force: false) }

        // Force removes the worktree but keeps the unmerged branch.
        try await mgr.remove(wt, rootPath: root, force: true)
        #expect(!FileManager.default.fileExists(atPath: wt.path))
        #expect(await sh(root, "branch", "--list", "joiner/add-feature").contains("joiner/add-feature"))

        // Clean worktree: removed with its branch.
        try await mgr.remove(wt2, rootPath: root, force: false)
        #expect(!FileManager.default.fileExists(atPath: wt2.path))
        #expect(!(await sh(root, "branch", "--list", wt2.branch)).contains(wt2.branch))
    }
}
