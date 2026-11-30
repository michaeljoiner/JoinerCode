import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

/// PR detection, review comments and worktree cleanup after a merge. `gh` is always a fake; git is real
/// but only touches temp repos and a local bare remote.
@Suite struct PullRequestTests {
    let mgr = WorktreeManager(git: Git(runner: realRunner))

    @Test func listPrefersOpenPRAndReadsReviewFields() throws {
        let json = """
        [{"number":5,"url":"u5","state":"MERGED"},
         {"number":9,"url":"u9","state":"OPEN","isDraft":false,"reviewDecision":"CHANGES_REQUESTED","mergeable":"CONFLICTING",
          "reviews":[{"state":"CHANGES_REQUESTED"}],"comments":[{}, {}],
          "statusCheckRollup":[{"name":"build","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"ui","status":"IN_PROGRESS","conclusion":""}]}]
        """
        let pr = try #require(GitHubCLI.mapPRList(json: json))
        #expect(pr.number == 9 && pr.state == .open)
        #expect(pr.reviewDecision == "CHANGES_REQUESTED" && pr.mergeable == "CONFLICTING" && pr.reviewCount == 3)
        #expect(pr.checksPassed == 1 && pr.checksPending == 1 && !pr.isGreen)
        #expect(GitHubCLI.mapPRList(json: "[]") == nil)
        // Only a merged one: report it.
        #expect(GitHubCLI.mapPRList(json: #"[{"number":5,"url":"u5","state":"MERGED"}]"#)?.state == .merged)
    }

    @Test func greenNeedsEveryCheckDone() {
        #expect(PRStatus(number: 1, url: "u", state: .open, checksPassed: 3, checksTotal: 3, checksPending: 0).isGreen)
        #expect(!PRStatus(number: 1, url: "u", state: .open, checksPassed: 2, checksTotal: 3, checksPending: 1).isGreen)
        #expect(!PRStatus(number: 1, url: "u", state: .open).isGreen)
        #expect(!PRStatus(number: 1, url: "u", state: .open, checksPassed: 2, checksTotal: 3, failing: ["x"]).isGreen)
    }

