import Foundation

// MARK: Bash guard (coordinator)

/// The coordinator's shell, fail closed. A command line is accepted only when it is written in a small
/// subset of shell this guard parses completely, and every command in it is a known reader used with
/// options known to be safe. Anything else is refused with a short reason; the coordinator can ask a
/// worker to run it. A guard that understood all of shell and denied the bad parts kept losing (comments,
/// `$'…'`, CR LF, combining marks, abbreviated long options, programs named like readers).
///
/// The accepted grammar, read one Unicode scalar at a time (never `Character`, which glues CR LF and
/// combining marks onto their neighbours):
/// - Words: plain ASCII characters, `'single quotes'` (no escapes inside), `"double quotes"` (only
///   `\"` and `\\` escapes; no `$`, backtick or other backslash), and `\x` for one printable ASCII
///   character outside quotes. Non-ASCII is allowed only inside quotes.
/// - Commands are separated by `|`, `||`, `&&`, `;` and newline, and every one is checked.
/// - The only redirections are `2>&1` and `2>/dev/null`.
/// - Refused outright: control characters other than newline and tab, `$` in any form, backticks,
///   `#` starting a word (a comment), `<`, any other `>`, a lone `&`, `( ) { }`, line continuations,
///   a word starting with `=`, an assignment before a command, and an unquoted wildcard in a word that
///   starts with a wildcard or `-` (its expansion could become an option).
/// - The command name is a bare allowed name, or an absolute path in /bin, /usr/bin, /usr/local/bin or
///   /opt/homebrew/bin ending in an allowed name. Nothing that runs its arguments or stdin as a program
///   (env, xargs, time, nice, nohup, command, exec, eval, sh, bash, zsh, sudo, interpreters) is allowed.
enum BashWriteGuard {
    /// A short reason when the command is not known to be read-only, or nil when it only reads.
    static func denyReason(_ command: String) -> String? {
        switch parse(command) {
        case .failure(let r): return r.text
        case .success(let commands):
            for words in commands { if let r = check(words) { return r } }
            return nil
        }
    }

    static let allowedSummary = "ls, cat, head, tail, wc, rg, grep, find (no -exec or -delete), fd, jq, sed -n with a line range, "
        + "git status/log/diff/show/blame/grep and other read-only git, gh pr view/list/checks/diff, gh run view/list, "
        + "gh issue view/list, pipes between them, and 2>&1 or 2>/dev/null"

    struct Refusal: Error { var text: String }

    private static func grammar(_ what: String) -> Refusal {
        Refusal(text: "The coordinator's shell takes plain read-only commands only: \(what). Ask a worker to run anything else with message_send or agent_spawn.")
    }

    private static func refuse(_ what: String) -> String {
        "\(what) is not on the coordinator's read-only list (\(allowedSummary)). Ask a worker to run it with message_send or agent_spawn."
    }

    // MARK: Parsing

    struct Word: Equatable {
        var text: String
        /// An unquoted `*`, `?` or `[`.
        var glob = false
    }

