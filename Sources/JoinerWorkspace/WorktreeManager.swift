import Foundation
import JoinerProtocol

public struct WorktreeManager: Sendable {
    let git: Git
    public init(git: Git) { self.git = git }

    // MARK: Slug

    public static func slug(from title: String) -> String {
        var out = ""
        var lastDash = true
        for u in title.lowercased().unicodeScalars {
            if (u.value >= 97 && u.value <= 122) || (u.value >= 48 && u.value <= 57) {
                out.unicodeScalars.append(u); lastDash = false
            } else if !lastDash {
                out.append("-"); lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 40 { out = String(out.prefix(40)); while out.hasSuffix("-") { out.removeLast() } }
        return out.isEmpty ? "session" : out
    }

    // MARK: Create

    /// What one `git rev-parse` says about a folder: its checkout root, the shared .git dir and HEAD.
    struct RepoInfo: Equatable { var top: String; var commonDir: String; var head: String }

    /// One spawn instead of four. Nil when `cwd` is not inside a work tree or has no commit yet (both
    /// make rev-parse fail on `HEAD`).
    func repoInfo(_ cwd: String) async -> RepoInfo? {
        guard let r = try? await git.run(["rev-parse", "--is-inside-work-tree", "--show-toplevel",
                                          "--path-format=absolute", "--git-common-dir", "--verify", "-q", "HEAD"], cwd: cwd),
              r.ok else { return nil }
        let lines = r.out.split(separator: "\n").map { String($0).trimmed }
        guard lines.count >= 4, lines[0] == "true", !lines[1].isEmpty, !lines[2].isEmpty, !lines[3].isEmpty else { return nil }
        return RepoInfo(top: lines[1], commonDir: lines[2], head: lines[3])
    }

    /// `startPoint` is a commit the new branch starts at (a turn checkpoint, for a fork). Nil: the base.
    public func create(rootPath: String, sessionID: String, title: String, startPoint: String? = nil) async throws -> WorktreeInfo? {
        guard let repo = await repoInfo(rootPath) else { return nil }
        // One create at a time per repository: git's own locks (config, refs) and the free-name check
        // would race when the coordinator starts several agents at once.
        return try await RepoLocks.shared.withLock(repo.commonDir) {
            try await createLocked(repo: repo, sessionID: sessionID, title: title, startPoint: startPoint)
        }
    }

    private func createLocked(repo: RepoInfo, sessionID: String, title: String, startPoint: String?) async throws -> WorktreeInfo? {
        let top = repo.top
        addExclude(commonDir: repo.commonDir)
        let base = await resolveBase(top: top, headSHA: repo.head)
        let fm = FileManager.default
        let wtRoot = top + "/.joiner/worktrees"
        try fm.createDirectory(atPath: wtRoot, withIntermediateDirectories: true)

        let prefix = Self.branchPrefix(top: top)
        let baseSlug = Self.slug(from: title)
        // Every branch that could clash, in one call.
        var takenBranches = Set<String>()
        if let r = try? await git.run(["for-each-ref", "--format=%(refname)", "refs/heads/" + prefix + baseSlug,
                                       "refs/heads/" + prefix + baseSlug + "-*"], cwd: top), r.ok {
            takenBranches = Set(r.out.split(separator: "\n").map { String($0).trimmed })
        }
        var n = 1
        var slug = baseSlug
        while true {
            if n > 200 { throw WorkspaceError.invalidArgument("Could not find a free worktree name for \(baseSlug).") }
            let path = wtRoot + "/" + slug
            let branch = prefix + slug
            if !fm.fileExists(atPath: path), !takenBranches.contains("refs/heads/" + branch) {
                let r = try await git.run(["worktree", "add", "-b", branch, path, startPoint ?? base], cwd: top)
                if r.ok {
                    _ = try? await git.run(["worktree", "lock", "--reason", "joinercode", path], cwd: top)
                    await copyIncludes(top: top, dest: path)
                    await generateXcodeProject(in: path)
                    return WorktreeInfo(path: path, branch: branch, baseRef: base)
                }
                // Someone else (a user's shell, another tool) took the name meanwhile: try the next one.
                guard r.err.contains("already exists") else {
                    throw WorkspaceError.commandFailed(command: "git worktree add", message: r.err.trimmed)
                }
                takenBranches.insert("refs/heads/" + branch)
            }
            n += 1
            slug = n == 2 ? "\(baseSlug)-\(String(sessionID.prefix(4)).lowercased())" : "\(baseSlug)-\(n)"
        }
    }

    /// An XcodeGen project keeps its `.xcodeproj` out of git, so a fresh worktree has none: Xcode,
    /// `xcodebuild` and an agent's first build would find no project. Generate it once, here. Skipped
    /// when the worktree has no `project.yml`, already has a project (committed or cloned in), or
    /// xcodegen isn't installed; a failure leaves the worktree as it is.
    func generateXcodeProject(in path: String) async {
        guard Self.needsXcodeGen(path) else { return }
        _ = try? await git.runner.run("xcodegen", ["generate", "--quiet"], cwd: path, stdin: nil, timeout: 60)
    }

    static func needsXcodeGen(_ path: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path + "/project.yml") else { return false }
        let items = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        return !items.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
    }

    public static let defaultBranchPrefix = "joiner/"

    /// `branchPrefix` from `.joiner/worktree.json` (`"agents/"`, `"mj/"`), else `joiner/`. Only characters
    /// git accepts in a ref are kept, and it always ends with `/`.
    static func branchPrefix(top: String) -> String {
        guard let data = FileManager.default.contents(atPath: top + "/.joiner/worktree.json"),
              let cfg = try? JSONDecoder().decode(WorktreeConfig.self, from: data),
              let raw = cfg.branchPrefix else { return defaultBranchPrefix }
        return sanitizePrefix(raw)
    }

    static func sanitizePrefix(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./")
        var p = String(raw.unicodeScalars.filter { allowed.contains($0) }.map(Character.init))
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        while p.contains("..") { p = p.replacingOccurrences(of: "..", with: ".") }
        while p.hasPrefix("/") || p.hasPrefix(".") || p.hasPrefix("-") { p.removeFirst() }
        if p.isEmpty { return defaultBranchPrefix }
        return p.hasSuffix("/") ? p : p + "/"
    }

    /// `origin/main` (what origin/HEAD points at) when it resolves, else HEAD's commit. One spawn.
    func resolveBase(top: String, headSHA: String) async -> String {
        if let r = try? await git.run(["rev-parse", "--abbrev-ref", "--verify", "-q", "origin/HEAD"], cwd: top), r.ok {
            let name = r.out.trimmed
            return name.isEmpty || name == "HEAD" ? "origin/HEAD" : name
        }
        return headSHA
    }

    func addExclude(commonDir common: String) {
        let dir = common + "/info"
        let file = dir + "/exclude"
        let existing = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
        if existing.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == ".joiner/" }) { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var text = existing
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += ".joiner/\n"
        try? text.write(toFile: file, atomically: true, encoding: .utf8)
    }

