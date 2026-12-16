import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerWorkspace

/// Builds the daemon's `WorkspaceService`, backed by JoinerWorkspace (git, gh and instruction files).
public enum WorkspaceFactory {
    public static func make() -> any WorkspaceService {
        WorkspaceAdapter(workspace: Workspace(runner: ProcessShellRunner(pathProvider: { LoginEnvironment.cachedPATH })))
    }
}

struct WorkspaceAdapter: WorkspaceService {
    let workspace: Workspace

    func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo? {
        try await workspace.worktrees.create(rootPath: project.rootPath, sessionID: sessionID, title: title)
    }
    func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws {
        try await workspace.worktrees.remove(worktree, rootPath: project.rootPath, force: force)
    }
    func changeSummary(cwd: String, base: String?) async -> ChangeSummary? {
        await workspace.diff.summary(cwd: cwd, base: base)
    }
    func listChanges(cwd: String, base: String?) async throws -> [FileChange] {
        try await workspace.diff.list(cwd: cwd, base: base)
    }
    func fileDiff(cwd: String, base: String?, path: String) async throws -> String {
        try await workspace.diff.fileDiff(cwd: cwd, base: base, path: path)
    }
    func prStatus(cwd: String, branch: String) async -> PRStatus? {
        await workspace.github.status(cwd: cwd, branch: branch)
    }
    func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? {
        try await workspace.github.action(cwd: cwd, branch: branch, action: action, title: title, body: body)
    }
    func failingChecksLog(cwd: String, branch: String) async -> String? {
        await workspace.github.failingChecksLog(cwd: cwd, branch: branch)
    }
    func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack {
        workspace.resolver().resolve(project: project, harnessID: harnessID, account: account)
    }
    func lintInstructions(project: Project) async -> [LintFinding] {
        await workspace.linter().lint(project: project)
    }
    func applyLintFix(project: Project, fixID: String) async throws {
        try workspace.linter().apply(project: project, fixID: fixID)
    }
    func captureTurnCheckpoint(cwd: String, sessionID: SessionID, turn: Int) async {
        _ = try? await workspace.checkpoints.capture(cwd: cwd, sessionID: sessionID, turn: turn)
    }
    func highestCheckpointTurn(cwd: String, sessionID: SessionID) async -> Int {
        let all = (try? await workspace.checkpoints.list(cwd: cwd, sessionID: sessionID)) ?? []
        return all.map(\.turn).max() ?? 0
    }
    func pruneTurnCheckpoints(cwd: String) async {
        _ = try? await workspace.checkpoints.prune(cwd: cwd)
    }
}