    @Test func statusAsksForTheBranchsOwnPR() async {
        let calls = CallLog()
        let gh = GitHubCLI(git: Git(runner: FakeRunner { exe, args in
            calls.add(exe + " " + args.joined(separator: " "))
            return ShellResult(out: #"[{"number":12,"url":"u","state":"OPEN"}]"#)
        }))
        // A PR the agent opened itself is found by branch, not by number.
        #expect(await gh.status(cwd: "/", branch: "joiner/x")?.number == 12)
        let line = calls.all.first ?? ""
        #expect(line.contains("pr list --head joiner/x") && line.contains("--state all"))
    }

    @Test func reviewMessageGathersAllThreeKinds() {
        let pr = PRStatus(number: 4, url: "https://example.test/pull/4", state: .open)
        let text = GitHubCLI.reviewMessage(
            pr: pr,
            reviews: [.init(author: .init(login: "ann"), body: "Please rename this", state: "CHANGES_REQUESTED", submittedAt: nil),
                      .init(author: .init(login: "bot"), body: "", state: "COMMENTED", submittedAt: nil)],
            comments: [.init(author: .init(login: "bo"), body: "Also add a test", createdAt: nil)],
            lineComments: [.init(user: .init(login: "ann"), body: "Off by one", path: "a.swift", line: 12, originalLine: nil, createdAt: nil)])
        let t = text ?? ""
        #expect(t.contains("#4") && t.contains("@ann requested changes: Please rename this"))
        #expect(t.contains("a.swift:12 (@ann): Off by one") && t.contains("@bo commented: Also add a test"))
        #expect(!t.contains("@bot"))   // an empty comment adds nothing
        #expect(GitHubCLI.reviewMessage(pr: pr, reviews: [], comments: [], lineComments: []) == nil)
    }

    @Test func reviewMessageIsBounded() {
        let pr = PRStatus(number: 4, url: "u", state: .open)
        let many = (0..<100).map { _ in GitHubCLI.ReviewsJSON.Comment(author: .init(login: "x"), body: String(repeating: "word ", count: 80), createdAt: nil) }
        let text = GitHubCLI.reviewMessage(pr: pr, reviews: [], comments: many, lineComments: []) ?? ""
        #expect(text.utf8.count < 20 * 1024)
        #expect(text.contains("more"))
    }

    @Test func reviewCommentsThroughFakeGh() async throws {
        let gh = GitHubCLI(git: Git(runner: FakeRunner { exe, args in
            guard exe == "gh" else { return ShellResult() }
            if args.contains("list") { return ShellResult(out: #"[{"number":8,"url":"u","state":"OPEN"}]"#) }
            if args.first == "pr", args.contains("view") {
                return ShellResult(out: #"{"number":8,"reviews":[{"author":{"login":"ann"},"body":"Fix it","state":"CHANGES_REQUESTED"}],"comments":[]}"#)
            }
            if args.first == "api" { return ShellResult(out: #"[{"user":{"login":"ann"},"body":"nit","path":"b.swift","line":3}]"#) }
            return ShellResult(exitCode: 1)
        }))
        let text = try #require(try await gh.reviewComments(cwd: "/", branch: "b"))
        #expect(text.contains("Fix it") && text.contains("b.swift:3"))
        let none = GitHubCLI(git: Git(runner: FakeRunner { _, _ in ShellResult(exitCode: 1) }))
        #expect(try await none.reviewComments(cwd: "/", branch: "b") == nil)
    }

    // MARK: Worktrees

    @Test func branchPrefixFromConfig() async throws {
        let root = await makeRepo()
        write(root + "/.joiner/worktree.json", #"{"branchPrefix": "mj/agents"}"#)
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Add Thing"))
        #expect(wt.branch == "mj/agents/add-thing")
        #expect(WorktreeManager.sanitizePrefix("../bad prefix//x") == "badprefix/x/")
        #expect(WorktreeManager.sanitizePrefix("") == "joiner/")
        #expect(WorktreeManager.sanitizePrefix("///") == "joiner/")
    }

    @Test func dirtyWorktreeIsNeverRemovedAfterMerge() async throws {
        let root = await makeRepo()
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Work"))
        #expect(await mgr.isDirty(wt) == false)
        write(wt.path + "/draft.txt", "unsaved idea\n")
        #expect(await mgr.isDirty(wt) == true)
        // Gitignored files (.env copies) don't count as work.
        await #expect(throws: WorkspaceError.self) { try await mgr.removeAfterMerge(wt, rootPath: root, discardChanges: false) }
        #expect(FileManager.default.fileExists(atPath: wt.path + "/draft.txt"))
        // Asked and approved: gone, with its branch.
        try await mgr.removeAfterMerge(wt, rootPath: root, discardChanges: true)
        #expect(!FileManager.default.fileExists(atPath: wt.path))
        #expect(await sh(root, "branch", "--list", wt.branch).isEmpty)
    }

    @Test func ignoredFilesDoNotBlockCleanup() async throws {
        let root = await makeRepo()
        write(root + "/.env", "A=1\n")
        write(root + "/.worktreeinclude", ".env\n")
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Env"))
        #expect(FileManager.default.fileExists(atPath: wt.path + "/.env"))
        #expect(await mgr.isDirty(wt) == false)
        try await mgr.removeAfterMerge(wt, rootPath: root, discardChanges: false)
        #expect(!FileManager.default.fileExists(atPath: wt.path))
    }

    @Test func squashMergedBranchCleansUpEvenThoughGitCallsItUnmerged() async throws {
        let root = await makeRepo()
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Squashed"))
        write(wt.path + "/f.txt", "x\n")
        await sh(wt.path, "add", ".")
        await sh(wt.path, "commit", "-q", "-m", "work")
        // The normal removal refuses (unmerged commit); after the PR merged, the cleanup does not.
        await #expect(throws: WorkspaceError.self) { try await mgr.remove(wt, rootPath: root, force: false) }
        try await mgr.removeAfterMerge(wt, rootPath: root, discardChanges: false)
        #expect(!FileManager.default.fileExists(atPath: wt.path))
        #expect(await sh(root, "branch", "--list", wt.branch).isEmpty)
    }

    @Test func upstreamDetectionWithLocalBareRemote() async throws {
        let root = await makeRepo()
        let bare = tempDir("bare")
        await sh(bare, "init", "-q", "--bare", "-b", "main")
        await sh(root, "remote", "add", "origin", bare)
        await sh(root, "push", "-q", "-u", "origin", "main")
        let wt = try #require(try await mgr.create(rootPath: root, sessionID: "s1", title: "Push Me"))
        #expect(await mgr.hasUpstream(cwd: wt.path, branch: wt.branch) == false)
        write(wt.path + "/p.txt", "p\n")
        await sh(wt.path, "add", ".")
        await sh(wt.path, "commit", "-q", "-m", "p")
        await sh(wt.path, "push", "-q", "-u", "origin", wt.branch)
        #expect(await mgr.hasUpstream(cwd: wt.path, branch: wt.branch) == true)
    }
}
