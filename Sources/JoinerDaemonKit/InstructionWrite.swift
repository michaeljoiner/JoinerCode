import Foundation
import JoinerProtocol

/// `.writeInstructionFile`: the Instructions editor saves a file here. The path must resolve (after
/// symlinks) inside the project root, an account's config dir, ~/.claude or ~/.config/opencode, and it
/// must be an instruction file: CLAUDE.md, CLAUDE.local.md, AGENTS.md, GEMINI.md, MEMORY.md, or a .md
/// file under the rules, commands, agents or skills folder (`.claude/<folder>` in a project, `<folder>`
/// in a config dir). Settings, hooks, scripts and MCP configs can run commands, so a "markdown editor"
/// request never writes them.
enum InstructionWrite {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case outsideAllowedFolders(String)
        case insideGit
        case isDirectory
        case notInstructionFile(String)
        /// Under commands, agents or skills, from a paired phone.
        case macOnly(String)
        case tooLarge
        case writeFailed(String)

        var description: String {
            switch self {
            case .outsideAllowedFolders(let p): "\(p) is outside the project and the agent config folders."
            case .insideGit: "Files inside .git cannot be written."
            case .isDirectory: "That path is a folder."
            case .notInstructionFile(let p): "\(p) is not an instruction file. Only CLAUDE.md, CLAUDE.local.md, AGENTS.md, GEMINI.md, MEMORY.md and .md files under .claude/rules, .claude/commands, .claude/agents or .claude/skills can be saved here."
            case .macOnly: "This file can run commands on your Mac, so it can only be edited on the Mac."
            case .tooLarge: "The file is larger than 2 MB."
            case .writeFailed(let m): "Could not write the file: \(m)"
            }
        }
    }

    static let maxBytes = 2 * 1024 * 1024

    /// Absolute path with symlinks resolved. For a file that does not exist yet, the deepest existing
    /// ancestor is resolved and the missing tail is appended, so a symlinked folder cannot be used to escape.
    static func resolved(_ path: String) -> String {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var tail: [String] = []
        while !fm.fileExists(atPath: url.path), url.path != "/" {
            tail.insert(url.lastPathComponent, at: 0)
            url = url.deletingLastPathComponent()
        }
        var out = url.resolvingSymlinksInPath()
        for t in tail { out.append(path: t) }
        return out.path
    }

    static func isInside(_ path: String, root: String) -> Bool {
        let r = root.hasSuffix("/") ? root : root + "/"
        return path == root || path.hasPrefix(r)
    }

    /// The allowed roots, resolved. `home` is injectable for tests.
    static func allowedRoots(projectRoot: String, accounts: [Account], home: String) -> [String] {
        var roots = [projectRoot, home + "/.claude", home + "/.config/opencode"]
        roots.append(contentsOf: accounts.compactMap(\.configDir))
        return roots.map { resolved(($0 as NSString).expandingTildeInPath) }
    }

    static let instructionNames: Set<String> = ["claude.md", "claude.local.md", "agents.md", "gemini.md", "memory.md"]
    static let instructionFolders: Set<String> = ["rules", "commands", "agents", "skills"]
    /// Instruction folders whose files can run commands when invoked (frontmatter hooks, `!` lines,
    /// allowed tools): a paired phone may read them but never write them.
    static let macOnlyFolders: Set<String> = ["commands", "agents", "skills"]

    /// Where a write request came from. Phones reach the daemon through the gateway, which connects as
    /// `.ios`; watch and Android clients count as phones too. The Mac app and local tools are `.mac`.
    enum Origin: Equatable, Sendable {
        case mac, phone
        init(_ kind: ClientKind) { self = [.ios, .android, .watch].contains(kind) ? .phone : .mac }
    }

    /// The instruction folders `relativePath` lies under (lowercased): `<config dir>/<folder>/...`, or
    /// `.claude/<folder>/...` anywhere in a project (or in a config dir).
    static func instructionFoldersContaining(_ parts: [String], inConfigDir: Bool) -> [String] {
        let dirs = Array(parts.dropLast())
        var out: [String] = []
        for (i, d) in dirs.enumerated() where instructionFolders.contains(d) {
            if (inConfigDir && i == 0) || (i > 0 && dirs[i - 1] == ".claude") { out.append(d) }
        }
        return out
    }

    /// Whether `relativePath` (inside the project, or inside a config dir when `inConfigDir`) is an
    /// instruction file. Names compare without case, like APFS.
    static func isInstructionFile(relativePath: String, inConfigDir: Bool) -> Bool {
        let parts = relativePath.split(separator: "/").map { $0.lowercased() }
        guard let name = parts.last, !parts.contains("..") else { return false }
        if instructionNames.contains(name) { return true }
        guard name.hasSuffix(".md") else { return false }
        return !instructionFoldersContaining(parts, inConfigDir: inConfigDir).isEmpty
    }

    /// Whether `relativePath` is under a commands, agents or skills folder (whatever its name, so a
    /// CLAUDE.md inside a skill counts too). Only the Mac may write those.
    static func isMacOnly(relativePath: String, inConfigDir: Bool) -> Bool {
        let parts = relativePath.split(separator: "/").map { $0.lowercased() }
        return instructionFoldersContaining(parts, inConfigDir: inConfigDir).contains(where: macOnlyFolders.contains)
    }

    /// THE phone-origin decision for instruction files: a phone may not write under commands, agents or
    /// skills. `target` is already symlink-resolved, so a link into those folders is judged where it lands.
    static func checkOrigin(_ origin: Origin, relativePath rel: String, inConfigDir: Bool, path: String) throws {
        if origin == .phone, isMacOnly(relativePath: rel, inConfigDir: inConfigDir) { throw Failure.macOnly(path) }
    }

    /// Checks a project-relative path (an instruction-edit proposal) the way `validate` checks a write.
    static func checkProjectPath(_ path: String, projectRoot: String, origin: Origin) throws {
        let root = resolved(projectRoot)
        let target = resolved(projectRoot + "/" + path)
        let rel = isInside(target, root: root)
            ? String(target.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : path
        // A symlink out of the project lands somewhere a phone may not reach: treat it as Mac-only.
        if origin == .phone, !isInside(target, root: root) { throw Failure.macOnly(path) }
        try checkOrigin(origin, relativePath: rel, inConfigDir: false, path: path)
    }

    /// Validates `path` (absolute, `~/...`, or relative to the project root) and returns the resolved target.
    /// `origin` defaults to `.mac`; the request handler passes the connection's real origin.
    static func validate(path: String, projectRoot: String, accounts: [Account],
                         home: String = NSHomeDirectory(), origin: Origin = .mac) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : projectRoot + "/" + expanded
        let target = resolved(absolute)
        let roots = allowedRoots(projectRoot: projectRoot, accounts: accounts, home: home)
        guard let root = roots.filter({ isInside(target, root: $0) }).max(by: { $0.count < $1.count }) else {
            throw Failure.outsideAllowedFolders(path)
        }
        if target.split(separator: "/").contains(".git") { throw Failure.insideGit }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue { throw Failure.isDirectory }
        // The deepest root wins: a config dir inside the project is a config dir.
        let rel = String(target.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let inConfig = root != roots.first
        guard isInstructionFile(relativePath: rel, inConfigDir: inConfig) else { throw Failure.notInstructionFile(path) }
        try checkOrigin(origin, relativePath: rel, inConfigDir: inConfig, path: path)
        return target
    }

    /// Creates parent folders and writes atomically. With `historyDir`, the text being replaced is kept
    /// as a version first (see `InstructionHistory`).
    static func write(path: String, content: String, projectRoot: String, accounts: [Account],
                      home: String = NSHomeDirectory(), historyDir: URL? = nil, origin: Origin = .mac) throws {
        guard content.utf8.count <= maxBytes else { throw Failure.tooLarge }
        let target = try validate(path: path, projectRoot: projectRoot, accounts: accounts, home: home, origin: origin)
        let url = URL(fileURLWithPath: target)
        if let historyDir { InstructionHistory.record(target: target, replacingWith: content, base: historyDir) }
        // The atomic write replaces the file, so its permissions are put back afterwards.
        let mode = (try? FileManager.default.attributesOfItem(atPath: target))?[.posixPermissions] as? NSNumber
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url, options: .atomic)
            if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target) }
        } catch {
            throw Failure.writeFailed(error.localizedDescription)
        }
    }
}

