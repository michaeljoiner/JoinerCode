import Foundation
import JoinerProtocol

/// Decides whether approving a permission prompt is safe from a phone's lock screen. Low means
/// read-only work. Everything else, including anything it cannot parse, is high. Tests and builds
/// are high too: they run project code (build scripts, package scripts, conftest), which an agent
/// can edit first.
public enum RiskClassifier {
    public static func classify(_ a: Attention) -> AttentionRisk? {
        guard a.kind == .permission else { return nil }
        return classify(tool: toolName(fromTitle: a.title), detail: a.detail)
    }

    public static func classify(tool: String?, detail: String?) -> AttentionRisk {
        guard let tool else { return .high }
        switch tool {
        case "Read", "Grep", "Glob", "LS":
            return .low
        case "Bash":
            guard let detail else { return .high }
            return shellIsLow(detail) ? .low : .high
        default:
            return .high
        }
    }

    /// "Allow Bash?" or "Claude needs your permission to use Bash" give "Bash".
    public static func toolName(fromTitle title: String) -> String? {
        for pattern in [#"^Allow ([A-Za-z_]+)\?$"#, #"permission to use ([A-Za-z_]+)"#] {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let r = Range(m.range(at: 1), in: title) else { continue }
            return String(title[r])
        }
        return nil
    }

    // MARK: Shell

    private static let readOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "rg", "grep", "egrep", "fgrep", "wc", "pwd", "which", "stat", "file", "tree",
        "du", "df", "date", "whoami", "sort", "uniq", "cd", "echo", "true", "basename", "dirname", "realpath", "nl",
    ]
    private static let readOnlyGit: Set<String> = ["status", "diff", "log", "show", "rev-parse", "ls-files", "blame", "describe"]

    static func shellIsLow(_ command: String) -> Bool {
        var text = command
        for ok in ["2>&1", ">/dev/null", "> /dev/null", "2>/dev/null", "2> /dev/null", "&>/dev/null"] {
            text = text.replacingOccurrences(of: ok, with: " ")
        }
        // Writes, substitutions, subshells, here-docs and escapes make the command hard to reason about.
        if text.contains(">") || text.contains("`") || text.contains("$(") || text.contains("(") || text.contains("<<") || text.contains("\\") {
            return false
        }
        let segments = text.split(whereSeparator: { "&|;\n".contains($0) }).map(String.init)
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy(segmentIsLow)
    }

    private static func segmentIsLow(_ segment: String) -> Bool {
        let words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // A leading VAR=value changes what runs (PATH=./bin ls, GIT_EXTERNAL_DIFF=./x git diff,
        // DYLD_INSERT_LIBRARIES=… cat), so any assignment prefix is high.
        guard let cmd = words.first, !(cmd.contains("=") && !cmd.hasPrefix("-")) else { return false }
        let args = Array(words.dropFirst())
        // Flags that make an otherwise read-only tool write a file or run another program.
        if args.contains(where: { $0.hasPrefix("--output") || $0.hasPrefix("--pre") || $0.hasPrefix("--exec") || $0.hasPrefix("--ext-diff") }) { return false }
        if (cmd == "sort" || cmd == "tree"), args.contains("-o") { return false }
        let name = (cmd as NSString).lastPathComponent
        switch name {
        case "git":
            var rest = args
            while let f = rest.first, f.hasPrefix("-") {
                rest.removeFirst()
                if f == "-c" { return false }
                if f == "-C", !rest.isEmpty { rest.removeFirst() }
            }
            return rest.first.map(readOnlyGit.contains) ?? false
        case "find":
            return !args.contains { $0 == "-exec" || $0 == "-execdir" || $0 == "-delete" || $0 == "-ok" || $0 == "-okdir"
                || $0.hasPrefix("-fprint") || $0 == "-fls" }
        default:
            if name == "echo" { return true }
            return readOnlyCommands.contains(name)
        }
    }

    // MARK: Destructive commands

    /// Commands that delete or overwrite something for good. It only picks which button is the main one, so a
    /// miss costs nothing but the hint; every command still shows in full.
    public static func destroys(_ command: String) -> Bool {
        if command.range(of: #"(?i)\b(drop\s+(table|database|schema)|truncate\s+table|delete\s+from)\b"#, options: .regularExpression) != nil { return true }
        return command.split(whereSeparator: { "&|;\n()`".contains($0) }).contains { segmentDestroys(String($0)) }
    }

    private static func segmentDestroys(_ segment: String) -> Bool {
        var words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // What only wraps the real command.
        while let w = words.first, ["sudo", "command", "env", "time", "nohup", "xargs", "xcrun", "exec", "$"].contains((w as NSString).lastPathComponent)
            || (w.contains("=") && !w.hasPrefix("-")) || w.hasPrefix("-") { words.removeFirst() }
        guard let cmd = words.first else { return false }
        let args = Array(words.dropFirst())
        func has(_ flags: String...) -> Bool { args.contains { flags.contains($0) } }
        switch (cmd as NSString).lastPathComponent {
        case "rm", "rmdir", "shred", "srm", "mkfs", "dropdb", "unlink": return true
        case "dd": return args.contains { $0.hasPrefix("of=") }
        case "find": return has("-delete") || (has("-exec", "-execdir") && args.contains { ($0 as NSString).lastPathComponent == "rm" })
        case "git":
            if has("clean") || (has("reset") && has("--hard")) || (has("branch") && has("-D")) || has("filter-branch") { return true }
            if has("push") { return args.contains { $0 == "-f" || $0.hasPrefix("--force") || $0 == "--delete" || $0 == "--mirror" || $0.hasPrefix("+") } }
            return has("checkout", "restore") && has(".", "--") || (has("stash") && has("drop", "clear"))
        case "simctl": return has("erase", "delete", "uninstall")
        case "adb": return has("uninstall") || (has("pm") && has("clear"))
        case "diskutil": return args.contains { $0.lowercased().contains("erase") || $0.lowercased().contains("delete") }
        case "gh": return has("delete")
        case "docker": return has("prune", "rm", "rmi")
        case "kubectl": return has("delete")
        case "wrangler", "vercel", "firebase", "aws", "gcloud", "terraform": return args.contains { $0 == "destroy" || $0.contains("delete") || $0 == "rm" }
        default: return false
        }
    }
}
