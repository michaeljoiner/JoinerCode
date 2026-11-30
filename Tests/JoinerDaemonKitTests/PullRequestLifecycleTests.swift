import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A workspace that never touches git or GitHub. Statuses and failures are scripted.
final class FakePRWorkspace: WorkspaceService, PullRequestService, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: PRStatus?
    private var _dirty: Bool? = false
    private var _removed: [(path: String, discard: Bool)] = []
    private var _actions: [PRAction] = []
    private var _logCalls = 0
    private var _review: String? = "Review comments on your pull request #1: rename x"
    private var _mergeResult: PRStatus?
    let worktreeRoot: String

    init(worktreeRoot: String) { self.worktreeRoot = worktreeRoot }

    var status: PRStatus? { get { lock.lock(); defer { lock.unlock() }; return _status } set { lock.lock(); _status = newValue; lock.unlock() } }
    var dirty: Bool? { get { lock.lock(); defer { lock.unlock() }; return _dirty } set { lock.lock(); _dirty = newValue; lock.unlock() } }
    var mergeResult: PRStatus? { get { lock.lock(); defer { lock.unlock() }; return _mergeResult } set { lock.lock(); _mergeResult = newValue; lock.unlock() } }
    var removed: [(path: String, discard: Bool)] { lock.lock(); defer { lock.unlock() }; return _removed }
    var actions: [PRAction] { lock.lock(); defer { lock.unlock() }; return _actions }
    var logCalls: Int { lock.lock(); defer { lock.unlock() }; return _logCalls }

    func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo? {
        let path = worktreeRoot + "/wt-\(sessionID.prefix(6))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return WorktreeInfo(path: path, branch: "joiner/wt-\(sessionID.prefix(6))", baseRef: "main")
    }
    func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws {}
    func changeSummary(cwd: String, base: String?) async -> ChangeSummary? { nil }
    func listChanges(cwd: String, base: String?) async throws -> [FileChange] { [] }
    func fileDiff(cwd: String, base: String?, path: String) async throws -> String { "" }
    func prStatus(cwd: String, branch: String) async -> PRStatus? { status }
    func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? {
        lock.withLock { _actions.append(action) }
        if action == .merge, let m = mergeResult { status = m }
        return status
    }
    func failingChecksLog(cwd: String, branch: String) async -> String? {
        lock.withLock { _logCalls += 1 }
        return "step build\nerror: boom"
    }
    func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack {
        InstructionStack(projectID: project.id, harnessID: harnessID, accountID: account?.id, sources: [], launchTokens: 0)
    }
    func lintInstructions(project: Project) async -> [LintFinding] { [] }
    func applyLintFix(project: Project, fixID: String) async throws {}

    func reviewComments(cwd: String, branch: String) async throws -> String? { _review }
    func worktreeIsDirty(_ worktree: WorktreeInfo) async -> Bool? { dirty }
    func branchIsPushed(cwd: String, branch: String) async -> Bool { true }
    func removeMergedWorktree(_ worktree: WorktreeInfo, project: Project, discardChanges: Bool) async throws {
        lock.withLock { _removed.append((worktree.path, discardChanges)) }
        try? FileManager.default.removeItem(atPath: worktree.path)
    }
}

@Suite struct PullRequestLifecycleTests {
    struct Setup { let d: Daemon; let c: TestClient; let project: Project; let ws: FakePRWorkspace; let session: Session }

