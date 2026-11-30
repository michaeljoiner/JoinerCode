import Foundation
import JoinerProtocol

public struct InstructionResolver: Sendable {
    let home: String
    let managedClaudePath: String

    public init(home: String = NSHomeDirectory(), managedClaudePath: String = "/Library/Application Support/ClaudeCode/CLAUDE.md") {
        self.home = home; self.managedClaudePath = managedClaudePath
    }

    public func resolve(project: Project, harnessID: HarnessID, account: Account?) -> InstructionStack {
        let root = URL(fileURLWithPath: project.rootPath).standardized.path
        var sources: [InstructionSource]
        switch harnessID {
        case "claude": sources = claude(root: root, account: account)
        case "opencode", "opencode2": sources = opencode(root: root)
        case "agy", "antigravity": sources = antigravity(root: root)
        case "pi": sources = pi(root: root)
        default: sources = []
        }
        // One entry per path (first wins).
        var seen = Set<String>()
        sources = sources.filter { seen.insert($0.path).inserted }
        let launch = sources.filter { $0.load == .launch }.reduce(0) { $0 + $1.tokens }
        return InstructionStack(projectID: project.id, harnessID: harnessID, accountID: account?.id, sources: sources, launchTokens: launch)
    }

    // MARK: Source building

    func make(_ path: String, scope: InstructionScope, load: InstructionLoad, glob: String? = nil, note: String? = nil,
              bodyOnly: Bool = false) -> InstructionSource? {
        guard let text = InstructionText.read(path) else { return nil }
        let counted = bodyOnly ? InstructionText.frontmatter(text).body : text
        let tokens = load == .ignored ? 0 : InstructionText.tokens(InstructionText.stripComments(counted, keepLines: false))
        return InstructionSource(path: path, scope: scope, load: load, tokens: tokens, lines: InstructionText.lineCount(text),
                                 glob: glob, note: note)
    }

    /// Adds `file`, then its `@imports` (up to 4 hops) right after it.
    func addWithImports(_ file: String, scope: InstructionScope, note: String? = nil, into out: inout [InstructionSource],
                        visited: inout Set<String>) {
        guard let src = make(file, scope: scope, load: .launch, note: note) else { return }
        out.append(src)
        visited.insert(file)
        if let text = InstructionText.read(file) {
            expandImports(file: file, text: text, hop: 1, into: &out, visited: &visited)
        }
    }

    func expandImports(file: String, text: String, hop: Int, into out: inout [InstructionSource], visited: inout Set<String>) {
        guard hop <= 4 else { return }
        let clean = InstructionText.stripComments(text, keepLines: true)
        for imp in InstructionText.imports(in: clean) {
            let target = InstructionText.resolveImport(imp.ref, from: file, home: home)
            guard !visited.contains(target), InstructionText.exists(target),
                  let src = make(target, scope: .imported, load: .launch,
                                 note: "Imported by \((file as NSString).lastPathComponent) line \(imp.line)") else { continue }
            visited.insert(target)
            out.append(src)
            if let t = InstructionText.read(target) { expandImports(file: target, text: t, hop: hop + 1, into: &out, visited: &visited) }
        }
    }

    func addRules(_ files: [String], scope: InstructionScope, into out: inout [InstructionSource], visited: inout Set<String>) {
        for f in files.sorted() {
            guard let text = InstructionText.read(f) else { continue }
            let fm = InstructionText.frontmatter(text)
            if let paths = fm.paths, !paths.isEmpty {
                if let s = make(f, scope: scope, load: .glob, glob: paths.joined(separator: ", "), bodyOnly: true) { out.append(s) }
            } else {
                addWithImports(f, scope: scope, into: &out, visited: &visited)
            }
        }
    }

    static func ancestors(of root: String) -> [String] {
        var dirs: [String] = ["/"]
        var cur = ""
        for c in root.split(separator: "/") { cur += "/" + c; dirs.append(cur) }
        return dirs
    }

    // MARK: Claude

