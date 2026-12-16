import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// A workspace that keeps checkpoints in memory and records what was restored.
final class FakeCheckpointWorkspace: CheckpointWorkspace, @unchecked Sendable {
    private let base = DefaultWorkspaceService()
    private let lock = NSLock()
    private var _restored: [String] = []
    var restored: [String] { lock.withLock { _restored } }
    let checkpoints: [TurnCheckpointSummary]

    init(sessionID: SessionID) {
        checkpoints = (1...2).map {
            TurnCheckpointSummary(sessionID: sessionID, turn: $0, refName: "refs/joiner/turns/\(sessionID)/00000\($0)",
                                  commitSHA: "c\($0)", treeSHA: "t\($0)", filesChanged: $0, additions: 3 * $0, deletions: $0)
        }
    }

    func turnCheckpoints(cwd: String, sessionID: SessionID) async throws -> [TurnCheckpointSummary] { checkpoints }
    func checkpointDiff(cwd: String, sessionID: SessionID, fromRef: String, toRef: String?) async throws -> CheckpointDiffReply {
        CheckpointDiffReply(diff: "diff \(fromRef)..\(toRef ?? "worktree")", truncated: nil)
    }
    func restoreTurnCheckpoint(cwd: String, sessionID: SessionID, refName: String, conversationRollbackSupported: Bool) async throws -> Int {
        guard conversationRollbackSupported else { throw CheckpointCommandError("refused") }
        lock.withLock { _restored.append(refName) }
        return 1
    }

    func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo? { nil }
    func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws {}
    func changeSummary(cwd: String, base: String?) async -> ChangeSummary? { nil }
    func listChanges(cwd: String, base: String?) async throws -> [FileChange] { [] }
    func fileDiff(cwd: String, base: String?, path: String) async throws -> String { "" }
    func prStatus(cwd: String, branch: String) async -> PRStatus? { nil }
    func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? { nil }
    func failingChecksLog(cwd: String, branch: String) async -> String? { nil }
    func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack {
        await base.instructionStack(project: project, harnessID: harnessID, account: account)
    }
    func lintInstructions(project: Project) async -> [LintFinding] { [] }
    func applyLintFix(project: Project, fixID: String) async throws {}
}

@Suite(.serialized) struct CheckpointCommandsTests {
    private func reply(_ c: TestClient, _ id: String) -> (ok: Bool, error: String?, payload: String?)? {
        if case .reply(_, let ok, let err, let payload) = c.waitEvent({ if case .reply(let rid, _, _, _) = $0 { return rid == id }; return false }) {
            return (ok, err, payload)
        }
        return nil
    }

    private func start(_ ws: FakeCheckpointWorkspace?) throws -> (Daemon, TestClient, Session) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: ClosureLauncher(make: { _ in ("/bin/sleep", ["30"]) }),
                       workspace: ws ?? DefaultWorkspaceService(),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"), loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        let c = try TestClient(path: sock.path)
        let s = try #require(startSession(c))
        return (d, c, s)
    }

    @Test func listAndDiffReplyWithTheWirePayloads() throws {
        let probe = FakeCheckpointWorkspace(sessionID: "x")
        let (d, c, s) = try start(probe)
        defer { d.stop() }
        // The reply is simply what the workspace returned.
        c.send(.listCheckpoints(sessionID: s.id), id: "l")
        let l = try #require(reply(c, "l"))
        #expect(l.ok)
        let rows = try JoinerWire.decoder.decode([TurnCheckpointSummary].self, from: Data(try #require(l.payload).utf8))
        #expect(rows.map(\.turn) == [1, 2] && rows[1].additions == 6)

        c.send(.checkpointDiff(sessionID: s.id, fromRef: "HEAD", toRef: nil), id: "d")
        let diff = try #require(reply(c, "d"))
        let body = try JoinerWire.decoder.decode(CheckpointDiffReply.self, from: Data(try #require(diff.payload).utf8))
        #expect(body.diff == "diff HEAD..worktree")
    }

    @Test func restoreRefusesBeforeTouchingFilesWithoutResumeThenWorksWithIt() throws {
        let probe = FakeCheckpointWorkspace(sessionID: "x")
        let (d, c, s) = try start(probe)
        defer { d.stop() }
        c.send(.restoreCheckpoint(sessionID: s.id, refName: "refs/joiner/turns/x/000001"), id: "r1")
        let refused = try #require(reply(c, "r1"))
        #expect(!refused.ok && refused.error?.contains("roll its conversation back") == true)
        #expect(probe.restored.isEmpty)

        d.queue.sync { d.sessions[s.id]?.driverCapabilities = SessionDriverCapabilities(resume: true) }
        c.send(.restoreCheckpoint(sessionID: s.id, refName: "refs/joiner/turns/x/000009"), id: "r2")
        let missing = try #require(reply(c, "r2"))
        #expect(!missing.ok && probe.restored.isEmpty)

        c.send(.restoreCheckpoint(sessionID: s.id, refName: "refs/joiner/turns/x/000001"), id: "r3")
        let done = try #require(reply(c, "r3"))
        #expect(done.ok)
        let result = try JoinerWire.decoder.decode(CheckpointRestoreResult.self, from: Data(try #require(done.payload).utf8))
        #expect(result.filesRestored && result.conversationRolledBack == false)
        #expect(probe.restored == ["refs/joiner/turns/x/000001"])
    }

    @Test func aDaemonWithoutCheckpointSupportSaysSo() throws {
        let (d, c, s) = try start(nil)
        defer { d.stop() }
        c.send(.listCheckpoints(sessionID: s.id), id: "l")
        let r = try #require(reply(c, "l"))
        #expect(!r.ok && r.error?.contains("not available") == true)
    }

    @Test func refusalAndMessageCopy() {
        var s = Session(projectID: "p", harnessID: "generic", title: "t", cwd: "/tmp", state: .ready)
        #expect(Daemon.checkpointRestoreRefusal(for: s) != nil)
        s.driverCapabilities = SessionDriverCapabilities(resume: false)
        #expect(Daemon.checkpointRestoreRefusal(for: s) != nil)
        s.driverCapabilities = SessionDriverCapabilities(resume: true)
        #expect(Daemon.checkpointRestoreRefusal(for: s) == nil)
        s.state = .exited
        #expect(Daemon.checkpointRestoreRefusal(for: s) != nil)
        #expect(Daemon.checkpointRewindMessage(turn: 3, removedFiles: 0).contains("turn 3"))
        #expect(Daemon.checkpointRewindMessage(turn: 3, removedFiles: 2).contains("2 files you created"))
    }

    @Test func reviewCommentsFormatAsPathLineBlock() {
        let text = Daemon.reviewMessage([
            ReviewComment(path: "Sources/A.swift", line: 12, text: "Guard against nil here."),
            ReviewComment(path: "Sources/B.swift", line: 4, onOldSide: true, text: "Why was this removed?"),
        ], note: nil)
        #expect(text == """
        Review of your changes from the user:
        - Sources/A.swift:12: Guard against nil here.
        - Sources/B.swift:4 (before the change): Why was this removed?
        """)
    }
}
