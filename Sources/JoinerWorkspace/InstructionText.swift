import Foundation

/// Shared text helpers for the resolver and linter.
enum InstructionText {
    static let maxReadBytes = 1024 * 1024

    /// Reads a regular file (symlinks followed), at most `maxReadBytes`. An import of `/dev/zero`, a FIFO
    /// or a socket in a hostile repo's CLAUDE.md must not hang or exhaust the daemon. Opened non-blocking
    /// and checked with fstat, so the file can't be swapped for a FIFO between the check and the read.
    static func read(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let want = min(Int(st.st_size), maxReadBytes)
        var data = Data(count: want)
        var got = 0
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return want == 0 }
            while got < want {
                let n = Darwin.read(fd, base + got, want - got)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                got += n
            }
            return true
        }
        guard ok else { return nil }
        return String(decoding: data.prefix(got), as: UTF8.self)
    }

    /// A regular file (symlinks followed). Devices, FIFOs and sockets don't count.
    static func exists(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// UTF-8 bytes / 3.6, rounded.
    static func tokens(_ text: String) -> Int { Int((Double(text.utf8.count) / 3.6).rounded()) }

    static func lineCount(_ text: String) -> Int {
        if text.isEmpty { return 0 }
        var n = 0
        for b in text.utf8 where b == 10 { n += 1 }
        if !text.hasSuffix("\n") { n += 1 }
        return n
    }

    private static let comment = try? NSRegularExpression(pattern: "^[ \\t]*<!--[\\s\\S]*?-->[ \\t]*$\\n?", options: [.anchorsMatchLines])

    /// Removes block-level HTML comments (they start a line). With `keepLines` the line count is preserved.
    static func stripComments(_ text: String, keepLines: Bool) -> String {
        guard text.contains("<!--"), let re = comment else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            if keepLines {
                let removed = ns.substring(with: m.range)
                out += String(repeating: "\n", count: removed.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) })
            }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    // MARK: Frontmatter

    struct Frontmatter {
        var paths: [String]?
        /// 1-based line of the `paths:` key.
        var pathsLine: Int?
        var body: String
    }

    static func frontmatter(_ text: String) -> Frontmatter {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let close = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return Frontmatter(paths: nil, pathsLine: nil, body: text)
        }
        var paths: [String]?
        var pathsLine: Int?
        var i = 1
        while i < close {
            let line = lines[i]
            if line.hasPrefix("paths:") {
                pathsLine = i + 1
                let rest = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                var items: [String] = []
                if rest.isEmpty {
                    var j = i + 1
                    while j < close, lines[j].trimmingCharacters(in: .whitespaces).hasPrefix("-") {
                        items.append(String(lines[j].trimmingCharacters(in: .whitespaces).dropFirst()))
                        j += 1
                    }
                } else if rest.hasPrefix("[") {
                    items = rest.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",").map(String.init)
                } else {
                    items = rest.split(separator: ",").map(String.init)
                }
                paths = items.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) }.filter { !$0.isEmpty }
            }
            i += 1
        }
        let body = lines[(close + 1)...].joined(separator: "\n")
        return Frontmatter(paths: paths, pathsLine: pathsLine, body: body)
    }

    // MARK: Imports

    struct ImportRef: Equatable {
        var line: Int
        var ref: String
    }

    private static let spans = try? NSRegularExpression(pattern: "`[^`\\n]*`")
    private static let importRE = try? NSRegularExpression(pattern: "(?<![\\w@`/.])@([^\\s@`<>()\\[\\]\"']+)")

    /// `@path` imports outside code spans and fences. Input should have comments blanked with `keepLines`.
    static func imports(in text: String) -> [ImportRef] {
        guard let spans, let importRE else { return [] }
        var out: [ImportRef] = []
        var inFence = false
        for (idx, raw) in text.components(separatedBy: "\n").enumerated() {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle(); continue }
            if inFence || !raw.contains("@") { continue }
            var line = raw as NSString
            for m in spans.matches(in: raw, range: NSRange(location: 0, length: line.length)).reversed() {
                line = line.replacingCharacters(in: m.range, with: String(repeating: " ", count: m.range.length)) as NSString
            }
            for m in importRE.matches(in: line as String, range: NSRange(location: 0, length: line.length)) {
                var ref = line.substring(with: m.range(at: 1))
                while let l = ref.last, ".,;:!?".contains(l) { ref.removeLast() }
                let hasExt = ref.range(of: "\\.[A-Za-z0-9]+$", options: .regularExpression) != nil
                guard !ref.isEmpty, ref.contains("/") || hasExt || ref.hasPrefix("~") else { continue }
                if ref.contains("://") { continue }
                out.append(ImportRef(line: idx + 1, ref: ref))
            }
        }
        return out
    }

    static func resolveImport(_ ref: String, from file: String, home: String) -> String {
        let url: URL
        if ref.hasPrefix("~/") { url = URL(fileURLWithPath: home + "/" + ref.dropFirst(2)) }
        else if ref.hasPrefix("/") { url = URL(fileURLWithPath: ref) }
        else { url = URL(fileURLWithPath: ((file as NSString).deletingLastPathComponent as NSString).appendingPathComponent(ref)) }
        return url.standardized.path
    }

    // MARK: Walking

    static let skipDirs: Set<String> = [".git", "node_modules", ".build", "Pods", ".joiner", "DerivedData", "build", "dist",
                                       ".venv", "venv", "target", ".next", ".swiftpm"]

    /// Repo-relative file paths, skipping heavy and hidden directories (except `.claude` and `.github`).
    static func walk(_ root: String, maxFiles: Int = 20000, maxDepth: Int = 8) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        func visit(_ rel: String, depth: Int) {
            if out.count >= maxFiles || depth > maxDepth { return }
            let dir = rel.isEmpty ? root : root + "/" + rel
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
            for name in names.sorted() {
                if out.count >= maxFiles { return }
                let r = rel.isEmpty ? name : rel + "/" + name
                if isDirectory(root + "/" + r) {
                    if skipDirs.contains(name) { continue }
                    if name.hasPrefix(".") && name != ".claude" && name != ".github" { continue }
                    visit(r, depth: depth + 1)
                } else {
                    out.append(r)
                }
            }
        }
        visit("", depth: 0)
        return out
    }

    static func markdownFiles(under dir: String) -> [String] {
        guard isDirectory(dir) else { return [] }
        return walk(dir, maxFiles: 500, maxDepth: 6).filter { $0.hasSuffix(".md") }.map { dir + "/" + $0 }
    }

    /// Nested CLAUDE.md / CLAUDE.local.md below the root (not the root's own).
    static func nestedClaudeFiles(root: String) -> [String] {
        walk(root, maxFiles: 5000, maxDepth: 6)
            .filter { ($0 as NSString).lastPathComponent == "CLAUDE.md" || ($0 as NSString).lastPathComponent == "CLAUDE.local.md" }
            .filter { $0.contains("/") && !$0.hasPrefix(".claude/") }
            .map { root + "/" + $0 }
    }

    static func expand(_ path: String, home: String) -> String {
        path.hasPrefix("~/") ? home + "/" + path.dropFirst(2) : (path == "~" ? home : path)
    }
}