    func claude(root: String, account: Account?) -> [InstructionSource] {
        var out: [InstructionSource] = []
        var visited = Set<String>()
        let configDir = account?.configDir.map { InstructionText.expand($0, home: home) } ?? home + "/.claude"

        addWithImports(managedClaudePath, scope: .managed, into: &out, visited: &visited)
        addWithImports(configDir + "/CLAUDE.md", scope: .user, into: &out, visited: &visited)
        addRules(InstructionText.markdownFiles(under: configDir + "/rules"), scope: .rules, into: &out, visited: &visited)

        var hasClaudeFile = false
        for dir in Self.ancestors(of: root) {
            let prefix = dir == "/" ? "" : dir
            let main = prefix + "/CLAUDE.md", local = prefix + "/CLAUDE.local.md"
            if InstructionText.exists(main) {
                hasClaudeFile = true
                addWithImports(main, scope: .project, into: &out, visited: &visited)
            }
            if InstructionText.exists(local) {
                hasClaudeFile = true
                addWithImports(local, scope: .local, into: &out, visited: &visited)
            }
        }
        let dotClaude = root + "/.claude/CLAUDE.md"
        if InstructionText.exists(dotClaude) {
            hasClaudeFile = true
            addWithImports(dotClaude, scope: .project, into: &out, visited: &visited)
        }
        addRules(InstructionText.markdownFiles(under: root + "/.claude/rules"), scope: .rules, into: &out, visited: &visited)

        for nested in InstructionText.nestedClaudeFiles(root: root).sorted() {
            if let s = make(nested, scope: .nested, load: .lazy, note: "Loads when the agent reads files in this directory") { out.append(s) }
        }

        let agents = root + "/AGENTS.md"
        if InstructionText.exists(agents) {
            if hasClaudeFile {
                if let s = make(agents, scope: .project, load: .ignored,
                                note: "Ignored: a CLAUDE.md exists in or above the project (claude-md-or-agents-md mode)") { out.append(s) }
            } else {
                addWithImports(agents, scope: .project, note: "Loaded because no CLAUDE.md exists (claude-md-or-agents-md mode)",
                               into: &out, visited: &visited)
            }
        }

        out.append(memorySource(root: root, configDir: configDir))
        return out
    }

