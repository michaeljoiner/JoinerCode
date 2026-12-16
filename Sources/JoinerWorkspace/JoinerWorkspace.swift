import Foundation
import JoinerProtocol

/// Namespace marker. See WorktreeManager, GitDiff, GitHubCLI, InstructionResolver, InstructionLinter.
public enum JoinerWorkspace {}

public enum WorkspaceError: Error, CustomStringConvertible, Sendable {
    case toolMissing(String)
    case commandFailed(command: String, message: String)
    case worktreeHasWork(String)
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .toolMissing(let t): return "\(t) was not found on the login PATH."
        case .commandFailed(let c, let m): return "\(c) failed: \(m)"
        case .worktreeHasWork(let m): return m
        case .invalidArgument(let m): return m
        }
    }
}

/// Facade over the workspace pieces. The daemon-side `WorkspaceService` adapter forwards to this.
public struct Workspace: Sendable {
    public let git: Git
    public let worktrees: WorktreeManager
    public let checkpoints: TurnCheckpointStore
    public let diff: GitDiff
    public let github: GitHubCLI
    public let home: String
    public let managedClaudePath: String

    public init(runner: any ShellRunner, home: String = NSHomeDirectory(),
                managedClaudePath: String = "/Library/Application Support/ClaudeCode/CLAUDE.md") {
        let git = Git(runner: runner)
        self.git = git
        self.worktrees = WorktreeManager(git: git)
        self.checkpoints = TurnCheckpointStore(git: git)
        self.diff = GitDiff(git: git)
        self.github = GitHubCLI(git: git)
        self.home = home
        self.managedClaudePath = managedClaudePath
    }

    public func resolver() -> InstructionResolver {
        InstructionResolver(home: home, managedClaudePath: managedClaudePath)
    }

    public func linter() -> InstructionLinter {
        InstructionLinter(git: git, home: home)
    }
}
