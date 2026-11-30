import Foundation
import JoinerProtocol

public struct InstructionLinter: Sendable {
    let git: Git
    let home: String

    public init(git: Git, home: String = NSHomeDirectory()) { self.git = git; self.home = home }

    struct FileInfo {
        var path: String
        var text: String
        var isLocal: Bool
        /// Loaded at launch by Claude (CLAUDE.md family or a rule without `paths:`).
        var launch: Bool
        var rulePaths: [String]?
        var pathsLine: Int?
    }

    func collect(root: String) -> [FileInfo] {
        var out: [FileInfo] = []
        func add(_ path: String, local: Bool = false, launch: Bool) {
            guard let t = InstructionText.read(path) else { return }
            out.append(FileInfo(path: path, text: t, isLocal: local, launch: launch))
        }
        add(root + "/CLAUDE.md", launch: true)
        add(root + "/CLAUDE.local.md", local: true, launch: true)
        add(root + "/.claude/CLAUDE.md", launch: true)
        add(root + "/AGENTS.md", launch: false)
        add(root + "/GEMINI.md", launch: false)
        for f in InstructionText.markdownFiles(under: root + "/.claude/rules").sorted() {
            guard let t = InstructionText.read(f) else { continue }
            let fm = InstructionText.frontmatter(t)
            var info = FileInfo(path: f, text: t, isLocal: false, launch: fm.paths == nil)
            info.rulePaths = fm.paths; info.pathsLine = fm.pathsLine
            out.append(info)
        }
        for f in InstructionText.nestedClaudeFiles(root: root).sorted() {
            add(f, local: (f as NSString).lastPathComponent == "CLAUDE.local.md", launch: false)
        }
        return out
    }

    public func lint(project: Project) async -> [LintFinding] {
        let root = URL(fileURLWithPath: project.rootPath).standardized.path
        let files = collect(root: root)
        var findings: [LintFinding] = []

        for f in files {
            let lines = InstructionText.lineCount(f.text)
            if lines > 200 {
                findings.append(LintFinding(ruleID: "too-many-lines", severity: .warning, path: f.path,
                                            message: "\(lines) lines. Files over 200 lines get followed less reliably."))
            }
            if f.text.utf8.count > 40 * 1024 {
                findings.append(LintFinding(ruleID: "file-too-large", severity: .warning, path: f.path,
                                            message: "\(f.text.utf8.count / 1024) KB. Keep instruction files under 40 KB."))
            }
            findings += importFindings(f, root: root)
            findings += deadReferences(f, root: root)
        }
        findings += duplicates(files)
        findings += await localIgnore(files, root: root)
        findings += globFindings(files, root: root)
        findings += openCodeDoubleLoad(files)
        return findings
    }

    // MARK: Imports

    func importFindings(_ f: FileInfo, root: String) -> [LintFinding] {
        var out: [LintFinding] = []
        var reported = Set<String>()
        func walk(_ file: String, text: String, hop: Int, stack: [String]) {
            let clean = InstructionText.stripComments(text, keepLines: true)
            for imp in InstructionText.imports(in: clean) {
                let target = InstructionText.resolveImport(imp.ref, from: file, home: home)
                let key = "\(file):\(imp.line)"
                if hop > 4 {
                    if reported.insert(key).inserted {
                        out.append(LintFinding(ruleID: "import-depth", severity: .error, path: file, line: imp.line,
                                               message: "Import @\(imp.ref) is more than 4 hops deep and will not load."))
                    }
                    continue
                }
                guard InstructionText.exists(target) else {
                    if reported.insert(key).inserted {
                        out.append(LintFinding(ruleID: "broken-import", severity: .error, path: file, line: imp.line,
                                               message: "Import @\(imp.ref) does not exist."))
                    }
                    continue
                }
                if stack.contains(target) { continue }
                if let t = InstructionText.read(target) { walk(target, text: t, hop: hop + 1, stack: stack + [target]) }
            }
        }
        walk(f.path, text: f.text, hop: 1, stack: [f.path])
        return out
    }

