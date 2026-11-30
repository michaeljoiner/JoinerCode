import Foundation

/// Gitignore-style pattern matching over repo-relative paths. Last matching pattern wins; `!` negates.
public struct GlobMatcher: Sendable {
    struct Rule: Sendable {
        let regex: NSRegularExpression
        let negated: Bool
    }
    let rules: [Rule]
    /// Patterns that could not be compiled (they match nothing), so callers can say so.
    public let invalidPatterns: [String]

    public init(patterns: [String]) {
        var out: [Rule] = []
        var invalid: [String] = []
        for raw in patterns {
            for p in Self.expandBraces(raw) {
                if let r = Self.compile(p) { out.append(r) }
                else if !Self.isBlankOrComment(p) { invalid.append(raw) }
            }
        }
        rules = out
        invalidPatterns = invalid
    }

    static func isBlankOrComment(_ raw: String) -> Bool {
        let p = raw.trimmingCharacters(in: .whitespaces)
        return p.isEmpty || p.hasPrefix("#") || p == "!" || p == "/" || p == "!/"
    }

    public var isEmpty: Bool { rules.isEmpty }

    /// `path` is relative to the matcher root, with `/` separators.
    public func matches(_ path: String) -> Bool {
        var result = false
        let range = NSRange(path.startIndex..., in: path)
        for r in rules where r.regex.firstMatch(in: path, options: [], range: range) != nil {
            result = !r.negated
        }
        return result
    }

    static func expandBraces(_ s: String) -> [String] {
        guard let open = s.firstIndex(of: "{"), let close = s[open...].firstIndex(of: "}") else { return [s] }
        let head = String(s[..<open]), tail = String(s[s.index(after: close)...])
        let inner = s[s.index(after: open)..<close].split(separator: ",", omittingEmptySubsequences: false)
        return inner.flatMap { expandBraces(head + $0 + tail) }
    }

    static func compile(_ raw: String) -> Rule? {
        var p = raw.trimmingCharacters(in: .whitespaces)
        if p.isEmpty || p.hasPrefix("#") { return nil }
        var negated = false
        if p.hasPrefix("!") { negated = true; p.removeFirst() }
        var dirOnly = false
        if p.hasSuffix("/") { dirOnly = true; p.removeLast() }
        if p.isEmpty { return nil }
        let anchored = p.contains("/")
        if p.hasPrefix("/") { p.removeFirst() }
        if p.hasPrefix("./") { p.removeFirst(2) }
        var body = ""
        let chars = Array(p)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "*":
                if i + 1 < chars.count, chars[i + 1] == "*" {
                    if i + 2 < chars.count, chars[i + 2] == "/" { body += "(?:.*/)?"; i += 3; continue }
                    body += ".*"; i += 2; continue
                }
                body += "[^/]*"
            case "?": body += "[^/]"
            case "[":
                if let end = chars[i...].firstIndex(of: "]"), end > i + 1 {
                    // `[!abc]` negates in gitignore syntax; in a regex that is `[^abc]`.
                    var cls = String(chars[(i + 1)..<end])
                    if cls.hasPrefix("!") { cls = "^" + cls.dropFirst() }
                    cls = cls.replacingOccurrences(of: "[", with: "\\[")
                    body += "[" + cls + "]"; i = end + 1; continue
                }
                body += "\\["
            default:
                body += NSRegularExpression.escapedPattern(for: String(c))
            }
            i += 1
        }
        let prefix = anchored ? "" : "(?:.*/)?"
        let suffix = dirOnly ? "/.*" : "(?:/.*)?"
        guard let re = try? NSRegularExpression(pattern: "^" + prefix + body + suffix + "$") else { return nil }
        return Rule(regex: re, negated: negated)
    }
}