    func memorySource(root: String, configDir: String) -> InstructionSource {
        let key = String(root.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let path = "\(configDir)/projects/\(key)/memory/MEMORY.md"
        guard let text = InstructionText.read(path) else {
            return InstructionSource(path: path, scope: .memory, load: .launch, tokens: 0, lines: 0,
                                     note: "Auto memory not found at this path; location unverified")
        }
        var kept = text.components(separatedBy: "\n").prefix(200).joined(separator: "\n")
        if kept.utf8.count > 25 * 1024 { kept = String(decoding: Array(kept.utf8.prefix(25 * 1024)), as: UTF8.self) }
        return InstructionSource(path: path, scope: .memory, load: .launch, tokens: InstructionText.tokens(kept),
                                 lines: min(InstructionText.lineCount(text), 200), note: "First 200 lines or 25 KB")
    }

    // MARK: OpenCode

    func opencode(root: String) -> [InstructionSource] {
        var out: [InstructionSource] = []
        // Project: AGENTS.md wins over CLAUDE.md, searched upward.
        let chain = Self.ancestors(of: root).reversed().map { $0 == "/" ? "" : $0 }
        func firstUp(_ name: String) -> String? { chain.map { $0 + "/" + name }.first { InstructionText.exists($0) } }
        if let a = firstUp("AGENTS.md") {
            if let s = make(a, scope: .project, load: .launch) { out.append(s) }
            if let c = firstUp("CLAUDE.md"), let s = make(c, scope: .project, load: .ignored, note: "OpenCode prefers AGENTS.md over CLAUDE.md") { out.append(s) }
        } else if let c = firstUp("CLAUDE.md"), let s = make(c, scope: .project, load: .launch, note: "Fallback: no AGENTS.md found") {
            out.append(s)
        }
        // Global.
        let cfg = home + "/.config/opencode"
        if InstructionText.exists(cfg + "/AGENTS.md") {
            if let s = make(cfg + "/AGENTS.md", scope: .user, load: .launch) { out.append(s) }
        } else if InstructionText.exists(home + "/.claude/CLAUDE.md"),
                  let s = make(home + "/.claude/CLAUDE.md", scope: .user, load: .launch, note: "Global fallback: no ~/.config/opencode/AGENTS.md") {
            out.append(s)
        }
        // opencode.json instructions.
        for (file, base, scope) in [(root + "/opencode.json", root, InstructionScope.project), (cfg + "/opencode.json", cfg, .user)] {
            for entry in Self.instructionEntries(file) {
                if entry.hasPrefix("http://") || entry.hasPrefix("https://") {
                    out.append(InstructionSource(path: entry, scope: scope, load: .ignored, tokens: 0, lines: 0, note: "remote, not counted"))
                    continue
                }
                let expanded = InstructionText.expand(entry, home: home)
                let absBase = expanded.hasPrefix("/") ? "" : base
                if expanded.contains("*") || expanded.contains("?") || expanded.contains("[") {
                    let pattern = expanded.hasPrefix("/") ? String(expanded.dropFirst(base.count + (expanded.hasPrefix(base) ? 1 : 0))) : expanded
                    if expanded.hasPrefix("/") && !expanded.hasPrefix(base + "/") {
                        out.append(InstructionSource(path: entry, scope: scope, load: .ignored, tokens: 0, lines: 0,
                                                     note: "Absolute glob outside the project, not expanded"))
                        continue
                    }
                    let matcher = GlobMatcher(patterns: [pattern])
                    for rel in InstructionText.walk(base, maxFiles: 5000).sorted() where matcher.matches(rel) {
                        if let s = make(base + "/" + rel, scope: scope, load: .launch, note: "From opencode.json instructions") { out.append(s) }
                    }
                } else {
                    let p = URL(fileURLWithPath: absBase.isEmpty ? expanded : absBase + "/" + expanded).standardized.path
                    if let s = make(p, scope: scope, load: .launch, note: "From opencode.json instructions") { out.append(s) }
                }
            }
        }
        return out
    }

    static func instructionEntries(_ file: String) -> [String] {
        guard var text = InstructionText.read(file) else { return [] }
        if (try? JSONSerialization.jsonObject(with: Data(text.utf8))) == nil {
            text = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let list = obj["instructions"] as? [Any] else { return [] }
        return list.compactMap { $0 as? String }
    }

    // MARK: Antigravity and Pi (rules unverified)

    func antigravity(root: String) -> [InstructionSource] {
        let unverified = "Antigravity rules are unverified"
        var out: [InstructionSource] = []
        let gemini = root + "/GEMINI.md", agents = root + "/AGENTS.md"
        if InstructionText.exists(gemini) {
            if let s = make(gemini, scope: .project, load: .launch, note: unverified) { out.append(s) }
            if let s = make(agents, scope: .project, load: .ignored, note: "GEMINI.md wins over AGENTS.md. " + unverified) { out.append(s) }
        } else if let s = make(agents, scope: .project, load: .launch, note: unverified) {
            out.append(s)
        }
        if let s = make(home + "/.gemini/GEMINI.md", scope: .user, load: .launch, note: unverified) { out.append(s) }
        return out
    }

    func pi(root: String) -> [InstructionSource] {
        let unverified = "Pi rules are unverified"
        var out: [InstructionSource] = []
        if let s = make(home + "/.pi/agent/AGENTS.md", scope: .user, load: .launch, note: unverified) { out.append(s) }
        for dir in Self.ancestors(of: root) {
            let p = (dir == "/" ? "" : dir) + "/AGENTS.md"
            if let s = make(p, scope: .project, load: .launch, note: unverified) { out.append(s) }
        }
        return out
    }
}