/// Earlier versions of the instruction files JoinerCode writes. Before a file is replaced, its current
/// text is copied to `<base>/<hash of the path>/<epoch ms>.md` (with `path.txt` naming the file), and
/// only the newest `keep` versions stay. Plain files, so nothing has to be loaded to keep them.
enum InstructionHistory {
    static let keep = 30

    /// Stable folder name for a path: FNV-1a 64 in hex.
    static func key(_ path: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in path.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    static func folder(_ target: String, base: URL) -> URL { base.appending(path: key(target), directoryHint: .isDirectory) }

    /// Keeps the current text of `target` when it exists and differs from what replaces it. Never throws:
    /// a failed copy must not block the save.
    static func record(target: String, replacingWith newContent: String?, base: URL, now: Date = .now) {
        guard let old = try? String(contentsOfFile: target, encoding: .utf8), old != newContent else { return }
        let fm = FileManager.default
        let dir = folder(target, base: base)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data(target.utf8).write(to: dir.appending(path: "path.txt"), options: .atomic)
        var ms = Int64((now.timeIntervalSince1970 * 1000).rounded())
        // Two saves in the same millisecond: the later one gets the next free name.
        while fm.fileExists(atPath: dir.appending(path: "\(ms).md").path) { ms += 1 }
        try? Data(old.utf8).write(to: dir.appending(path: "\(ms).md"), options: .atomic)
        let names = versionNames(dir)
        for n in names.dropFirst(keep) { try? fm.removeItem(at: dir.appending(path: "\(n).md")) }
    }

    /// Version file stems (epoch ms), newest first.
    static func versionNames(_ dir: URL) -> [Int64] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return items.compactMap { $0.hasSuffix(".md") ? Int64($0.dropLast(3)) : nil }.sorted(by: >)
    }

