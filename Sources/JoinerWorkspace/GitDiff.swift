import Foundation
import JoinerProtocol

public struct GitDiff: Sendable {
    let git: Git
    public static let untrackedLimit = 1_000_000
    public static let diffCap = 400 * 1024

    public init(git: Git) { self.git = git }

    // MARK: Parsing (pure)

    public struct NumstatEntry: Equatable, Sendable {
        public var path: String
        public var oldPath: String?
        public var insertions: Int
        public var deletions: Int
        public var binary: Bool
    }

    /// Parses `git diff --numstat -z`. Renames come as `ins\tdel\t\0old\0new\0`.
    public static func parseNumstat(_ text: String) -> [NumstatEntry] {
        let tokens = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var out: [NumstatEntry] = []
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if t.isEmpty { i += 1; continue }
            let parts = t.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { i += 1; continue }
            let binary = parts[0] == "-" && parts[1] == "-"
            let ins = Int(parts[0]) ?? 0, del = Int(parts[1]) ?? 0
            if parts[2].isEmpty {
                guard i + 2 < tokens.count else { break }
                out.append(NumstatEntry(path: tokens[i + 2], oldPath: tokens[i + 1], insertions: ins, deletions: del, binary: binary))
                i += 3
            } else {
                out.append(NumstatEntry(path: parts[2], oldPath: nil, insertions: ins, deletions: del, binary: binary))
                i += 1
            }
        }
        return out
    }

    /// Parses `git diff --name-status -z -M` into path to (kind). Renames map the new path.
    public static func parseNameStatus(_ text: String) -> [String: FileChangeKind] {
        let tokens = text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var out: [String: FileChangeKind] = [:]
        var i = 0
        while i < tokens.count {
            let status = tokens[i]
            guard let c = status.first else { i += 1; continue }
            if c == "R" || c == "C" {
                guard i + 2 < tokens.count else { break }
                out[tokens[i + 2]] = c == "R" ? .renamed : .added
                i += 3
            } else {
                guard i + 1 < tokens.count else { break }
                out[tokens[i + 1]] = c == "A" ? .added : (c == "D" ? .deleted : .modified)
                i += 2
            }
        }
        return out
    }

    // MARK: Commands

    public static let untrackedCountLimit = 200

    /// `git diff` arguments against `base`. A worktree's base is a branch name (`origin/main`) that moves
    /// when someone fetches, so the diff is taken from the merge base with HEAD (`--merge-base`), not the
    /// moving tip: upstream commits never show up as reversed changes.
    static func baseArgs(_ base: String?) -> [String] {
        guard let base else { return ["HEAD"] }
        return ["--merge-base", base]
    }

    /// Runs a diff against `base`; when the merge base can't be found (the ref is gone), falls back to
    /// diffing against the ref itself.
    func diffOut(_ args: [String], base: String?, cwd: String, paths: [String] = []) async throws -> ShellResult {
        let tail = paths.isEmpty ? [] : ["--"] + paths
        let r = try await git.run(args + Self.baseArgs(base) + tail, cwd: cwd)
        if r.ok || base == nil { return r }
        return try await git.run(args + [base ?? "HEAD"] + tail, cwd: cwd)
    }

    public func list(cwd: String, base: String?) async throws -> [FileChange] {
        let numR = try await diffOut(["diff", "--numstat", "-z", "-M"], base: base, cwd: cwd)
        guard numR.ok else { throw WorkspaceError.commandFailed(command: "git diff --numstat", message: numR.err.trimmed) }
        let statusR = try? await diffOut(["diff", "--name-status", "-z", "-M"], base: base, cwd: cwd)
        let status = statusR.flatMap { $0.ok ? Self.parseNameStatus($0.out) : nil } ?? [:]
        var changes: [FileChange] = Self.parseNumstat(numR.out).map { e in
            let kind = status[e.path] ?? (e.oldPath != nil ? .renamed : .modified)
            return FileChange(path: e.path, oldPath: e.oldPath, kind: kind, insertions: e.insertions, deletions: e.deletions, binary: e.binary)
        }
        changes += try await untracked(cwd: cwd, excluding: Set(changes.map(\.path)))
        return changes
    }

    /// Untracked files as additions. Lines are counted for the first `untrackedCountLimit` only, so a
    /// tree full of new build output doesn't mean reading thousands of files at every turn end.
    func untracked(cwd: String, excluding seen: Set<String>) async throws -> [FileChange] {
        let out = try await git.out(["ls-files", "--others", "--exclude-standard", "-z"], cwd: cwd)
        var changes: [FileChange] = []
        for rel in out.split(separator: "\0").map(String.init) where !rel.isEmpty && !seen.contains(rel) {
            let (lines, binary) = changes.count < Self.untrackedCountLimit ? Self.countLines(path: cwd + "/" + rel) : (0, false)
            changes.append(FileChange(path: rel, kind: .added, insertions: lines, deletions: 0, binary: binary))
        }
        return changes
    }

    /// Totals only: one numstat and one untracked listing (no name-status pass).
    public func summary(cwd: String, base: String?) async -> ChangeSummary? {
        guard let numR = try? await diffOut(["diff", "--numstat", "-z", "-M"], base: base, cwd: cwd), numR.ok else { return nil }
        let tracked = Self.parseNumstat(numR.out)
        guard let extra = try? await untracked(cwd: cwd, excluding: Set(tracked.map(\.path))) else { return nil }
        return ChangeSummary(filesChanged: tracked.count + extra.count,
                             insertions: tracked.reduce(0) { $0 + $1.insertions } + extra.reduce(0) { $0 + $1.insertions },
                             deletions: tracked.reduce(0) { $0 + $1.deletions })
    }

    static func countLines(path: String) -> (Int, Bool) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return (0, false) }
        if (attrs[.type] as? FileAttributeType) == .typeSymbolicLink { return (1, false) }
        // A FIFO or device would block or never end.
        guard (attrs[.type] as? FileAttributeType) == .typeRegular else { return (0, false) }
        if let size = attrs[.size] as? Int, size > untrackedLimit { return (0, true) }
        guard let data = fm.contents(atPath: path) else { return (0, false) }
        if data.isEmpty { return (0, false) }
        if data.contains(0) { return (0, true) }
        var n = 0
        for b in data where b == 10 { n += 1 }
        if data.last != 10 { n += 1 }
        return (n, false)
    }

    public func fileDiff(cwd: String, base: String?, path: String) async throws -> String {
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
            throw WorkspaceError.invalidArgument("Path must be relative to the worktree.")
        }
        // `:(literal)`: a name like `a[1].txt` is a file, not a pattern.
        let spec = ":(literal)" + path
        let untracked = (try? await git.out(["ls-files", "--others", "--exclude-standard", "-z", "--", spec], cwd: cwd)) ?? ""
        let r: ShellResult
        if !untracked.isEmpty {
            r = try await git.run(["diff", "--no-index", "--no-color", "--", "/dev/null", path], cwd: cwd)
            // --no-index exits 1 when files differ.
            guard r.exitCode == 0 || r.exitCode == 1 else {
                throw WorkspaceError.commandFailed(command: "git diff", message: r.err.trimmed)
            }
        } else {
            r = try await diffOut(["diff", "--no-color", "-U3", "-M"], base: base, cwd: cwd, paths: [spec])
            guard r.ok else { throw WorkspaceError.commandFailed(command: "git diff", message: r.err.trimmed) }
        }
        return Self.cap(r.stdout)
    }

    static func cap(_ data: Data, limit: Int = diffCap) -> String {
        if data.count <= limit { return String(decoding: data, as: UTF8.self) }
        var cut = data.prefix(limit)
        if let nl = cut.lastIndex(of: 10) { cut = cut.prefix(upTo: nl) }
        return String(decoding: cut, as: UTF8.self) + "\n\n[Diff truncated at \(limit / 1024) KB; \(data.count / 1024) KB total.]\n"
    }
}
