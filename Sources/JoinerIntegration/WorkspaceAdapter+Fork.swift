import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerWorkspace

/// Fork from a checkpoint and tournament merge for the daemon (`Daemon+CheckpointFork.swift`,
/// `Daemon+TournamentCommands.swift`).
extension WorkspaceAdapter: CheckpointForkWorkspace, TournamentMergeWorkspace {
    func forkWorktree(project: Project, cwd: String, sessionID: SessionID, refName: String,
                      newSessionID: SessionID, title: String) async throws -> WorktreeInfo {
        let cp = try await workspace.checkpoints.checkpoint(cwd: cwd, sessionID: sessionID, refName: refName)
        guard let wt = try await workspace.worktrees.create(rootPath: project.rootPath, sessionID: newSessionID, title: title,
                                                            startPoint: cp.commitSHA) else {
            throw WorkspaceError.invalidArgument("The project is not a git repository, so there is nowhere to fork into.")
        }
        return wt
    }

    func mergeTournamentBranch(project: Project, worktree: WorktreeInfo, message: String) async -> TournamentMergeResult {
        let out = await workspace.worktrees.mergeBranch(worktree, rootPath: project.rootPath, message: message)
        guard out.merged else { return TournamentMergeResult(merged: false, branch: worktree.branch, note: out.note) }
        // The work is on the base now. A clean worktree goes; anything unexpected stays and is said.
        var note = out.note
        do {
            try await workspace.worktrees.remove(worktree, rootPath: project.rootPath, force: false)
            note += " The candidate's worktree was removed."
        } catch {
            note += " The candidate's worktree was kept: \(error)"
        }
        return TournamentMergeResult(merged: true, branch: out.target ?? worktree.branch, note: note)
    }
}