    /// Every kept version of `target`, newest first.
    static func versions(target: String, base: URL) -> [InstructionVersion] {
        let dir = folder(target, base: base)
        return versionNames(dir).compactMap { ms in
            guard let text = try? String(contentsOf: dir.appending(path: "\(ms).md"), encoding: .utf8) else { return nil }
            return InstructionVersion(id: "\(ms)", path: target, savedAt: Date(timeIntervalSince1970: Double(ms) / 1000), content: text)
        }
    }
}

extension Daemon {
    /// Next to the state file, so test daemons with a temporary state file keep their history there too.
    var instructionHistoryDir: URL {
        config.stateURL.deletingLastPathComponent().appending(path: "instruction-history", directoryHint: .isDirectory)
    }

    func handleWriteInstructionFile(_ c: Connection, _ rid: String, projectID: ProjectID, path: String, content: String) {
        guard let project = projects[projectID] else { reply(c, rid, false, "no such project"); return }
        let root = project.rootPath
        let accountList = Array(accounts.values)
        let history = instructionHistoryDir
        let origin = InstructionWrite.Origin(c.kind)
        // File IO stays off the daemon queue.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try InstructionWrite.write(path: path, content: content, projectRoot: root, accounts: accountList,
                                           historyDir: history, origin: origin)
                self.queue.async { self.reply(c, rid, true) }
            } catch {
                self.queue.async { self.reply(c, rid, false, "\(error)") }
            }
        }
    }

    /// `.instructionHistory`: the kept versions of one file. The path is checked like a write, so only
    /// files JoinerCode may write can be read back this way.
    func handleInstructionHistory(_ c: Connection, _ rid: String, projectID: ProjectID, path: String) {
        guard let project = projects[projectID] else { reply(c, rid, false, "no such project"); return }
        let root = project.rootPath
        let accountList = Array(accounts.values)
        let history = instructionHistoryDir
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let target = try InstructionWrite.validate(path: path, projectRoot: root, accounts: accountList)
                let versions = InstructionHistory.versions(target: target, base: history)
                let json = try JoinerWire.encoder.encode(versions)
                let payload = String(decoding: json, as: UTF8.self)
                self.queue.async { self.reply(c, rid, true, payload: payload) }
            } catch {
                self.queue.async { self.reply(c, rid, false, "\(error)") }
            }
        }
    }

    /// Before an approved instruction edit is applied with `git apply`: keep the file's current text.
    static func recordInstructionHistory(path: String, root: String, base: URL) {
        let target = InstructionWrite.resolved(root + "/" + path)
        InstructionHistory.record(target: target, replacingWith: nil, base: base)
    }
}
