import Foundation

/// Something openable on screen: a link or a path, where it sits in the grid, and the letters
/// that pick it in hint mode.
public struct TerminalHint: Equatable, Sendable {
    public enum Kind: Sendable { case url, path }
    public var label: String
    public var text: String
    public var kind: Kind
    /// Viewport row and first cell.
    public var row: Int
    public var column: Int
    /// Cells it spans.
    public var length: Int
}

/// Finds links and paths in the visible rows and labels them. Runs only when hint mode opens.
public enum TerminalHints {
    /// Home row first, then the rest, so the first hints are the easiest to type.
    public static let alphabet = Array("asdfjklghqweruiopzxcvnmbty").map(String.init)

    /// Labels for `count` hints, prefix-free so a typed letter is never ambiguous: single letters
    /// while they last, otherwise two letters for every hint.
    public static func labels(count: Int) -> [String] {
        guard count > 0 else { return [] }
        if count <= alphabet.count { return Array(alphabet.prefix(count)) }
        var out: [String] = []
        outer: for a in alphabet {
            for b in alphabet {
                out.append(a + b)
                if out.count == count { break outer }
            }
        }
        return out
    }

    /// Hints whose label starts with `typed`.
    public static func matching(_ hints: [TerminalHint], typed: String) -> [TerminalHint] {
        typed.isEmpty ? hints : hints.filter { $0.label.hasPrefix(typed) }
    }

    /// Every link and path in `rows`, top to bottom, labeled.
    public static func scan(_ rows: [String]) -> [TerminalHint] {
        var found: [TerminalHint] = []
        for (r, line) in rows.enumerated() where !line.isEmpty {
            found += matches(in: line).map { m in
                TerminalHint(label: "", text: m.text, kind: m.kind, row: r,
                             column: cellWidth(of: line[..<m.range.lowerBound]),
                             length: cellWidth(of: line[m.range]))
            }
        }
        // At most as many as two-letter labels can name.
        if found.count > alphabet.count * alphabet.count { found = Array(found.prefix(alphabet.count * alphabet.count)) }
        for (i, label) in labels(count: found.count).enumerated() { found[i].label = label }
        return found
    }

    // MARK: Matching

    struct Match { var range: Range<String.Index>; var text: String; var kind: TerminalHint.Kind }

    nonisolated(unsafe) static let urlPattern = /(?:https?|file):\/\/[^\s<>"'`│]+/
    /// A path with a slash in it (`./a`, `~/a`, `/a/b`, `a/b.swift:12:3`), or a bare file name with
    /// an extension that starts with a letter (`README.md`, not `1.2.3`).
    nonisolated(unsafe) static let pathPattern =
        /(?:(?:~|\.{1,2})?(?:\/[\w.@+\-]+)+|[\w@+\-][\w.@+\-]*(?:\/[\w.@+\-]+)+)\/?(?::\d+(?::\d+)?)?|[\w@+\-]+(?:\.[\w@+\-]+)*\.[A-Za-z][A-Za-z0-9]{0,7}(?::\d+(?::\d+)?)?/

    static func matches(in line: String) -> [Match] {
        var out: [Match] = []
        for m in line.matches(of: urlPattern) {
            let r = trimmed(m.range, in: line)
            if !r.isEmpty { out.append(Match(range: r, text: String(line[r]), kind: .url)) }
        }
        for m in line.matches(of: pathPattern) {
            let r = trimmed(m.range, in: line)
            guard !r.isEmpty, !out.contains(where: { $0.range.overlaps(r) }) else { continue }
            let text = String(line[r])
            // A lone slash, dots, or a word with a trailing dot is not a path.
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            // A bare name needs a stem of two or more characters: `e.g` is not a file.
            if !text.contains("/"), let dot = text.firstIndex(of: "."), text.distance(from: text.startIndex, to: dot) < 2 { continue }
            out.append(Match(range: r, text: text, kind: .path))
        }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Drops sentence punctuation from the end, and a closing bracket with no opener inside.
    static func trimmed(_ range: Range<String.Index>, in line: String) -> Range<String.Index> {
        var end = range.upperBound
        let start = range.lowerBound
        while end > start {
            let last = line[line.index(before: end)]
            let inside = line[start..<line.index(before: end)]
            let unbalanced: Bool = switch last {
            case ")": !inside.contains("(")
            case "]": !inside.contains("[")
            case "}": !inside.contains("{")
            default: false
            }
            if ".,;:!?'\"".contains(last) || unbalanced { end = line.index(before: end) } else { break }
        }
        return start..<end
    }

    // MARK: Cell widths

    /// Cells a run of text takes: wide (East Asian, emoji) characters take two.
    public static func cellWidth(of text: Substring) -> Int {
        text.reduce(0) { $0 + cellWidth(of: $1) }
    }

    static func cellWidth(of c: Character) -> Int {
        guard let s = c.unicodeScalars.first else { return 1 }
        if s.properties.isEmojiPresentation { return 2 }
        switch s.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }
}