    // MARK: Includes and clones

    struct WorktreeConfig: Decodable { var clone: [String]?; var branchPrefix: String? }

    func copyIncludes(top: String, dest: String) async {
        let fm = FileManager.default
        var cloneDirs: [String] = []
        if let data = fm.contents(atPath: top + "/.joiner/worktree.json"),
           let cfg = try? JSONDecoder().decode(WorktreeConfig.self, from: data) {
            cloneDirs = (cfg.clone ?? []).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }
                .filter { !$0.isEmpty && !$0.contains("..") }
        }

        if let text = try? String(contentsOfFile: top + "/.worktreeinclude", encoding: .utf8) {
            let matcher = GlobMatcher(patterns: text.split(whereSeparator: \.isNewline).map(String.init))
            let specs = Self.pathspecs(forIncludePatterns: text.split(whereSeparator: \.isNewline).map(String.init))
            // Only ignored files under the include patterns, not every ignored file in the repo (node_modules,
            // build output); git filters, and the matcher still decides (negations, anchoring).
            if !matcher.isEmpty, !specs.isEmpty,
               let r = try? await git.run(["ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--"] + specs, cwd: top, timeout: 120), r.ok {
                for rel in r.out.split(separator: "\0").map(String.init) where !rel.isEmpty {
                    if rel.hasPrefix(".joiner/") || rel.hasPrefix(".git/") { continue }
                    if cloneDirs.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) { continue }
                    guard matcher.matches(rel) else { continue }
                    Self.cloneItem(from: top + "/" + rel, to: dest + "/" + rel)
                }
            }
        }
        for dir in cloneDirs where fm.fileExists(atPath: top + "/" + dir) {
            Self.cloneItem(from: top + "/" + dir, to: dest + "/" + dir)
        }
    }

    /// `.worktreeinclude` lines as git pathspecs that cover at least what each pattern can match: an
    /// unanchored `x` anywhere (`**/x`), a folder's contents too (`x/**`). Negations are left to the matcher.
    static func pathspecs(forIncludePatterns lines: [String]) -> [String] {
        var out: [String] = []
        for raw in lines {
            for line in GlobMatcher.expandBraces(raw) {
                var p = line.trimmingCharacters(in: .whitespaces)
                if p.isEmpty || p.hasPrefix("#") || p.hasPrefix("!") { continue }
                if p.hasSuffix("/") { p.removeLast() }
                if p.hasPrefix("./") { p.removeFirst(2) }
                let anchored = p.contains("/")
                if p.hasPrefix("/") { p.removeFirst() }
                guard !p.isEmpty else { continue }
                let pattern = anchored ? p : "**/" + p
                out.append(":(glob)" + pattern)
                out.append(":(glob)" + pattern + "/**")
            }
        }
        return out
    }

    /// APFS clone with a plain copy fallback. Creates parent directories. Never overwrites tracked content.
    @discardableResult
    static func cloneItem(from src: String, to dst: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst) { return false }
        try? fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var isDir: ObjCBool = false
        _ = fm.fileExists(atPath: src, isDirectory: &isDir)
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | (isDir.boolValue ? COPYFILE_RECURSIVE : 0))
        if copyfile(src, dst, nil, flags) == 0 { return true }
        if isDir.boolValue { try? fm.removeItem(atPath: dst) }
        do { try fm.copyItem(atPath: src, toPath: dst); return true } catch { return false }
    }

    // MARK: Remove

    public func remove(_ wt: WorktreeInfo, rootPath: String, force: Bool) async throws {
        let top = await git.toplevel(rootPath) ?? rootPath
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: wt.path)
        var merged = true
        if exists {
            if !force {
                let st = try await git.out(["status", "--porcelain"], cwd: wt.path)
                if !st.trimmed.isEmpty {
                    throw WorkspaceError.worktreeHasWork("The worktree has uncommitted changes. Commit or discard them, or force removal.")
                }
            }
            merged = await branchIsMerged(top: top, wt: wt)
            if !merged && !force {
                throw WorkspaceError.worktreeHasWork("Branch \(wt.branch) has commits that are not on \(wt.baseRef). Merge them or force removal.")
            }
            _ = try? await git.run(["worktree", "unlock", wt.path], cwd: top)
            let r = try await git.run(["worktree", "remove", "--force", wt.path], cwd: top)
            if !r.ok { throw WorkspaceError.commandFailed(command: "git worktree remove", message: r.err.trimmed) }
        } else {
            _ = try? await git.run(["worktree", "unlock", wt.path], cwd: top)
            merged = await branchIsMerged(top: top, wt: wt)
        }
        if merged {
            _ = try? await git.run(["branch", "-D", wt.branch], cwd: top)
        }
        _ = try? await git.run(["worktree", "prune"], cwd: top)
    }

    /// True when the worktree has uncommitted or untracked files (ignored files don't count). Nil when
    /// git can't tell (the folder is gone or isn't a checkout).
    public func isDirty(_ wt: WorktreeInfo) async -> Bool? {
        guard FileManager.default.fileExists(atPath: wt.path),
              let r = try? await git.run(["status", "--porcelain"], cwd: wt.path), r.ok else { return nil }
        return !r.out.trimmed.isEmpty
    }

    /// The branch has an upstream on a remote, so a PR may exist for it.
    public func hasUpstream(cwd: String, branch: String) async -> Bool {
        guard let r = try? await git.run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", branch + "@{upstream}"], cwd: cwd) else { return false }
        return r.ok && !r.out.trimmed.isEmpty
    }

    /// Cleanup once the branch's PR merged. A squash or rebase merge leaves the local branch looking
    /// unmerged, so the commit check `remove` does is skipped; uncommitted work still blocks unless
    /// `discardChanges`. Removes the worktree and deletes the local branch.
    public func removeAfterMerge(_ wt: WorktreeInfo, rootPath: String, discardChanges: Bool) async throws {
        let top = await git.toplevel(rootPath) ?? rootPath
        if FileManager.default.fileExists(atPath: wt.path) {
            if !discardChanges, await isDirty(wt) != false {
                throw WorkspaceError.worktreeHasWork("The worktree has uncommitted changes.")
            }
            _ = try? await git.run(["worktree", "unlock", wt.path], cwd: top)
            let r = try await git.run(["worktree", "remove", "--force", wt.path], cwd: top)
            if !r.ok { throw WorkspaceError.commandFailed(command: "git worktree remove", message: r.err.trimmed) }
        } else {
            _ = try? await git.run(["worktree", "unlock", wt.path], cwd: top)
        }
        _ = try? await git.run(["worktree", "prune"], cwd: top)
        _ = try? await git.run(["branch", "-D", wt.branch], cwd: top)
    }

    func branchIsMerged(top: String, wt: WorktreeInfo) async -> Bool {
        var base = wt.baseRef
        if let r = try? await git.run(["rev-parse", "--verify", "-q", base], cwd: top), !r.ok { base = "HEAD" }
        guard let r = try? await git.run(["rev-list", "--count", "\(base)..\(wt.branch)"], cwd: top), r.ok else {
            return false
        }
        return (Int(r.out.trimmed) ?? 1) == 0
    }
}
