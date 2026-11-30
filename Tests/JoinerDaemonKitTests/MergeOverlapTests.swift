import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A workspace whose worktrees are plain folders and whose in-memory merges are scripted per branch pair.
final class FakeMergeWorkspace: WorkspaceService, MergeOverlapService, @unchecked Sendable {
    private let lock = NSLock()
    private var _conflicts: [String: [String]] = [:]
    private var _calls: [String] = []
    let root: String
    init(root: String) { self.root = root }

    func setConflict(_ a: String, _ b: String, _ paths: [String]?) {
        lock.withLock { _conflicts[[a, b].sorted().joined(separator: "+")] = paths }
    }
    var calls: [String] { lock.withLock { _calls } }

    func mergeConflicts(cwd: String, ours: String, theirs: String) async -> [String]? {
        lock.withLock {
            _calls.append(ours + "+" + theirs)
            return _conflicts[[ours, theirs].sorted().joined(separator: "+")] ?? []
        }
    }

    func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo? {
        let path = root + "/wt-\(title)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return WorktreeInfo(path: path, branch: "joiner/\(title)", baseRef: "origin/main")
    }
    func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws {}
    func changeSummary(cwd: String, base: String?) async -> ChangeSummary? { nil }
    func listChanges(cwd: String, base: String?) async throws -> [FileChange] { [] }
    func fileDiff(cwd: String, base: String?, path: String) async throws -> String { "" }
    func prStatus(cwd: String, branch: String) async -> PRStatus? { nil }
    func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? { nil }
    func failingChecksLog(cwd: String, branch: String) async -> String? { nil }
    func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack {
        InstructionStack(projectID: project.id, harnessID: harnessID, accountID: account?.id, sources: [], launchTokens: 0)
    }
    func lintInstructions(project: Project) async -> [LintFinding] { [] }
    func applyLintFix(project: Project, fixID: String) async throws {}
}

@Suite(.serialized) struct MergeOverlapTests {
    struct Setup { let d: Daemon; let ws: FakeMergeWorkspace; let project: Project; let shop: Session; let mowers: Session }

    func newSession(_ c: TestClient, _ req: NewSessionRequest) -> Session? {
        let id = UUID().uuidString
        c.send(.newSession(req), id: id)
        var session: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, s.title == req.title { session = s }
            if case .reply(let rid, _, _, _) = e, rid == id { return true }
            return false
        }
        return session
    }

    func setUp() throws -> Setup {
        let dir = FileManager.default.temporaryDirectory.appending(path: "merge\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ws = FakeMergeWorkspace(root: dir.path)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, workspace: ws,
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        let project = Project(name: "Mow", kind: .other, rootPath: dir.path)
        let c = try TestClient(path: sock.path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        c.send(.upsertProject(project))
        _ = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "claude", title: "Coordinator",
                                                         role: .coordinator)))
        let shop = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "generic", title: "shop",
                                                                useWorktree: true)))
        let mowers = try #require(newSession(c, NewSessionRequest(projectID: project.id, harnessID: "generic", title: "mowers",
                                                                  useWorktree: true)))
        return Setup(d: d, ws: ws, project: project, shop: shop, mowers: mowers)
    }

    func stop(_ s: Setup, _ sid: SessionID) {
        s.d.queue.sync { s.d.coordinationHook(event: "Stop", payload: Data("{}".utf8), sessionID: sid) }
    }

    func waitChecked(_ s: Setup, _ sid: SessionID) {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            let done = s.d.queue.sync { !s.d.coord.extras.mergeChecking.contains(sid) && s.d.coord.extras.mergeCheckedAt[sid] != nil }
            if done { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    func mergeEvents(_ s: Setup) -> [DigestEvent] {
        s.d.queue.sync { s.d.coord.digests[s.project.id]?.events.filter { $0.key.hasPrefix("merge:") } ?? [] }
    }

    @Test func turnEndRecordsConflictsWithAnotherWorkerAndTellsTheCoordinatorOnce() throws {
        let s = try setUp(); defer { s.d.stop() }
        s.ws.setConflict("joiner/shop", "joiner/mowers", ["Sources/Foo.swift"])
        stop(s, s.shop.id)
        waitChecked(s, s.shop.id)
        #expect(Set(s.ws.calls) == ["joiner/shop+origin/main", "joiner/shop+joiner/mowers"])
        // Beside the claims, from either side of the pair.
        #expect(s.d.queue.sync { s.d.mergeOverlapText(for: s.shop.id) } == "Sources/Foo.swift with mowers")
        #expect(s.d.queue.sync { s.d.mergeOverlapText(for: s.mowers.id) } == "Sources/Foo.swift with shop")
        let events = mergeEvents(s)
        #expect(events.count == 1)
        var digest = DigestCoalescer()
        for e in events { _ = digest.add(e) }
        #expect(digest.drain()?.contains("- shop and mowers both changed Sources/Foo.swift; merging will conflict") == true)
        #expect(!DigestCoalescer.isActionable(try #require(events.first)))

        // mowers' turn ends with the same conflict: no second digest line for the same pair.
        s.d.queue.sync { s.d.coord.digests[s.project.id] = nil }
        stop(s, s.mowers.id)
        waitChecked(s, s.mowers.id)
        #expect(mergeEvents(s).isEmpty)
    }

    @Test func aConflictWithTheBaseIsNamedAndACleanMergeClearsIt() throws {
        let s = try setUp(); defer { s.d.stop() }
        s.ws.setConflict("joiner/shop", "origin/main", ["App/Shop.swift", "App/Cart.swift"])
        stop(s, s.shop.id)
        waitChecked(s, s.shop.id)
        var digest = DigestCoalescer()
        for e in mergeEvents(s) { _ = digest.add(e) }
        #expect(digest.drain()?.contains("- shop's branch and origin/main both changed App/Cart.swift, App/Shop.swift; merging will conflict") == true)
        // Rebased: the next turn end finds it clean and the entry goes.
        s.ws.setConflict("joiner/shop", "origin/main", nil)
        s.d.queue.sync { s.d.coord.extras.mergeCheckedAt[s.shop.id] = .distantPast }
        stop(s, s.shop.id)
        s.d.queue.sync { }   // the check starts on the queue
        waitChecked(s, s.shop.id)
        Thread.sleep(forTimeInterval: 0.1)
        #expect(s.d.queue.sync { s.d.mergeOverlapText(for: s.shop.id) } == nil)
    }

    @Test func turnEndsCloseTogetherCheckOnce() throws {
        let s = try setUp(); defer { s.d.stop() }
        stop(s, s.shop.id)
        waitChecked(s, s.shop.id)
        let first = s.ws.calls.count
        stop(s, s.shop.id)
        Thread.sleep(forTimeInterval: 0.1)
        #expect(s.ws.calls.count == first)
    }
}