    /// The commands of a line, each a list of words, or why the line is outside the accepted grammar.
    static func parse(_ command: String) -> Result<[[Word]], Refusal> {
        let s = Array(command.unicodeScalars)
        var commands: [[Word]] = []
        var words: [Word] = []
        var cur = ""
        var inWord = false
        var glob = false
        var wordStart = 0          // index in `s` where the current word began

        func isControl(_ c: Unicode.Scalar) -> Bool { (c.value < 0x20 && c != "\n" && c != "\t") || c.value == 0x7F }
        func startWord(at i: Int) {
            if !inWord { inWord = true; wordStart = i }
        }
        func endWord() -> Refusal? {
            guard inWord else { return nil }
            // `*.swift` could expand to a file named `--output=x`; `Sources/*.swift` can't start with `-`.
            if glob, let f = cur.unicodeScalars.first, ["*", "?", "[", "-"].contains(f) {
                return grammar("quote a wildcard pattern that starts the word (\(cur))")
            }
            words.append(Word(text: cur, glob: glob))
            cur = ""; inWord = false; glob = false
            return nil
        }
        func endCommand() {
            if !words.isEmpty { commands.append(words) }
            words = []
        }

        var i = 0
        while i < s.count {
            let c = s[i]
            if isControl(c) { return .failure(grammar("control characters (such as carriage return or NUL) are not allowed")) }
            if c.value > 0x7E { return .failure(grammar("non-ASCII characters are only allowed inside quotes")) }
            let next: Unicode.Scalar? = i + 1 < s.count ? s[i + 1] : nil
            switch c {
            case " ", "\t":
                if let r = endWord() { return .failure(r) }
            case "\n", ";":
                if let r = endWord() { return .failure(r) }
                endCommand()
            case "|":
                if let r = endWord() { return .failure(r) }
                if next == "|" { i += 1 } else if next == "&" { return .failure(grammar("|& is not allowed")) }
                endCommand()
            case "&":
                guard next == "&" else { return .failure(grammar("& (background jobs and & redirections) is not allowed")) }
                if let r = endWord() { return .failure(r) }
                i += 1
                endCommand()
            case "'":
                startWord(at: i)
                var j = i + 1
                while j < s.count, s[j] != "'" {
                    if isControl(s[j]) { return .failure(grammar("control characters are not allowed")) }
                    cur.unicodeScalars.append(s[j]); j += 1
                }
                guard j < s.count else { return .failure(grammar("unterminated single quote")) }
                i = j
            case "\"":
                startWord(at: i)
                var j = i + 1
                var closed = false
                while j < s.count {
                    let d = s[j]
                    if d == "\"" { closed = true; break }
                    if isControl(d) { return .failure(grammar("control characters are not allowed")) }
                    if d == "$" || d == "`" { return .failure(grammar("$ and backticks are not allowed, even in double quotes; use single quotes")) }
                    if d == "\\" {
                        guard j + 1 < s.count, s[j + 1] == "\"" || s[j + 1] == "\\" else {
                            return .failure(grammar("inside double quotes only \\\" and \\\\ are allowed; use single quotes"))
                        }
                        cur.unicodeScalars.append(s[j + 1]); j += 2; continue
                    }
                    cur.unicodeScalars.append(d); j += 1
                }
                guard closed else { return .failure(grammar("unterminated double quote")) }
                i = j
            case "\\":
                guard let n = next else { return .failure(grammar("a trailing backslash is not allowed")) }
                guard n.value >= 0x20, n.value <= 0x7E else { return .failure(grammar("line continuations and escaped control characters are not allowed")) }
                startWord(at: i)
                cur.unicodeScalars.append(n)
                i += 1
            case "$": return .failure(grammar("$ (variables, $(…), $'…') is not allowed"))
            case "`": return .failure(grammar("backticks are not allowed"))
            case "(", ")", "{", "}": return .failure(grammar("( ) { } (subshells, groups, brace expansion) are not allowed; quote them if they are text"))
            case "<": return .failure(grammar("input redirection and here-documents are not allowed; pass the file name instead"))
            case ">":
                // Only `2>&1` and `2>/dev/null`: the word so far must be exactly an unquoted `2`.
                guard inWord, cur == "2", i - wordStart == 1 else {
                    return .failure(grammar("redirecting output is not allowed (only 2>&1 and 2>/dev/null)"))
                }
                var j = i + 1
                if j < s.count, s[j] == "&" {
                    guard j + 1 < s.count, s[j + 1] == "1" else { return .failure(grammar("only 2>&1 is allowed")) }
                    j += 2
                } else {
                    while j < s.count, s[j] == " " || s[j] == "\t" { j += 1 }
                    let target = Array("/dev/null".unicodeScalars)
                    guard j + target.count <= s.count, Array(s[j..<(j + target.count)]) == target else {
                        return .failure(grammar("redirecting output is not allowed (only 2>&1 and 2>/dev/null)"))
                    }
                    j += target.count
                }
                if j < s.count, ![" ", "\t", "\n", ";", "|", "&"].contains(s[j]) {
                    return .failure(grammar("redirecting output is not allowed (only 2>&1 and 2>/dev/null)"))
                }
                cur = ""; inWord = false; glob = false
                i = j
                continue
            case "#":
                if !inWord { return .failure(grammar("comments (# at the start of a word) are not allowed")) }
                cur.unicodeScalars.append(c)
            case "=":
                if !inWord { return .failure(grammar("a word starting with = is not allowed")) }
                cur.unicodeScalars.append(c)
            case "*", "?", "[":
                startWord(at: i)
                glob = true
                cur.unicodeScalars.append(c)
            default:
                startWord(at: i)
                cur.unicodeScalars.append(c)
            }
            i += 1
        }
        if let r = endWord() { return .failure(r) }
        endCommand()
        return .success(commands)
    }

    // MARK: Commands

