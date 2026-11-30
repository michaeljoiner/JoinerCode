import Foundation

/// The two Claude Code switches that live only in the account's `.claude.json`, not in any settings file:
///
/// - Computer use. The built-in `computer-use` MCP server is off until the project's entry lists it in
///   `enabledMcpServers` (claude 2.1.327: `Ms()` checks `projects[<key>].enabledMcpServers` for that one
///   server; `/mcp` > Enable writes the same list). `--settings` and `--mcp-config` can't turn it on: the
///   name is reserved for the built-in server.
/// - The Claude in Chrome onboarding. With `--chrome` and no `hasCompletedClaudeInChromeOnboarding`,
///   Claude stops at startup on a one-time dialog that waits for Enter, so an agent would sit on it.
///
/// Claude Code rewrites this file often, holding `<file>.lock` (a directory, proper-lockfile style) while
/// it does. This takes the same lock, changes only these keys, writes atomically and never removes
/// anything, so it can't undo a choice the owner made. When the lock stays busy it gives up and the launch
/// goes ahead without the change.
public enum ClaudeGlobalConfig {
    /// Claude Code's project key: the main checkout's root for a git folder (a worktree maps to the
    /// repository it belongs to), otherwise the folder itself (claude 2.1.327 `findCanonicalGitRoot`).
    public static func projectKey(for cwd: String) -> String {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: cwd).standardizedFileURL
        while true {
            let git = dir.appending(path: ".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: git.path, isDirectory: &isDir) {
                if isDir.boolValue { return dir.path }
                return worktreeRoot(gitFile: git) ?? dir.path
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return URL(fileURLWithPath: cwd).standardizedFileURL.path
    }

    /// A worktree's `.git` file says `gitdir: <repo>/.git/worktrees/<name>`; that folder's `commondir`
    /// points at the repository's `.git`, whose parent is the main checkout.
    static func worktreeRoot(gitFile: URL) -> String? {
        guard let text = try? String(contentsOf: gitFile, encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let gitDir = raw.hasPrefix("/") ? URL(fileURLWithPath: raw)
                                        : gitFile.deletingLastPathComponent().appending(path: raw)
        var common = gitDir
        if let c = try? String(contentsOf: gitDir.appending(path: "commondir"), encoding: .utf8) {
            let p = c.trimmingCharacters(in: .whitespacesAndNewlines)
            common = p.hasPrefix("/") ? URL(fileURLWithPath: p) : gitDir.appending(path: p)
        }
        common = common.standardizedFileURL
        guard common.lastPathComponent == ".git" else { return nil }
        return common.deletingLastPathComponent().path
    }

    /// What one launch needs from the file.
    public struct Change: Equatable, Sendable {
        /// Add `computer-use` to this project's `enabledMcpServers`.
        public var enableComputerUseFor: String?
        /// Record the Chrome onboarding as seen.
        public var chromeOnboarded: Bool

        public init(enableComputerUseFor: String? = nil, chromeOnboarded: Bool = false) {
            self.enableComputerUseFor = enableComputerUseFor; self.chromeOnboarded = chromeOnboarded
        }

        public var isEmpty: Bool { enableComputerUseFor == nil && !chromeOnboarded }
    }

    static let computerUseServer = "computer-use"

    /// The config with `change` applied, or nil when it already holds it.
    static func applying(_ change: Change, to config: [String: Any]) -> [String: Any]? {
        var out = config
        var changed = false
        if change.chromeOnboarded, out["hasCompletedClaudeInChromeOnboarding"] as? Bool != true {
            out["hasCompletedClaudeInChromeOnboarding"] = true
            changed = true
        }
        if let key = change.enableComputerUseFor {
            var projects = out["projects"] as? [String: Any] ?? [:]
            var entry = projects[key] as? [String: Any] ?? [:]
            var list = entry["enabledMcpServers"] as? [String] ?? []
            if !list.contains(computerUseServer) {
                list.append(computerUseServer)
                entry["enabledMcpServers"] = list
                projects[key] = entry
                out["projects"] = projects
                changed = true
            }
        }
        return changed ? out : nil
    }

    /// Applies `change` to the config file under Claude Code's lock. Returns true when the file holds the
    /// change afterwards. A missing file is left alone (Claude hasn't run in that account yet; it shows its
    /// own first-run screens then anyway), and so is one that doesn't parse.
    @discardableResult
    public static func apply(_ change: Change, file: URL, lockWait: TimeInterval = 2) -> Bool {
        guard !change.isEmpty else { return true }
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return false }
        if let data = try? Data(contentsOf: file),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           applying(change, to: obj) == nil { return true }
        let lock = URL(fileURLWithPath: file.path + ".lock")
        guard acquire(lock, wait: lockWait) else { return false }
        defer { try? fm.removeItem(at: lock) }
        guard let data = try? Data(contentsOf: file),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        guard let updated = applying(change, to: obj) else { return true }
        guard let out = try? JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .withoutEscapingSlashes])
        else { return false }
        do { try out.write(to: file, options: .atomic) } catch { return false }
        return true
    }

    /// proper-lockfile's lock: creating the directory is the lock. A held lock is waited on briefly and
    /// never broken; Claude refreshes its own and clears a stale one itself.
    private static func acquire(_ lock: URL, wait: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(wait)
        while true {
            if mkdir(lock.path, 0o755) == 0 { return true }
            guard errno == EEXIST, Date() < deadline else { return false }
            usleep(50_000)
        }
    }
}
