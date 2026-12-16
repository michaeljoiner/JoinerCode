import Foundation

/// A lightweight per-turn git checkpoint stored under `refs/joiner/turns/<sessionID>/<turn>`.
/// Never touches the user's real git index or working branches, and respects `.gitignore` and file-size caps.
public struct TurnCheckpoint: Codable, Sendable, Hashable, Identifiable {
    public var id: String { refName }
    public var sessionID: String
    public var turn: Int
    public var refName: String
    public var commitSHA: String
    public var treeSHA: String
    public var createdAt: Date

    public init(sessionID: String, turn: Int, refName: String, commitSHA: String, treeSHA: String, createdAt: Date = Date()) {
        self.sessionID = sessionID; self.turn = turn; self.refName = refName
        self.commitSHA = commitSHA; self.treeSHA = treeSHA; self.createdAt = createdAt
    }
}

public struct CheckpointPruneReport: Equatable, Sendable {
    public var inspected: Int
    public var deleted: Int
    public var kept: Int
    public init(inspected: Int, deleted: Int, kept: Int) {
        self.inspected = inspected; self.deleted = deleted; self.kept = kept
    }
}

/// Manages hidden git turn checkpoints (`refs/joiner/turns/...`) with strict bounded GC so repos
/// never suffer unbounded disk bloat.
public struct TurnCheckpointStore: Sendable {
    public static let refPrefix = "refs/joiner/turns/"
    /// Untracked files above 5 MB are never swept into checkpoints (guards against DerivedData / artifacts).
    public static let defaultMaxUntrackedBytes: UInt64 = 5 * 1024 * 1024

    let git: Git
    public init(git: Git) { self.git = git }

    static func safeComponent(_ sessionID: String) -> String {
        let safe = sessionID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return safe.isEmpty ? "session" : safe
    }

    public static func refName(sessionID: String, turn: Int) -> String {
        "\(refPrefix)\(safeComponent(sessionID))/\(String(format: "%06d", max(0, turn)))"
    }

    /// Builds a tree object of the working tree (tracked edits, small non-ignored untracked files) through a
    /// throwaway index, so the repository's real index and HEAD are never touched.
    func snapshotTree(top: String, maxUntrackedBytes: UInt64) async throws -> (tree: String, head: String?) {
        let tempIndex = FileManager.default.temporaryDirectory
            .appending(path: "joiner-idx-\(UUID().uuidString)").path(percentEncoded: false)
        defer { try? FileManager.default.removeItem(atPath: tempIndex) }

        // Seed temp index from HEAD (if HEAD exists), then stage tracked edits and small non-ignored untracked files.
        let headRes = try? await git.run(["rev-parse", "--verify", "-q", "HEAD"], cwd: top)
        let headSHA = headRes.flatMap { $0.ok ? $0.out.trimmed : nil }

        if let headSHA, !headSHA.isEmpty {
            _ = try await runWithIndex(tempIndex, ["read-tree", headSHA], cwd: top)
        }
        // Stage tracked modifications and deletions.
        _ = try await runWithIndex(tempIndex, ["add", "-u"], cwd: top)

        // Stage non-ignored untracked files below the size cap.
        let untrackedRes = try await git.run(["ls-files", "--others", "--exclude-standard", "-z"], cwd: top)
        if untrackedRes.ok, !untrackedRes.stdout.isEmpty {
            let paths = untrackedRes.stdout.split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }
            let fm = FileManager.default
            var small: [String] = []
            for rel in paths {
                let full = top + "/" + rel
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let size = attrs[.size] as? NSNumber,
                   size.uint64Value <= maxUntrackedBytes {
                    small.append(rel)
                }
            }
            if !small.isEmpty {
                // Chunk paths so argv stays well below ARG_MAX.
                for chunk in stride(from: 0, to: small.count, by: 200) {
                    let slice = Array(small[chunk..<min(chunk + 200, small.count)])
                    _ = try await runWithIndex(tempIndex, ["add", "--"] + slice, cwd: top)
                }
            }
        }