    func setUp(settings: ProjectPRSettings? = nil) throws -> Setup {
        let dir = FileManager.default.temporaryDirectory.appending(path: "pr\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ws = FakePRWorkspace(worktreeRoot: dir.path)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, workspace: ws,
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        var project = Project(name: "Proj", kind: .other, rootPath: dir.path)
        project.prSettings = settings
        let c = try TestClient(path: sock.path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        c.send(.upsertProject(project))
        let id = UUID().uuidString
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude", title: "Feature", useWorktree: true)), id: id)
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, s.title == "Feature" { session = s }
            if case .reply(let rid, _, _, _) = e, rid == id { return true }
            return false
        }
        return Setup(d: d, c: c, project: project, ws: ws, session: try #require(session))
    }

    func send(_ s: Setup, _ command: Command) -> (ok: Bool, error: String?) {
        let id = UUID().uuidString
        s.c.send(command, id: id)
        var out: (Bool, String?) = (false, nil)
        _ = s.c.waitEvent(timeout: 10) { e in
            guard case .reply(let rid, let ok, let error, _) = e, rid == id else { return false }
            out = (ok, error); return true
        }
        return out
    }

    func session(_ s: Setup) -> Session? { s.d.queue.sync { s.d.sessions[s.session.id] } }

    /// The open "worktree has changes" notice, if any (read from daemon state: the event may already have gone by).
    func cleanupNotice(_ s: Setup) -> Proposal? {
        s.d.queue.sync { s.d.coord.store.proposals.values.first { $0.state == .open && $0.worktreeCleanup != nil } }
    }

    @Test func refreshFindsAPRTheAgentOpened() throws {
        let s = try setUp(); defer { s.d.stop() }
        #expect(session(s)?.pr == nil)
        s.ws.status = PRStatus(number: 31, url: "https://example.test/pull/31", state: .open, checksPassed: 1, checksTotal: 2,
                               failing: [], checksPending: 1)
        #expect(send(s, .prAction(sessionID: s.session.id, action: .refresh)).ok)
        #expect(session(s)?.pr?.number == 31)
    }

    @Test func prActionsNeedAWorktree() throws {
        let s = try setUp(); defer { s.d.stop() }
        let other = UUID().uuidString
        s.c.send(.newSession(NewSessionRequest(projectID: s.project.id, harnessID: "generic", title: "Plain")), id: other)
        var plain: Session?
        _ = s.c.waitEvent { e in
            if case .sessionUpserted(let x) = e, x.title == "Plain" { plain = x }
            if case .reply(let rid, _, _, _) = e, rid == other { return true }
            return false
        }
        let r = send(s, .prAction(sessionID: try #require(plain).id, action: .create))
        #expect(!r.ok && r.error?.contains("worktree") == true)
    }

    @Test func failingChecksCanBeSentOnRequestOrAutomatically() throws {
        let manual = try setUp(); defer { manual.d.stop() }
        manual.ws.status = PRStatus(number: 2, url: "u", state: .open, checksPassed: 0, checksTotal: 1, failing: ["build"])
        _ = send(manual, .prAction(sessionID: manual.session.id, action: .refresh))
        #expect(manual.ws.logCalls == 0)   // offered in the UI, not sent
        #expect(send(manual, .prAction(sessionID: manual.session.id, action: .fixChecks)).ok)
        #expect(manual.ws.logCalls == 1)

        let auto = try setUp(settings: ProjectPRSettings(autoFixChecks: true)); defer { auto.d.stop() }
        auto.ws.status = PRStatus(number: 3, url: "u", state: .open, checksPassed: 0, checksTotal: 1, failing: ["build"])
        _ = send(auto, .prAction(sessionID: auto.session.id, action: .refresh))
        // The log tail goes out once, and the same failure isn't sent again on the next refresh.
        let deadline = Date().addingTimeInterval(5)
        while auto.ws.logCalls < 1, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(auto.ws.logCalls == 1)
        _ = send(auto, .prAction(sessionID: auto.session.id, action: .refresh))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(auto.ws.logCalls == 1)
    }

    @Test func autoMergeWhenGreenIsOptIn() throws {
        let green = PRStatus(number: 4, url: "u", state: .open, checksPassed: 3, checksTotal: 3, checksPending: 0)
        let off = try setUp(); defer { off.d.stop() }
        off.ws.status = green
        _ = send(off, .prAction(sessionID: off.session.id, action: .refresh))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!off.ws.actions.contains(.merge))

        let on = try setUp(settings: ProjectPRSettings(autoMergeWhenGreen: true, archiveAfterMerge: false)); defer { on.d.stop() }
        on.ws.status = green
        on.ws.mergeResult = PRStatus(number: 4, url: "u", state: .merged, checksPassed: 3, checksTotal: 3, checksPending: 0)
        _ = send(on, .prAction(sessionID: on.session.id, action: .refresh))
        let deadline = Date().addingTimeInterval(5)
        while session(on)?.pr?.state != .merged, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(on.ws.actions.filter { $0 == .merge }.count == 1)
        #expect(session(on)?.pr?.state == .merged)
        // Conflicts hold it back.
        let blocked = try setUp(settings: ProjectPRSettings(autoMergeWhenGreen: true)); defer { blocked.d.stop() }
        var conflicted = green; conflicted.mergeable = "CONFLICTING"
        blocked.ws.status = conflicted
        _ = send(blocked, .prAction(sessionID: blocked.session.id, action: .refresh))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!blocked.ws.actions.contains(.merge))
    }

    @Test func reviewCommentsGoToTheAgent() throws {
        let s = try setUp(); defer { s.d.stop() }
        s.ws.status = PRStatus(number: 5, url: "u", state: .open, reviewCount: 2)
        _ = send(s, .prAction(sessionID: s.session.id, action: .refresh))
        #expect(send(s, .prAction(sessionID: s.session.id, action: .sendReviewComments)).ok)
    }

    @Test func archiveAfterMergeRemovesACleanWorktreeAndClosesTheTab() throws {
        let s = try setUp(settings: ProjectPRSettings(archiveAfterMerge: false)); defer { s.d.stop() }
        // Not merged yet: refused.
        s.ws.status = PRStatus(number: 6, url: "u", state: .open)
        _ = send(s, .prAction(sessionID: s.session.id, action: .refresh))
        let early = send(s, .prAction(sessionID: s.session.id, action: .archive))
        #expect(!early.ok)
        s.ws.status = PRStatus(number: 6, url: "u", state: .merged)
        _ = send(s, .prAction(sessionID: s.session.id, action: .refresh))
        let wt = try #require(session(s)?.worktree)
        #expect(send(s, .prAction(sessionID: s.session.id, action: .archive)).ok)
        let deadline = Date().addingTimeInterval(5)
        while session(s) != nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(session(s) == nil)
        #expect(s.ws.removed.count == 1 && s.ws.removed[0].path == wt.path && s.ws.removed[0].discard == false)
    }

    @Test func aDirtyWorktreeIsKeptAndTheUserIsAsked() throws {
        let s = try setUp(settings: ProjectPRSettings(archiveAfterMerge: false)); defer { s.d.stop() }
        s.ws.dirty = true
        s.ws.status = PRStatus(number: 7, url: "u", state: .merged)
        _ = send(s, .prAction(sessionID: s.session.id, action: .refresh))
        let wt = try #require(session(s)?.worktree)
        #expect(send(s, .prAction(sessionID: s.session.id, action: .archive)).ok)
        // Nothing removed; a notice carries the worktree.
        let p = try #require(cleanupNotice(s))
        #expect(p.worktreeCleanup?.path == wt.path && p.kind == .notice && p.state == .open)
        #expect(s.ws.removed.isEmpty && session(s) != nil)
        // Asking again doesn't stack a second notice.
        #expect(send(s, .prAction(sessionID: s.session.id, action: .archive)).ok)
        let open = s.d.queue.sync { s.d.coord.store.proposals.values.filter { $0.state == .open && $0.worktreeCleanup != nil }.count }
        #expect(open == 1)
        // Approving discards the changes and removes the worktree.
        #expect(send(s, .resolveProposal(id: p.id, approve: true)).ok)
        let deadline = Date().addingTimeInterval(5)
        while s.ws.removed.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(s.ws.removed.count == 1 && s.ws.removed[0].discard == true)
        // archiveAfterMerge is off here, so the tab stays but no longer points at the removed worktree.
        Thread.sleep(forTimeInterval: 0.2)
        #expect(session(s)?.worktree == nil)
    }

    @Test func dismissingTheNoticeKeepsTheWorktree() throws {
        let s = try setUp(settings: ProjectPRSettings(archiveAfterMerge: false)); defer { s.d.stop() }
        s.ws.dirty = true
        s.ws.status = PRStatus(number: 8, url: "u", state: .merged)
        _ = send(s, .prAction(sessionID: s.session.id, action: .refresh))
        _ = send(s, .prAction(sessionID: s.session.id, action: .archive))
        let p = try #require(cleanupNotice(s))
        #expect(send(s, .resolveProposal(id: p.id, approve: false)).ok)
        #expect(s.ws.removed.isEmpty && session(s) != nil)
    }

    @Test func pushAndPRCommandsAreRecognized() {
        #expect(Daemon.isPushOrPRCommand("git push -u origin joiner/x"))
        #expect(Daemon.isPushOrPRCommand("cd app && git -C sub push"))
        #expect(Daemon.isPushOrPRCommand("gh pr create --fill"))
        #expect(Daemon.isPushOrPRCommand("gh pr merge 3 --squash"))
        #expect(!Daemon.isPushOrPRCommand("git status"))
        #expect(!Daemon.isPushOrPRCommand("gh pr view 3"))
        #expect(!Daemon.isPushOrPRCommand("echo git push"))
    }

    @Test func failingChecksMessageNamesTheJobsAndKeepsTheTail() {
        let m = Daemon.failingChecksMessage(failing: ["build", "lint"], number: 12, log: "tail line")
        #expect(m.contains("#12") && m.contains("build, lint") && m.contains("tail line"))
    }
}
