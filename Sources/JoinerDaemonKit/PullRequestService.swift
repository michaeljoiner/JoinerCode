import Foundation
import JoinerProtocol

/// Pull request upkeep beyond `WorkspaceService`: review comments, dirty checks and cleanup after a
/// merge. The daemon uses it when its `WorkspaceService` also adopts this protocol; without it those
/// features answer "not available".
public protocol PullRequestService: Sendable {
    /// Reviews and comments on the branch's PR as one message for the agent. Nil when there is nothing.
    func reviewComments(cwd: String, branch: String) async throws -> String?
    /// Uncommitted or untracked work in the worktree. Nil when git can't tell.
    func worktreeIsDirty(_ worktree: WorktreeInfo) async -> Bool?
    /// The branch was pushed (has an upstream), so a PR may exist for it.
    func branchIsPushed(cwd: String, branch: String) async -> Bool
    /// Removes the worktree and its local branch after the PR merged. Throws when it has uncommitted
    /// work, unless `discardChanges`.
    func removeMergedWorktree(_ worktree: WorktreeInfo, project: Project, discardChanges: Bool) async throws
}
