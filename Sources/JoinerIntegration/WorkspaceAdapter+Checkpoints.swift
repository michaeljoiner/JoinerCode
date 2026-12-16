import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerWorkspace

/// Per-turn checkpoints for the daemon's checkpoint commands (`Daemon+Checkpoints.swift`).
extension WorkspaceAdapter: CheckpointWorkspace {
    func turnCheckpoints(cwd: String, sessionID: SessionID) async throws -> [TurnCheckpointSummary] {
        try await workspace.checkpoints.listWithStats(cwd: cwd, sessionID: sessionID).map { e in
            let cp = e.checkpoint
            return TurnCheckpointSummary(sessionID: cp.sessionID, turn: cp.turn, refName: cp.refName, commitSHA: cp.commitSHA,
                                         treeSHA: cp.treeSHA, createdAt: cp.createdAt,
                                         filesChanged: e.files, additions: e.additions, deletions: e.deletions)
        }
    }

    func checkpointDiff(cwd: String, sessionID: SessionID, fromRef: String, toRef: String?) async throws -> CheckpointDiffReply {
        let r = try await workspace.checkpoints.diffText(cwd: cwd, sessionID: sessionID, fromRef: fromRef, toRef: toRef)
        return CheckpointDiffReply(diff: r.diff, truncated: r.truncated ? true : nil)
    }

    func restoreTurnCheckpoint(cwd: String, sessionID: SessionID, refName: String,
                               conversationRollbackSupported: Bool) async throws -> Int {
        let store = workspace.checkpoints
        let cp = try await store.checkpoint(cwd: cwd, sessionID: sessionID, refName: refName)
        return try await store.restore(cwd: cwd, checkpoint: cp, conversationRollbackSupported: conversationRollbackSupported)
    }
}
