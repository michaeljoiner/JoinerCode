import Foundation

/// Thin git/gh command helper over a `ShellRunner`.
public struct Git: Sendable {
    public let runner: any ShellRunner
    public init(runner: any ShellRunner) { self.runner = runner }

    public func run(_ args: [String], cwd: String, timeout: TimeInterval = 60) async throws -> ShellResult {
        try await runner.run("git", args, cwd: cwd, stdin: nil, timeout: timeout)
    }

    /// Stdout of a successful command; throws on a nonzero exit.
    public func out(_ args: [String], cwd: String) async throws -> String {
        let r = try await run(args, cwd: cwd)
        guard r.ok else {
            throw WorkspaceError.commandFailed(command: "git " + args.prefix(3).joined(separator: " "),
                                               message: r.err.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return r.out
    }

    public func gh(_ args: [String], cwd: String) async throws -> ShellResult {
        try await runner.run("gh", args, cwd: cwd, stdin: nil, timeout: 120)
    }

    public func isRepo(_ cwd: String) async -> Bool {
        guard let r = try? await run(["rev-parse", "--is-inside-work-tree"], cwd: cwd) else { return false }
        return r.ok && r.out.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    public func toplevel(_ cwd: String) async -> String? {
        guard let r = try? await run(["rev-parse", "--show-toplevel"], cwd: cwd), r.ok else { return nil }
        let s = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// Absolute path of the shared .git directory (works from linked worktrees).
    public func commonDir(_ cwd: String) async -> String? {
        guard let r = try? await run(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: cwd), r.ok else { return nil }
        let s = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
