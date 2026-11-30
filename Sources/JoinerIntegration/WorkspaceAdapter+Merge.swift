import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerWorkspace

extension WorkspaceAdapter: MergeOverlapService {
    /// The longest one in-memory merge may take; it usually takes a few milliseconds.
    static let mergeCheckTimeout: TimeInterval = 10

    func mergeConflicts(cwd: String, ours: String, theirs: String) async -> [String]? {
        guard !MergeTreeCheck.gitBusy(worktree: cwd) else { return nil }
        guard let r = try? await workspace.git.run(MergeTreeCheck.arguments(ours: ours, theirs: theirs), cwd: cwd,
                                                   timeout: Self.mergeCheckTimeout) else { return nil }
        return MergeTreeCheck.parse(exitCode: r.exitCode, timedOut: r.timedOut, out: r.out)
    }
}

/// `git merge-tree --write-tree`: merges two commits in memory and lists the conflicting paths. It writes
/// only objects, never the index or the working tree, so it is safe beside an agent's own git work.
enum MergeTreeCheck {
    static func arguments(ours: String, theirs: String) -> [String] {
        ["merge-tree", "--write-tree", "--name-only", "--no-messages", ours, theirs]
    }

    /// Exit 0: clean. Exit 1 with the merged tree's id on the first line: the paths that follow conflict.
    /// Anything else (an unknown ref, a timeout) is nil.
    static func parse(exitCode: Int32, timedOut: Bool, out: String) -> [String]? {
        guard !timedOut else { return nil }
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces), isObjectID(first) else { return nil }
        if exitCode == 0 { return [] }
        guard exitCode == 1 else { return nil }
        var paths: [String] = []
        for line in lines.dropFirst() {
            if line.isEmpty { break }   // the informational messages section starts after a blank line
            if !paths.contains(line) { paths.append(line) }
        }
        return paths
    }

    static func isObjectID(_ s: String) -> Bool {
        (s.count == 40 || s.count == 64) && s.allSatisfy { $0.isHexDigit }
    }

    /// The checkout at `worktree` is not a git checkout, or git holds its index lock (a commit, rebase or
    /// checkout is running): skip this turn's check.
    static func gitBusy(worktree: String) -> Bool {
        let dotGit = worktree + "/.git"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) else { return true }
        let gitDir: String
        if isDir.boolValue {
            gitDir = dotGit
        } else {
            // A linked worktree: ".git" is a file that says "gitdir: <path>".
            guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                  let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return true }
            let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = raw.hasPrefix("/") ? raw : worktree + "/" + raw
        }
        return FileManager.default.fileExists(atPath: gitDir + "/index.lock")
    }
}