    // MARK: Dead references

    private static let extRE = try? NSRegularExpression(pattern: "\\.[A-Za-z][A-Za-z0-9]{0,7}$")
    private static let tickRE = try? NSRegularExpression(pattern: "`([^`\\n]+)`")

    static func candidatePath(_ raw: String) -> String? {
        var t = raw
        if let r = t.range(of: ":\\d+(:\\d+)?$", options: .regularExpression) { t.removeSubrange(r) }
        if let h = t.firstIndex(of: "#") { t = String(t[..<h]) }
        guard !t.isEmpty, t.contains("/"), !t.contains("://") else { return nil }
        if t.rangeOfCharacter(from: CharacterSet(charactersIn: " \t*?{}<>$|=(),;\"'\\[]")) != nil { return nil }
        if t.hasPrefix("~") || t.hasPrefix("-") || t.hasPrefix("@") || t.hasPrefix("/") || t.hasPrefix("..") { return nil }
        if t.hasPrefix("./") { t.removeFirst(2) }
        let last = t.split(separator: "/").last.map(String.init) ?? ""
        let hasExt = extRE?.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)) != nil
        guard hasExt || t.hasSuffix("/") else { return nil }
        return t
    }

    func deadReferences(_ f: FileInfo, root: String) -> [LintFinding] {
        guard let re = Self.tickRE else { return [] }
        var out: [LintFinding] = []
        let dir = (f.path as NSString).deletingLastPathComponent
        var inFence = false
        let text = InstructionText.stripComments(f.text, keepLines: true)
        for (idx, line) in text.components(separatedBy: "\n").enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle(); continue }
            if inFence || !line.contains("`") { continue }
            let ns = line as NSString
            var missing: [String] = []
            for m in re.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                guard let cand = Self.candidatePath(ns.substring(with: m.range(at: 1))) else { continue }
                let fm = FileManager.default
                if fm.fileExists(atPath: dir + "/" + cand) || fm.fileExists(atPath: root + "/" + cand) { continue }
                missing.append(cand)
            }
            if !missing.isEmpty {
                out.append(LintFinding(ruleID: "dead-reference", severity: .warning, path: f.path, line: idx + 1,
                                       message: "References \(missing.map { "`\($0)`" }.joined(separator: ", ")), which does not exist.",
                                       fixID: "remove-line:\(idx + 1)@\(Self.lineHash(line)):\(f.path)", fixTitle: "Remove line"))
            }
        }
        return out
    }

    // MARK: Duplicates

    func duplicates(_ files: [FileInfo]) -> [LintFinding] {
        var firstSeen: [String: (path: String, line: Int)] = [:]
        var out: [LintFinding] = []
        for f in files where f.launch {
            var inFence = false
            var local = Set<String>()
            for (idx, raw) in InstructionText.stripComments(f.text, keepLines: true).components(separatedBy: "\n").enumerated() {
                let t = raw.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle(); continue }
                if inFence || t.count < 8 || t.hasPrefix("---") || t.hasPrefix("#") { continue }
                if let first = firstSeen[t], first.path != f.path {
                    if local.insert(t).inserted {
                        out.append(LintFinding(ruleID: "duplicate-line", severity: .info, path: f.path, line: idx + 1,
                                               message: "Same line appears at \((first.path as NSString).lastPathComponent):\(first.line). Both load at launch."))
                    }
                } else if firstSeen[t] == nil {
                    firstSeen[t] = (f.path, idx + 1)
                }
            }
        }
        return out
    }

    // MARK: Local file ignore, globs, OpenCode

    func localIgnore(_ files: [FileInfo], root: String) async -> [LintFinding] {
        var out: [LintFinding] = []
        for f in files where f.isLocal {
            guard let r = try? await git.run(["check-ignore", "-q", f.path], cwd: root), r.exitCode == 1 else { continue }
            out.append(LintFinding(ruleID: "local-not-ignored", severity: .warning, path: f.path,
                                   message: "CLAUDE.local.md is personal and is not git-ignored.",
                                   fixID: "add-gitignore:0:\(f.path)", fixTitle: "Add to .gitignore"))
        }
        return out
    }

    func globFindings(_ files: [FileInfo], root: String) -> [LintFinding] {
        let withPaths = files.filter { ($0.rulePaths ?? []).isEmpty == false }
        guard !withPaths.isEmpty else { return [] }
        let all = InstructionText.walk(root)
        var out: [LintFinding] = []
        for f in withPaths {
            for g in f.rulePaths ?? [] {
                let m = GlobMatcher(patterns: [g])
                if !m.invalidPatterns.isEmpty {
                    out.append(LintFinding(ruleID: "glob-invalid", severity: .warning, path: f.path, line: f.pathsLine,
                                           message: "paths glob `\(g)` is not a valid pattern, so it matches nothing."))
                    continue
                }
                if !all.contains(where: { m.matches($0) }) {
                    out.append(LintFinding(ruleID: "glob-no-match", severity: .warning, path: f.path, line: f.pathsLine,
                                           message: "paths glob `\(g)` matches no file in the project."))
                }
            }
        }
        return out
    }

    func openCodeDoubleLoad(_ files: [FileInfo]) -> [LintFinding] {
        let global = home + "/.claude/CLAUDE.md"
        guard InstructionText.exists(global), !InstructionText.exists(home + "/.config/opencode/AGENTS.md"),
              let own = files.first(where: { ($0.path as NSString).lastPathComponent == "CLAUDE.md" || ($0.path as NSString).lastPathComponent == "AGENTS.md" })
        else { return [] }
        return [LintFinding(ruleID: "opencode-double-load", severity: .info, path: own.path,
                            message: "OpenCode also loads ~/.claude/CLAUDE.md alongside this project file. Set OPENCODE_DISABLE_CLAUDE_CODE_PROMPT=1 to stop the global one loading.")]
    }

    // MARK: Fixes

    /// FNV-1a 64 of a line's text, in hex: the remove-line fix only deletes the line it was offered for.
    static func lineHash(_ line: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in line.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    public func apply(project: Project, fixID: String) throws {
        let root = URL(fileURLWithPath: project.rootPath).standardized.path
        let parts = fixID.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let lineField = parts.count == 3 ? parts[1].split(separator: "@", maxSplits: 1).map(String.init) : []
        guard parts.count == 3, let first = lineField.first, let line = Int(first) else { throw WorkspaceError.invalidArgument("Unknown fix \(fixID).") }
        let expectedHash = lineField.count == 2 ? lineField[1] : nil
        let path = URL(fileURLWithPath: parts[2]).standardized.path
        guard path.hasPrefix(root + "/") else { throw WorkspaceError.invalidArgument("Fix path is outside the project.") }
        switch parts[0] {
        case "remove-line":
            guard let text = InstructionText.read(path) else { throw WorkspaceError.invalidArgument("Cannot read \(path).") }
            var lines = text.components(separatedBy: "\n")
            guard line >= 1, line <= lines.count else { throw WorkspaceError.invalidArgument("Line \(line) no longer exists.") }
            // The file may have changed since the lint ran: only remove the line the fix was offered for.
            guard let expectedHash, Self.lineHash(lines[line - 1]) == expectedHash else {
                throw WorkspaceError.invalidArgument("Line \(line) changed since the check ran. Run the check again.")
            }
            lines.remove(at: line - 1)
            try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        case "add-gitignore":
            let rel = String(path.dropFirst(root.count + 1))
            let ignore = root + "/.gitignore"
            var text = InstructionText.read(ignore) ?? ""
            let entry = rel.contains("/") ? "/" + rel : rel
            if text.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == entry || $0.trimmingCharacters(in: .whitespaces) == rel }) { return }
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += entry + "\n"
            try Data(text.utf8).write(to: URL(fileURLWithPath: ignore), options: .atomic)
        default:
            throw WorkspaceError.invalidArgument("Unknown fix \(fixID).")
        }
    }
}