    static let allowedDirectories: Set<String> = ["/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]

    /// Readers with no option that writes a file or runs a program.
    static let plainReaders: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "pwd", "echo", "basename", "dirname", "realpath", "readlink", "cut", "tr", "nl",
        "column", "fold", "rev", "paste", "stat", "du", "df", "whoami", "uname", "sw_vers", "uptime", "which", "ps", "lsof",
        "printenv", "md5", "shasum", "strings", "od", "hexdump", "mdls", "mdfind", "cd", "true", "false", "sleep", "jq",
        "grep", "egrep", "fgrep",
    ]

    /// Every command name the guard knows, for the tests and the prompt.
    static var allowedCommands: Set<String> {
        plainReaders.union(["printf", "date", "uniq", "sort", "rg", "fd", "find", "tree", "sed", "git", "gh", "xcrun", "adb", "plutil", "defaults"])
    }

    static func check(_ words: [Word]) -> String? {
        guard let first = words.first else { return nil }
        if first.glob { return refuse("A wildcard as the command name") }
        var name = first.text
        if name.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil {
            return grammar("setting variables before a command is not allowed").text
        }
        if name.contains("/") {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            let dir = parts.dropLast().joined(separator: "/")
            guard name.hasPrefix("/"), allowedDirectories.contains(dir), let last = parts.last, !last.isEmpty else {
                return refuse("A program given by path (\(name))")
            }
            name = String(last)
        }
        let args = words.dropFirst().map(\.text)
        if plainReaders.contains(name) { return nil }
        switch name {
        case "printf": return args.contains { $0.hasPrefix("-v") } ? refuse("printf -v") : nil
        case "date": return dateReason(args)
        case "uniq": return args.filter { !$0.hasPrefix("-") }.count > 1 ? refuse("uniq with an output file") : nil
        case "sort": return sortReason(args)
        case "rg": return optionReason("rg", args, dangerousLong: ["--pre", "--pre-glob", "--hostname-bin", "--search-zip"], dangerousShort: "z")
        case "fd": return optionReason("fd", args, dangerousLong: ["--exec", "--exec-batch"], dangerousShort: "xX")
        case "tree": return optionReason("tree", args, dangerousLong: ["--output"], dangerousShort: "oR")
        case "find": return findReason(args)
        case "sed": return sedReason(args)
        case "git": return gitReason(args)
        case "gh": return ghReason(args)
        case "xcrun":
            let ok: Set<String> = ["-j", "--json", "-v", "devices", "devicetypes", "runtimes", "pairs", "available", "booted"]
            guard args.count >= 2, args[0] == "simctl", args[1] == "list", args.dropFirst(2).allSatisfy(ok.contains) else {
                return refuse("xcrun " + args.prefix(2).joined(separator: " "))
            }
            return nil
        case "adb":
            return args == ["devices"] || args == ["devices", "-l"] ? nil : refuse("adb " + args.prefix(1).joined())
        case "plutil":
            guard let o = args.first, o == "-p" || o == "-lint", !args.dropFirst().contains(where: { $0.hasPrefix("-") }) else {
                return refuse("plutil " + (args.first ?? ""))
            }
            return nil
        case "defaults":
            guard args.first == "read", !args.dropFirst().contains(where: { $0.hasPrefix("-") && $0 != "-g" }) else {
                return refuse("defaults " + (args.first ?? ""))
            }
            return nil
        default:
            return refuse(name)
        }
    }

    /// Long option `opt` (before any `=`) is, or abbreviates, one of `names`. Git and GNU tools accept any
    /// unique prefix, so `--o` and `--out` count as `--output`.
    static func abbreviates(_ opt: String, _ names: Set<String>) -> Bool {
        let n = opt.split(separator: "=", maxSplits: 1).first.map(String.init) ?? opt
        return names.contains { $0 == n || (n.count >= 3 && $0.hasPrefix(n)) }
    }

    /// The letters of a short option bundle (`-nO` gives n, O), or nil for a long option or operand.
    static func shortLetters(_ arg: String) -> [Character]? {
        guard arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.count > 1 else { return nil }
        return Array(arg.dropFirst())
    }

    /// Options before `--`, refusing the dangerous long ones (and their abbreviations) and any short
    /// bundle containing a dangerous letter.
    private static func optionReason(_ cmd: String, _ args: [String], dangerousLong: Set<String>, dangerousShort: String) -> String? {
        for a in args {
            if a == "--" { break }
            if a.hasPrefix("--") {
                if abbreviates(a, dangerousLong) { return refuse("\(cmd) \(a)") }
            } else if let letters = shortLetters(a), letters.contains(where: dangerousShort.contains) {
                return refuse("\(cmd) \(a)")
            }
        }
        return nil
    }