        let treeRes = try await runWithIndex(tempIndex, ["write-tree"], cwd: top)
        guard treeRes.ok else { throw WorkspaceError.commandFailed(command: "git write-tree", message: treeRes.err.trimmed) }
        return (treeRes.out.trimmed, headSHA?.isEmpty == false ? headSHA : nil)
    }

    /// Captures the exact tracked + small untracked working-tree state into a hidden git ref without
    /// mutating the repository's real `.git/index` or `HEAD`.
    public func capture(cwd: String, sessionID: String, turn: Int,
                        maxUntrackedBytes: UInt64 = defaultMaxUntrackedBytes) async throws -> TurnCheckpoint {
        guard let top = await git.toplevel(cwd) else {
            throw WorkspaceError.invalidArgument("Not a git repository: \(cwd)")
        }
        let (treeSHA, headSHA) = try await snapshotTree(top: top, maxUntrackedBytes: maxUntrackedBytes)

        var commitArgs = ["commit-tree", treeSHA, "-m", "joiner checkpoint \(sessionID) turn \(turn)"]
        if let headSHA { commitArgs += ["-p", headSHA] }
        let commitRes = try await git.run(commitArgs, cwd: top)
        guard commitRes.ok else { throw WorkspaceError.commandFailed(command: "git commit-tree", message: commitRes.err.trimmed) }
        let commitSHA = commitRes.out.trimmed

        let ref = Self.refName(sessionID: sessionID, turn: turn)
        let upd = try await git.run(["update-ref", ref, commitSHA], cwd: top)
        guard upd.ok else { throw WorkspaceError.commandFailed(command: "git update-ref", message: upd.err.trimmed) }

        return TurnCheckpoint(sessionID: sessionID, turn: turn, refName: ref, commitSHA: commitSHA, treeSHA: treeSHA)
    }

    /// Lists saved checkpoints for a session (or all sessions when `sessionID == nil`), oldest first.
    public func list(cwd: String, sessionID: String? = nil) async throws -> [TurnCheckpoint] {
        guard let top = await git.toplevel(cwd) else { return [] }
        let pattern: String
        if let sid = sessionID {
            let safe = sid.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            pattern = "\(Self.refPrefix)\(safe.isEmpty ? "session" : safe)/"
        } else {
            pattern = Self.refPrefix
        }
        let r = try await git.run(["for-each-ref", "--format=%(refname)\t%(objectname)\t%(tree)\t%(committerdate:unix)", pattern], cwd: top)
        guard r.ok else { return [] }
        return r.out.split(separator: "\n").compactMap { line -> TurnCheckpoint? in
            let cols = line.split(separator: "\t").map(String.init)
            guard cols.count >= 4, cols[0].hasPrefix(Self.refPrefix) else { return nil }
            let rest = String(cols[0].dropFirst(Self.refPrefix.count))
            let parts = rest.split(separator: "/")
            guard parts.count == 2, let turn = Int(parts[1]), let ts = TimeInterval(cols[3]) else { return nil }
            return TurnCheckpoint(sessionID: String(parts[0]), turn: turn, refName: cols[0],
                                  commitSHA: cols[1], treeSHA: cols[2], createdAt: Date(timeIntervalSince1970: ts))
        }.sorted { ($0.sessionID, $0.turn) < ($1.sessionID, $1.turn) }
    }

    /// Exact unified diff between two checkpoints (or from a checkpoint to the current working tree when `to == nil`).
    public func diff(cwd: String, from: TurnCheckpoint, to: TurnCheckpoint? = nil) async throws -> String {
        guard let top = await git.toplevel(cwd) else { throw WorkspaceError.invalidArgument("Not a git repository: \(cwd)") }
        let args = to.map { ["diff", from.treeSHA, $0.treeSHA] } ?? ["diff", from.treeSHA]
        return try await git.out(args, cwd: top)
    }

    /// Restores the working tree to `checkpoint`: tracked files come back, and files the agent created after it
    /// (non-ignored, small) are removed. Refuses BEFORE touching any file if `conversationRollbackSupported`
    /// is false so filesystem state and conversation state can never drift apart. The state it replaces is
    /// saved under `refs/joiner/restore/<session>` (one ref per session, overwritten) so a rewind can be undone.
    /// Returns the number of files it deleted.
    @discardableResult
    public func restore(cwd: String, checkpoint: TurnCheckpoint, conversationRollbackSupported: Bool) async throws -> Int {
        guard conversationRollbackSupported else {
            throw WorkspaceError.invalidArgument("Refused to revert files to turn \(checkpoint.turn): this harness cannot roll back its conversation state.")
        }
        guard let top = await git.toplevel(cwd) else { throw WorkspaceError.invalidArgument("Not a git repository: \(cwd)") }

        // Save what is about to be replaced, and find files the checkpoint never had.
        let current = try await snapshotTree(top: top, maxUntrackedBytes: Self.defaultMaxUntrackedBytes)
        var commitArgs = ["commit-tree", current.tree, "-m", "joiner state before rewind to turn \(checkpoint.turn)"]
        if let head = current.head { commitArgs += ["-p", head] }
        if let saved = try? await git.run(commitArgs, cwd: top), saved.ok {
            let safe = Self.safeComponent(checkpoint.sessionID)
            _ = try? await git.run(["update-ref", "refs/joiner/restore/\(safe)", saved.out.trimmed], cwd: top)
        }
        let addedRes = try await git.run(["diff-tree", "-r", "-z", "--name-only", "--diff-filter=A", checkpoint.treeSHA, current.tree], cwd: top)

        let r = try await git.run(["checkout", checkpoint.treeSHA, "--", "."], cwd: top)
        guard r.ok else { throw WorkspaceError.commandFailed(command: "git checkout", message: r.err.trimmed) }
        // `checkout <tree>` stages the files it restores; put the index back to HEAD so a rewind leaves no staged changes.
        _ = try? await git.run(["reset", "-q"], cwd: top)

        var removed = 0
        if addedRes.ok {
            let fm = FileManager.default
            for rel in addedRes.stdout.split(separator: 0).compactMap({ String(bytes: $0, encoding: .utf8) }) {
                guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.split(separator: "/").contains("..") else { continue }
                if (try? fm.removeItem(atPath: top + "/" + rel)) != nil { removed += 1 }
            }
        }
        return removed
    }

    /// The checkpoint a ref name points at, only when it belongs to `sessionID`.
    public func checkpoint(cwd: String, sessionID: String, refName: String) async throws -> TurnCheckpoint {
        let all = try await list(cwd: cwd, sessionID: sessionID)
        guard let cp = all.first(where: { $0.refName == refName }) else {
            throw WorkspaceError.invalidArgument("No such checkpoint for this session. It may have been cleaned up.")
        }
        return cp
    }

    /// One session's checkpoints, oldest first, each with a diff stat against the checkpoint before it
    /// (the first one against the commit it was taken on).
    public func listWithStats(cwd: String, sessionID: String) async throws -> [(checkpoint: TurnCheckpoint, files: Int?, additions: Int?, deletions: Int?)] {
        let cps = try await list(cwd: cwd, sessionID: sessionID)
        guard let top = await git.toplevel(cwd) else { return [] }
        var out: [(checkpoint: TurnCheckpoint, files: Int?, additions: Int?, deletions: Int?)] = []
        var previous: String?
        for cp in cps {
            let base = previous ?? "\(cp.commitSHA)^1^{tree}"
            let stat = await numstat(top: top, from: base, to: cp.treeSHA)
            out.append((cp, stat?.files, stat?.additions, stat?.deletions))
            previous = cp.treeSHA
        }
        return out
    }

    private func numstat(top: String, from: String, to: String) async -> (files: Int, additions: Int, deletions: Int)? {
        guard let r = try? await git.run(["diff", "--numstat", "--no-ext-diff", from, to], cwd: top), r.ok else { return nil }
        var files = 0, adds = 0, dels = 0
        for line in r.out.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard cols.count == 3 else { continue }
            files += 1
            adds += Int(cols[0]) ?? 0   // binary files show "-"
            dels += Int(cols[1]) ?? 0
        }
        return (files, adds, dels)
    }

    /// Unified diff for the daemon. `fromRef` is a checkpoint ref of this session or `HEAD`. `toRef` is a checkpoint ref
    /// of this session, or nil for the working tree right now (tracked edits plus small new files, like a checkpoint).
    /// Cut at `maxBytes` on a line boundary; the flag says it was cut.
    public func diffText(cwd: String, sessionID: String, fromRef: String, toRef: String?,
                         maxBytes: Int = 2_000_000) async throws -> (diff: String, truncated: Bool) {
        guard let top = await git.toplevel(cwd) else { throw WorkspaceError.invalidArgument("Not a git repository: \(cwd)") }
        let from: String
        if fromRef == "HEAD" {
            from = "HEAD"
        } else {
            from = try await checkpoint(cwd: top, sessionID: sessionID, refName: fromRef).treeSHA
        }
        let to: String
        if let toRef {
            to = try await checkpoint(cwd: top, sessionID: sessionID, refName: toRef).treeSHA
        } else {
            to = try await snapshotTree(top: top, maxUntrackedBytes: Self.defaultMaxUntrackedBytes).tree
        }
        let text = try await git.out(["diff", "--no-color", "--no-ext-diff", from, to], cwd: top)
        guard text.utf8.count > maxBytes else { return (text, false) }
        var cut = String(decoding: Array(text.utf8.prefix(maxBytes)), as: UTF8.self)
        if let nl = cut.lastIndex(of: "\n") { cut = String(cut[..<nl]) }
        return (cut, true)
    }

    /// Bounded GC: deletes checkpoints older than `maxAgeDays`, past `maxPerSession`, or past `maxTotal`.
    public func prune(cwd: String, maxAgeDays: Double = 30, maxPerSession: Int = 100,
                      maxTotal: Int = 500, now: Date = Date()) async throws -> CheckpointPruneReport {
        guard let top = await git.toplevel(cwd) else { return CheckpointPruneReport(inspected: 0, deleted: 0, kept: 0) }
        let all = try await list(cwd: top)
        guard !all.isEmpty else { return CheckpointPruneReport(inspected: 0, deleted: 0, kept: 0) }

        let cutoff = now.addingTimeInterval(-maxAgeDays * 86_400)
        var toDelete = Set<String>()

        // 1. Age limit.
        for cp in all where cp.createdAt < cutoff { toDelete.insert(cp.refName) }

        // 2. Per-session cap (keep newest `maxPerSession`).
        let bySession = Dictionary(grouping: all.filter { !toDelete.contains($0.refName) }, by: \.sessionID)
        for (_, cps) in bySession where cps.count > maxPerSession {
            let sorted = cps.sorted { $0.turn < $1.turn }
            for old in sorted.prefix(sorted.count - maxPerSession) { toDelete.insert(old.refName) }
        }

        // 3. Global cap (keep newest `maxTotal` by createdAt).
        let remaining = all.filter { !toDelete.contains($0.refName) }
        if remaining.count > maxTotal {
            let oldest = remaining.sorted { $0.createdAt < $1.createdAt }.prefix(remaining.count - maxTotal)
            for old in oldest { toDelete.insert(old.refName) }
        }

        for ref in toDelete {
            _ = try? await git.run(["update-ref", "-d", ref], cwd: top)
        }
        return CheckpointPruneReport(inspected: all.count, deleted: toDelete.count, kept: all.count - toDelete.count)
    }

    private func runWithIndex(_ indexPath: String, _ args: [String], cwd: String) async throws -> ShellResult {
        try await git.runner.run("/usr/bin/env", ["GIT_INDEX_FILE=\(indexPath)", "git"] + args, cwd: cwd, stdin: nil, timeout: 60)
    }
}
