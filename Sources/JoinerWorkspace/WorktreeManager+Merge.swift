import Foundation
import JoinerProtocol

/// What `WorktreeManager.mergeBranch` did.
public struct WorktreeMergeOutcome: Sendable, Equatable {
    public var merged: Bool
    /// The branch the work went into. Nil when nothing was merged.
    public var target: String?
    public var note: String
    public init(merged: Bool, target: String? = nil, note: String) { self.merged = merged; self.target = target; self.note = note }
}

extension WorktreeManager {
    /// Throws the worktree away together with its branch. For work nobody wants (a tournament loser).
    public func discard(_ wt: WorktreeInfo, rootPath: String) async {
        let top = await git.toplevel(rootPath) ?? rootPath
        try? await remove(wt, rootPath: rootPath, force: true)
        // `remove` keeps a branch with unmerged commits; this one is not wanted.
        _ = try? await git.run(["branch", "-D", wt.branch], cwd: top)
        _ = try? await git.run(["worktree", "prune"], cwd: top)
    }

    /// Merges a worktree's branch into the branch the project's own checkout is on. Never forces:
    /// it refuses on a dirty or detached base checkout and on conflicts, and leaves the base as it was.
    /// Uncommitted work in the worktree is committed on its branch first.
    public func mergeBranch(_ wt: WorktreeInfo, rootPath: String, message: String) async -> WorktreeMergeOutcome {
        func refuse(_ why: String) -> WorktreeMergeOutcome { WorktreeMergeOutcome(merged: false, note: why) }
        guard let top = await git.toplevel(rootPath) else { return refuse("The project folder is not a git repository.") }
        // A machine with no git identity still gets a commit, as JoinerCode.
        let configured = (try? await git.run(["config", "user.email"], cwd: top))?.out.trimmed.isEmpty == false
        let ident = configured ? [] : ["-c", "user.name=JoinerCode", "-c", "user.email=joinercode@localhost"]
        guard let head = try? await git.run(["symbolic-ref", "--short", "-q", "HEAD"], cwd: top), head.ok, !head.out.trimmed.isEmpty else {
            return refuse("The project checkout is not on a branch. Switch it to the branch you want to merge into.")
        }
        let target = head.out.trimmed
        guard let dirty = try? await git.run(["status", "--porcelain", "--untracked-files=no"], cwd: top), dirty.ok else {
            return refuse("Could not read the project checkout's state.")
        }
        guard dirty.out.trimmed.isEmpty else {
            return refuse("The project checkout has uncommitted changes. Commit or stash them, then merge again.")
        }
        guard FileManager.default.fileExists(atPath: wt.path),
              let ref = try? await git.run(["rev-parse", "--verify", "-q", "refs/heads/" + wt.branch], cwd: top), ref.ok else {
            return refuse("The branch \(wt.branch) is gone, so there is nothing to merge.")
        }
        // Agents leave their work uncommitted; the branch has to carry it.
        if let st = try? await git.run(["status", "--porcelain"], cwd: wt.path), st.ok, !st.out.trimmed.isEmpty {
            _ = try? await git.run(["add", "-A"], cwd: wt.path)
            let c = try? await git.run(ident + ["commit", "-q", "-m", message], cwd: wt.path)
            if c?.ok != true { return refuse("Could not commit the candidate's changes: " + (c?.err.trimmed ?? "git failed")) }
        }
        if let n = try? await git.run(["rev-list", "--count", "HEAD..\(wt.branch)"], cwd: top), n.ok, Int(n.out.trimmed) == 0 {
            return WorktreeMergeOutcome(merged: true, target: target, note: "\(wt.branch) has nothing that \(target) lacks.")
        }
        // In-memory trial first: it never touches the index or the working tree.
        if let trial = try? await git.run(["merge-tree", "--write-tree", "--name-only", "--no-messages", "HEAD", wt.branch], cwd: top),
           trial.exitCode == 1 {
            var paths: [String] = []
            for line in trial.out.split(separator: "\n", omittingEmptySubsequences: false).dropFirst() {
                if line.isEmpty { break }
                paths.append(String(line))
            }
            let shown = paths.prefix(5).joined(separator: ", ")
            return refuse("\(wt.branch) conflicts with \(target)" + (shown.isEmpty ? "." : " in " + shown + (paths.count > 5 ? " and more." : ".")))
        }
        let m = try? await git.run(ident + ["merge", "--no-ff", "-m", message, wt.branch], cwd: top, timeout: 120)
        guard m?.ok == true else {
            _ = try? await git.run(["merge", "--abort"], cwd: top)
            return refuse("The merge did not go through and was undone: " + String((m?.err.trimmed ?? "git failed").prefix(300)))
        }
        return WorktreeMergeOutcome(merged: true, target: target, note: "Merged \(wt.branch) into \(target).")
    }
}
