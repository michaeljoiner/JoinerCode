import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerWorkspace

extension WorkspaceAdapter: PullRequestService {
    func reviewComments(cwd: String, branch: String) async throws -> String? {
        try await workspace.github.reviewComments(cwd: cwd, branch: branch)
    }
    func worktreeIsDirty(_ worktree: WorktreeInfo) async -> Bool? {
        await workspace.worktrees.isDirty(worktree)
    }
    func branchIsPushed(cwd: String, branch: String) async -> Bool {
        await workspace.worktrees.hasUpstream(cwd: cwd, branch: branch)
    }
    func removeMergedWorktree(_ worktree: WorktreeInfo, project: Project, discardChanges: Bool) async throws {
        try await workspace.worktrees.removeAfterMerge(worktree, rootPath: project.rootPath, discardChanges: discardChanges)
    }
}
