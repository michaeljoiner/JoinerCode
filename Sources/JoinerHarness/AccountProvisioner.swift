import Foundation
import JoinerProtocol

/// Creates per-account config directories and links shared setup into them.
///
/// Claude Code decisions (CLAUDE_CONFIG_DIR isolates credentials, history and projects):
/// - Shared by symlink: CLAUDE.md, settings.json, keybindings.json, skills, agents, commands,
///   output-styles, plugins, hooks. settings.json is shared so every account has the same
///   permissions, hooks and plugins; hook scripts live in `hooks/`, so that is linked too.
/// - Never shared: .credentials.json, history.jsonl, projects/, sessions/, todos/, shell-snapshots/,
///   file-history/, session-env/, statsig/, cache/ and the per-account `.claude.json`
///   (it holds the OAuth account identity and onboarding state).
/// - User-scope MCP servers live inside `.claude.json`, so they cannot be linked: the `mcpServers`
///   key of `~/.claude.json` is copied into the account's `.claude.json` (missing names only).
///
/// Antigravity (`accountMirrorsHome`): the account dir is the harness's HOME. Every top-level item of
/// the real home is linked in except `.gemini`, which is a real folder holding the account's login
/// (`antigravity-oauth-token`), conversations and history, with only the shared items linked inside.
public struct AccountProvisioner: Sendable {
    public struct Report: Sendable, Equatable {
        public var directory: String
        public var linked: [String] = []
        public var skippedExisting: [String] = []
        public var skippedMissingSource: [String] = []
        public var seededMCPServers: [String] = []
    }

    /// Names that must never be linked, whatever a manifest says.
    public static let neverShare: Set<String> = [
        ".credentials.json", "credentials.json", "auth.json", "history.jsonl", "projects", "sessions", "todos",
        "shell-snapshots", "file-history", "session-env", "statsig", "cache", ".claude.json",
        "antigravity-oauth-token", "conversations", "conversation_summaries.db", "brain",
    ]

    public var paths: HarnessPaths
    /// Home directory used to expand `~` in manifests; injectable for tests.
    public var home: URL

    public init(paths: HarnessPaths = .default, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.paths = paths; self.home = home
    }

    public func accountDirectory(accountID: String, harness: HarnessManifest) -> URL {
        let dir = paths.accountDir(account: accountID, harness: harness.id)
        // A retired harness's folder (OpenCode 1.x) holds the login its replacement reads. Keep using it
        // in place: accounts store this path as `configDir`, so moving it would strand them.
        if let old = HarnessRetirement.predecessor(of: harness.id) {
            let legacy = paths.accountDir(account: accountID, harness: old)
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path), fm.fileExists(atPath: legacy.path) { return legacy }
        }
        return dir
    }

    /// Idempotent. `sourceDir` overrides the manifest's default config dir (tests).
    @discardableResult
    public func provision(accountID: String, harness m: HarnessManifest, sourceDir: URL? = nil) throws -> Report {
        let fm = FileManager.default
        let target = accountDirectory(accountID: accountID, harness: m)
        do { try fm.createDirectory(at: target, withIntermediateDirectories: true) }
        catch { throw HarnessError.io("Cannot create \(target.path): \(error.localizedDescription)") }
        var report = Report(directory: target.path)

        let source = sourceDir ?? m.defaultConfigDir.map { URL(fileURLWithPath: Paths.expandTilde($0, home: home)) }
        if let source {
            for item in m.accountSharedItems where !Self.neverShare.contains((item as NSString).lastPathComponent) {
                let src = source.appending(path: item), dst = target.appending(path: item)
                guard fm.fileExists(atPath: src.path) else { report.skippedMissingSource.append(item); continue }
                try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let current = try? fm.destinationOfSymbolicLink(atPath: dst.path) {
                    if current == src.path { report.linked.append(item); continue }
                    try? fm.removeItem(at: dst)  // stale link
                } else if fm.fileExists(atPath: dst.path) {
                    report.skippedExisting.append(item); continue  // never replace real data
                }
                do { try fm.createSymbolicLink(at: dst, withDestinationURL: src); report.linked.append(item) }
                catch { throw HarnessError.io("Cannot link \(item): \(error.localizedDescription)") }
            }
        }
        if m.accountMirrorsHome, let source { try mirrorHome(source, into: target, keeping: m.accountSharedItems, report: &report) }
        if let seed = m.accountSeedMCPFrom, let name = m.accountMCPFileName {
            let from = URL(fileURLWithPath: Paths.expandTilde(seed, home: home))
            report.seededMCPServers = try seedMCPServers(from: from, into: target.appending(path: name))
        }
        if m.id == "opencode" || m.env.values.contains(where: { $0.contains("{accountDir}/data") }) {
            try? fm.createDirectory(at: target.appending(path: "data"), withIntermediateDirectories: true)
        }
        return report
    }

    /// Links each top-level item of `home` into `target`, except the folders a shared item reaches into
    /// (`.gemini`), which stay the account's own. Existing entries are left alone; a link whose item is gone
    /// from the home is removed.
    func mirrorHome(_ home: URL, into target: URL, keeping shared: [String], report: inout Report) throws {
        let fm = FileManager.default
        let own = Set(shared.compactMap { $0.split(separator: "/").first.map(String.init) })
        let names = (try? fm.contentsOfDirectory(atPath: home.path)) ?? []
        for name in names where !own.contains(name) {
            let src = home.appending(path: name), dst = target.appending(path: name)
            if (try? fm.destinationOfSymbolicLink(atPath: dst.path)) != nil || fm.fileExists(atPath: dst.path) { continue }
            do { try fm.createSymbolicLink(at: dst, withDestinationURL: src); report.linked.append(name) }
            catch { throw HarnessError.io("Cannot link \(name): \(error.localizedDescription)") }
        }
        let present = Set(names)
        for name in (try? fm.contentsOfDirectory(atPath: target.path)) ?? [] where !present.contains(name) && !own.contains(name) {
            let dst = target.appending(path: name)
            if let to = try? fm.destinationOfSymbolicLink(atPath: dst.path), to.hasPrefix(home.path + "/") { try? fm.removeItem(at: dst) }
        }
    }

    /// Copies `mcpServers` entries that the destination does not have yet. Other keys are untouched.
    func seedMCPServers(from source: URL, into dest: URL) throws -> [String] {
        guard let data = try? Data(contentsOf: source),
              let src = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let servers = src["mcpServers"] as? [String: Any], !servers.isEmpty else { return [] }
        var doc: [String: Any] = [:]
        if let d = try? Data(contentsOf: dest) {
            guard let existing = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                throw HarnessError.io("\(dest.path) is not a JSON object; left untouched")
            }
            doc = existing
        }
        var mine = doc["mcpServers"] as? [String: Any] ?? [:]
        var added: [String] = []
        for (k, v) in servers where mine[k] == nil { mine[k] = v; added.append(k) }
        guard !added.isEmpty else { return [] }
        doc["mcpServers"] = mine
        do {
            let out = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try out.write(to: dest, options: .atomic)
        } catch { throw HarnessError.io("Cannot write \(dest.path): \(error.localizedDescription)") }
        return added.sorted()
    }
}