    private static func dateReason(_ args: [String]) -> String? {
        for a in args where !(a == "-u" || a == "-R" || a.hasPrefix("+")) { return refuse("date \(a) (only date, -u, -R and +format)") }
        return nil
    }

    private static func sortReason(_ args: [String]) -> String? {
        let safeLong: Set<String> = ["--reverse", "--numeric-sort", "--unique", "--ignore-case", "--human-numeric-sort",
                                     "--version-sort", "--stable", "--key", "--field-separator", "--general-numeric-sort",
                                     "--month-sort", "--dictionary-order", "--ignore-leading-blanks", "--check", "--zero-terminated"]
        let safeShort = Set("bdfgiMnrRsuVchz")
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { break }
            if a.hasPrefix("--") {
                let n = a.split(separator: "=", maxSplits: 1).first.map(String.init) ?? a
                guard safeLong.contains(n) else { return refuse("sort \(a)") }
                if !a.contains("="), n == "--key" || n == "--field-separator" { i += 1 }
            } else if let letters = shortLetters(a) {
                for (k, ch) in letters.enumerated() {
                    if ch == "k" || ch == "t" {
                        if k == letters.count - 1 { i += 1 }
                        break
                    }
                    guard safeShort.contains(ch) else { return refuse("sort -\(ch)") }
                }
            }
            i += 1
        }
        return nil
    }

    private static func findReason(_ args: [String]) -> String? {
        let primaries: Set<String> = [
            "-name", "-iname", "-path", "-ipath", "-wholename", "-type", "-maxdepth", "-mindepth", "-mtime", "-mmin",
            "-ctime", "-cmin", "-atime", "-amin", "-newer", "-size", "-empty", "-print", "-print0", "-prune", "-not",
            "-and", "-or", "-a", "-o", "-depth", "-d", "-regex", "-iregex", "-L", "-H", "-P", "-E", "-x", "-xdev", "-s",
            "-follow", "-perm", "-user", "-group", "-links", "-lname", "-ilname", "-true", "-false", "-ls",
        ]
        for a in args where a.hasPrefix("-") && a.count > 1 {
            // Numbers (`-mtime -7`, `-size -10k`, `-perm -644`) are values, never primaries.
            if a.dropFirst().first.map({ $0.isNumber || $0 == "+" }) == true { continue }
            guard primaries.contains(a) else { return refuse("find \(a)") }
        }
        return nil
    }

    /// Only printing line ranges: `sed -n 1,20p file`. Scripts can write (`w`), run (`e`) or read anything.
    private static func sedReason(_ args: [String]) -> String? {
        var sawN = false
        var script: String?
        for a in args {
            if script == nil, let letters = shortLetters(a) {
                guard letters.allSatisfy({ "nEr".contains($0) }) else { return refuse("sed \(a)") }
                if letters.contains("n") { sawN = true }
                continue
            }
            if script == nil { script = a; continue }
            if a.hasPrefix("-") { return refuse("sed \(a)") }
        }
        guard sawN, let script, script.range(of: #"^(\$|[0-9]+)(,(\$|[0-9]+))?p$"#, options: .regularExpression) != nil else {
            return refuse("sed with a script (only sed -n START,ENDp file)")
        }
        return nil
    }

    // MARK: git and gh

    /// Options no git subcommand may take, compared by unique prefix the way git does: they write a file,
    /// run a configured or given program, or point git somewhere else.
    static let gitDangerous: Set<String> = [
        "--output", "--ext-diff", "--textconv", "--open-files-in-pager", "--exec", "--upload-pack", "--receive-pack",
        "--filters", "--paginate", "--git-dir", "--work-tree", "--exec-path", "--config", "--config-env", "--edit",
    ]
    static let gitReads: Set<String> = [
        "status", "log", "diff", "show", "blame", "rev-parse", "ls-files", "ls-tree", "shortlog", "describe", "merge-base",
        "rev-list", "cat-file", "show-ref", "for-each-ref", "grep", "version", "count-objects", "name-rev", "whatchanged",
        "range-diff", "check-ignore", "check-attr", "cherry", "diff-tree", "branch", "tag", "remote", "reflog", "worktree", "stash",
    ]

    private static func gitReason(_ args: [String]) -> String? {
        var i = 0
        while i < args.count, args[i].hasPrefix("-") {
            let o = args[i]
            if o == "-C", i + 1 < args.count { i += 2; continue }
            if ["--no-pager", "-P", "--no-optional-locks", "--literal-pathspecs", "--no-replace-objects"].contains(o) { i += 1; continue }
            return refuse("git \(o)")
        }
        guard i < args.count else { return nil }
        let sub = args[i], rest = Array(args.dropFirst(i + 1))
        guard gitReads.contains(sub) else { return refuse("git \(sub)") }
        for a in rest {
            if a == "--" { break }
            if a.hasPrefix("--"), abbreviates(a, gitDangerous) { return refuse("git \(sub) \(a)") }
            // `git grep -O<program>` opens the matches with that program.
            if sub == "grep", let letters = shortLetters(a), letters.contains("O") { return refuse("git grep \(a)") }
        }
        let plain = rest.filter { !$0.hasPrefix("-") }
        switch sub {
        case "branch":
            return listingReason("git branch", rest,
                                 allowed: ["-a", "-r", "-v", "-vv", "--all", "--remotes", "--verbose", "--list", "-l", "--show-current",
                                           "--merged", "--no-merged", "--contains", "--no-contains", "--points-at", "--sort", "--format",
                                           "--color", "--no-color", "--column", "--no-column", "-i", "--ignore-case", "--omit-empty", "--abbrev"],
                                 takesValue: ["--merged", "--no-merged", "--contains", "--no-contains", "--points-at", "--sort", "--format"])
        case "tag":
            return listingReason("git tag", rest,
                                 allowed: ["-l", "--list", "-n", "--sort", "--contains", "--no-contains", "--points-at", "--merged",
                                           "--no-merged", "--format", "--column", "--no-column", "-i", "--ignore-case", "--color"],
                                 takesValue: ["--sort", "--contains", "--no-contains", "--points-at", "--merged", "--no-merged", "--format"])
        case "remote":
            let ok = rest.isEmpty || rest == ["-v"] || rest == ["--verbose"]
                || (plain.first == "get-url" && rest.allSatisfy { !$0.hasPrefix("-") || $0 == "--all" || $0 == "--push" })
                || (plain.first == "show" && rest.allSatisfy { !$0.hasPrefix("-") || $0 == "-n" })
            return ok ? nil : refuse("git remote " + rest.joined(separator: " "))
        case "reflog":
            if let f = plain.first, f != "show", !f.contains("@"), f != "HEAD" { return refuse("git reflog \(f)") }
        case "worktree":
            guard rest.first == "list", rest.dropFirst().allSatisfy({ ["--porcelain", "-v", "--verbose", "-z"].contains($0) }) else {
                return refuse("git worktree " + (rest.first ?? ""))
            }
        case "stash":
            guard let f = rest.first, f == "list" || f == "show" else { return refuse("git stash " + (rest.first ?? "")) }
        default:
            break
        }
        return nil
    }

    /// `git branch` and `git tag` list only: known options, and names only as `--list` patterns or as
    /// the value of a filter option. A bare name would create a branch or tag.
    private static func listingReason(_ cmd: String, _ rest: [String], allowed: Set<String>, takesValue: Set<String>) -> String? {
        let listing = rest.contains("--list") || rest.contains("-l")
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if a.hasPrefix("-") {
                let n = a.split(separator: "=", maxSplits: 1).first.map(String.init) ?? a
                let numbered = cmd == "git tag" && a.range(of: "^-n[0-9]+$", options: .regularExpression) != nil
                guard allowed.contains(n) || numbered else { return refuse("\(cmd) \(a)") }
                if takesValue.contains(n), !a.contains("="), i + 1 < rest.count, !rest[i + 1].hasPrefix("-") { i += 1 }
            } else if !listing {
                return refuse("\(cmd) \(a) (that creates it; to list, add --list)")
            }
            i += 1
        }
        return nil
    }

    static let ghReads: [String: Set<String>] = [
        "pr": ["view", "list", "checks", "diff", "status"], "issue": ["view", "list", "status"],
        "run": ["view", "list"], "repo": ["view"], "release": ["view", "list"], "auth": ["status"],
        "search": ["prs", "issues", "code", "repos", "commits"], "workflow": ["view", "list"],
    ]

    private static func ghReason(_ args: [String]) -> String? {
        guard args.count >= 2, let subs = ghReads[args[0]], subs.contains(args[1]) else {
            return refuse("gh " + args.prefix(2).joined(separator: " "))
        }
        return nil
    }
}
