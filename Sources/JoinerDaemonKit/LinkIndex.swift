import Foundation
import Synchronization
import JoinerProtocol

// What a click on an agent's screen points at. The screen alone isn't enough: Codex prints a file link's
// title and nothing else, and every agent wraps long addresses onto several rows. The conversation has
// both whole, so the rows around the click are matched against its links first, ignoring all whitespace
// (which is what wrapping changes). Only text the conversation doesn't have is read off the screen.

/// Text with the things a terminal adds or drops taken out: whitespace, box edges and Markdown marks.
/// `at` says where each remaining unit came from.
struct FlatText {
    struct Place: Equatable { var row: Int; var offset: Int }
    var units: [UInt16] = []
    var at: [Place] = []

    static func dropped(_ u: UInt16) -> Bool {
        switch u {
        case 0x09, 0x0A, 0x0D, 0x20, 0xA0: true            // whitespace
        case 0x2A, 0x60, 0x23, 0x2022: true                // * ` # •
        case 0x2500...0x257F: true                         // box drawing
        default: false
        }
    }

    init(_ rows: [String]) {
        for (r, row) in rows.enumerated() {
            for (i, u) in row.utf16.enumerated() where !Self.dropped(u) {
                units.append(u); at.append(Place(row: r, offset: i))
            }
        }
    }

    static func units(_ s: String) -> [UInt16] { s.utf16.filter { !dropped($0) } }

    /// The unit at a click. On a space between words, the units on both sides of it: a click there only counts
    /// for something that covers both. Nil on blank space.
    func index(row: Int, offset: Int) -> ClosedRange<Int>? {
        if let k = at.firstIndex(of: Place(row: row, offset: offset)) { return k...k }
        guard let left = at.lastIndex(where: { $0.row == row && $0.offset < offset }),
              left + 1 < at.count, at[left + 1].row == row else { return nil }
        return left...(left + 1)
    }

    /// Where `needle` sits over `k`, as a whole: not part of a longer word or path.
    func range(of needle: [UInt16], over k: ClosedRange<Int>) -> Range<Int>? {
        guard needle.count >= k.count, needle.count <= units.count else { return nil }
        let first = max(0, k.upperBound - needle.count + 1), last = min(k.lowerBound, units.count - needle.count)
        guard first <= last else { return nil }
        for s in first...last where units[s] == needle[0] {
            let e = s + needle.count
            guard units[s..<e].elementsEqual(needle), !joins(before: s), !joins(after: e) else { continue }
            return s..<e
        }
        return nil
    }

    private func adjacent(_ i: Int) -> Bool { at[i].row == at[i + 1].row && at[i].offset + 1 == at[i + 1].offset }

    private static func wordy(_ u: UInt16) -> Bool {
        guard let s = Unicode.Scalar(u) else { return true }
        return s.properties.isAlphabetic || s.properties.numericType != nil || s == "_" || s == "/" || s == "-" || s == "~" || s == "@"
    }

    private func joins(before s: Int) -> Bool {
        guard s > 0, adjacent(s - 1) else { return false }
        return Self.wordy(units[s - 1]) || units[s - 1] == 0x2E   // .
    }

    private func joins(after e: Int) -> Bool {
        guard e < units.count, adjacent(e - 1) else { return false }
        if Self.wordy(units[e]) { return true }
        // `page.html` in `page.html.bak`, but not the end of a sentence.
        guard units[e] == 0x2E, e + 1 < units.count, adjacent(e) else { return false }
        return Self.wordy(units[e + 1])
    }
}

/// One link or address in a conversation.
struct ConversationLink: Sendable {
    /// The text it shows as, when that isn't the address.
    var title: String?
    var address: String
    /// The text around it, flattened, to tell two links with the same title apart.
    var before: [UInt16]
    var after: [UInt16]
    var at: Date
    /// In the owner's or the agent's own words (not a tool's output).
    var spoken: Bool
}

/// The links of one session's conversation, kept as it grows. Any queue.
final class LinkIndex: Sendable {
    private struct State {
        var order: [String] = []
        var turns: [String: (size: Int, links: [ConversationLink])] = [:]
        var deep = false
    }
    private let state = Mutex(State())
    static let turnCap = 4_000

    /// The conversation's older turns were read too.
    var isDeep: Bool { state.withLock { $0.deep } }
    func markDeep() { state.withLock { $0.deep = true } }

    /// Adds turns it hasn't seen, and reads the ones that grew again. `older` turns go before the known ones.
    func add(_ turns: [ReadableTurn], older: Bool = false) {
        var fresh: [(String, Int, [ConversationLink])] = []
        let known = state.withLock { $0.turns.mapValues(\.size) }
        for t in turns {
            let size = t.text.utf8.count + (t.call?.output?.utf8.count ?? 0) + (t.call?.input?.utf8.count ?? 0)
            guard known[t.id] != size else { continue }
            fresh.append((t.id, size, Self.links(in: t)))
        }
        guard !fresh.isEmpty else { return }
        state.withLock { s in
            var new: [String] = []
            for (id, size, links) in fresh {
                if s.turns[id] == nil { new.append(id) }
                s.turns[id] = (size, links)
            }
            s.order = older ? new + s.order : s.order + new
            while s.order.count > Self.turnCap { s.turns[s.order.removeFirst()] = nil }
        }
    }

    /// Oldest first.
    var links: [ConversationLink] { state.withLock { s in s.order.flatMap { s.turns[$0]?.links ?? [] } } }

    // MARK: Reading a conversation

    private static func regex(_ p: String) -> NSRegularExpression {
        // The patterns are literals, covered by tests.
        (try? NSRegularExpression(pattern: p, options: [.caseInsensitive])) ?? NSRegularExpression()
    }
    /// `[title](address)`, `[title](</a path/with spaces>)`, with an optional "tooltip".
    private static let markdown = regex(#"\[((?:[^\[\]\n]|\n(?!\n)|\[[^\[\]\n]*\])+)\]\((?:<([^<>\n]+)>|((?:[^()\n]|\([^()\n]*\))+?))(?:\s+"[^"\n]*")?\)"#)
    private static let web = #"(?:https?|file|joiner-page)://[^\s<>"'`│]+|mailto:[^\s<>"'`│]+|(?<![\w.])(?:localhost|127\.0\.0\.1|0\.0\.0\.0):\d{2,5}(?:/[^\s<>"'`│]*)?"#
    private static let path = #"(?:(?:~|\.{1,2})?(?:/[\w.@+\-\[\]]+)+|[\w@+\-.][\w.@+\-]*(?:/[\w.@+\-\[\]]+)+)/?(?::\d+(?::\d+)?)?|[\w@+\-]+(?:\.[\w@+\-]+)*\.[A-Z][A-Z0-9]{0,7}(?::\d+(?::\d+)?)?"#
    private static let bare = regex(web + "|" + path)
    private static let code = regex(#"(?<!`)`([^`\n]{2,300})`(?!`)"#)
    private static let contextLength = 48
    private static let textCap = 200_000

    static func links(in t: ReadableTurn) -> [ConversationLink] {
        var out: [ConversationLink] = []
        if t.kind == .owner || t.kind == .agent { out += links(inText: t.text, at: t.at) }
        // What tools read and printed: only good for confirming an address the owner sees on screen.
        for s in [t.call?.path, t.call?.input, t.call?.output] {
            guard let s else { continue }
            let body = String(s.prefix(textCap))
            let ns = body as NSString
            for m in bare.matches(in: body, range: NSRange(location: 0, length: ns.length)).prefix(2_000) {
                out.append(ConversationLink(title: nil, address: trimmed(ns.substring(with: m.range)), before: [], after: [], at: t.at, spoken: false))
            }
        }
        return out
    }

    static func links(inText raw: String, at: Date) -> [ConversationLink] {
        let text = String(raw.prefix(textCap))
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        // The text as a terminal shows it: each Markdown link is its title.
        var flat: [UInt16] = []
        var found: [(range: Range<Int>, title: String?, address: String)] = []
        func plain(_ r: NSRange) {
            let s = ns.substring(with: r), part = s as NSString
            let start = flat.count
            func place(_ m: NSRange) -> Range<Int> {
                let a = start + FlatText.units(part.substring(to: m.location)).count
                return a..<(a + FlatText.units(part.substring(with: m)).count)
            }
            let all = NSRange(location: 0, length: part.length)
            for m in code.matches(in: s, range: all) {
                let inner = part.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                // A path with spaces in it only reads whole between backticks.
                if inner.contains("/"), inner.contains(" "), ["/", "~", "."].contains(inner.prefix(1)) { found.append((place(m.range(at: 1)), nil, inner)) }
            }
            for m in bare.matches(in: s, range: all) {
                let address = trimmed(part.substring(with: m.range))
                guard !address.isEmpty else { continue }
                found.append((place(NSRange(location: m.range.location, length: (address as NSString).length)), nil, address))
            }
            flat += FlatText.units(s)
        }
        var from = 0
        for m in markdown.matches(in: text, range: whole) {
            plain(NSRange(location: from, length: m.range.location - from))
            let title = ns.substring(with: m.range(at: 1))
            let target = m.range(at: 2).location != NSNotFound ? m.range(at: 2) : m.range(at: 3)
            let units = FlatText.units(title)
            found.append((flat.count..<(flat.count + units.count), title.replacingOccurrences(of: "[*`]", with: "", options: .regularExpression),
                          ns.substring(with: target).trimmingCharacters(in: .whitespaces)))
            flat += units
            from = m.range.location + m.range.length
        }
        plain(NSRange(location: from, length: ns.length - from))
        return found.map { f in
            ConversationLink(title: f.title, address: f.address,
                             before: Array(flat[max(0, f.range.lowerBound - contextLength)..<f.range.lowerBound]),
                             after: Array(flat[f.range.upperBound..<min(flat.count, f.range.upperBound + contextLength)]),
                             at: at, spoken: true)
        }
    }

    /// Without sentence punctuation at the end, or a closing bracket that was never opened.
    static func trimmed(_ s: String) -> String {
        var s = Substring(s)
        while let last = s.last {
            let open: Character? = switch last { case ")": "("; case "]": "["; case "}": "{"; default: nil }
            if ".,;:!?'\"*".contains(last) || open.map({ !s.dropLast().contains($0) }) == true { s.removeLast() } else { break }
        }
        return String(s)
    }

    // MARK: Matching a click

    /// The conversation's links under a click, best first: a whole address on screen, then a title. Links
    /// with the same text are told apart by what's written around them, then the newest wins.
    static func matches(_ tap: LinkTap, in links: [ConversationLink]) -> [ConversationLink] {
        let flat = FlatText(tap.rows)
        guard let k = flat.index(row: tap.row, offset: tap.offset) else { return [] }
        struct Hit { var link: ConversationLink; var whole: Bool; var length: Int; var score: Int; var order: Int }
        var hits: [Hit] = []
        for (i, l) in links.enumerated() where l.spoken {
            func add(_ needle: [UInt16], whole: Bool) {
                guard let r = flat.range(of: needle, over: k) else { return }
                let before = zip(l.before.reversed(), flat.units[..<r.lowerBound].reversed()).prefix { $0 == $1 }.count
                let after = zip(l.after, flat.units[r.upperBound...]).prefix { $0 == $1 }.count
                hits.append(Hit(link: l, whole: whole, length: needle.count, score: before + after, order: i))
            }
            if let title = l.title { add(FlatText.units(title), whole: false) }
            add(FlatText.units(l.address), whole: true)
        }
        // A title that is itself a path (`[a.swift](Sources/a.swift:12)`) says more than the bare path does.
        return hits.sorted {
            if $0.length != $1.length { return $0.length > $1.length }
            if ($0.link.title != nil) != ($1.link.title != nil) { return $0.link.title != nil }
            return $0.score != $1.score ? $0.score > $1.score : $0.order > $1.order
        }.map(\.link)
    }

    /// Addresses read off the screen at the click, longest first: the one on the clicked row, joined with the
    /// rows it may have wrapped from and onto. A `wrapped` path is a guess: use it only when it exists.
    static func visible(_ tap: LinkTap) -> [(address: String, wrapped: Bool)] {
        guard tap.rows.indices.contains(tap.row) else { return [] }
        let edges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{2500}"..."\u{257F}"))
        let rows = tap.rows.map { $0 as NSString }
        func content(_ r: Int) -> NSRange {
            let s = rows[r]
            var a = 0, b = s.length
            while a < b, let u = Unicode.Scalar(s.character(at: a)), edges.contains(u) { a += 1 }
            while b > a, let u = Unicode.Scalar(s.character(at: b - 1)), edges.contains(u) { b -= 1 }
            return NSRange(location: a, length: b - a)
        }
        let here = content(tap.row)
        guard tap.offset >= here.location, tap.offset < here.location + here.length else { return [] }
        func text(_ r: Int) -> String { rows[r].substring(with: content(r)) }
        func lastWord(_ s: String) -> String { String(s.reversed().prefix { !$0.isWhitespace }.reversed()) }
        func firstWord(_ s: String) -> String { String(s.prefix { !$0.isWhitespace }) }

        var befores = [""], afters = [""]
        var r = tap.row - 1
        while r >= 0, befores.count < 4 {
            let t = text(r), w = lastWord(t)
            guard !w.isEmpty else { break }
            befores.append(w + (befores.last ?? ""))
            guard w.count == t.count else { break }   // the word began on this row
            r -= 1
        }
        r = tap.row + 1
        while r < rows.count, afters.count < 4 {
            let t = text(r), w = firstWord(t)
            guard !w.isEmpty else { break }
            afters.append((afters.last ?? "") + w)
            guard w.count == t.count else { break }
            r += 1
        }
        // A web address can't be checked against the disk, so it only goes on past a row that is full.
        let widest = rows.indices.map { NSMaxRange(content($0)) }.max() ?? 0
        func full(_ r: Int) -> Bool { NSMaxRange(content(r)) >= widest - 1 }
        let mid = text(tap.row)
        let midLength = (mid as NSString).length
        var out: [(String, Bool)] = []
        for (b, before) in befores.enumerated() {
            for (a, after) in afters.enumerated() {
                let joined = before + mid + after
                let lead = (before as NSString).length
                let at = lead + tap.offset - here.location
                let ns = joined as NSString
                for m in bare.matches(in: joined, range: NSRange(location: 0, length: ns.length)) where NSLocationInRange(at, m.range) {
                    let address = trimmed(ns.substring(with: m.range))
                    guard at < m.range.location + (address as NSString).length else { continue }
                    let end = m.range.location + (address as NSString).length
                    // It has to use the rows it was joined with.
                    if b > 0, m.range.location >= lead { continue }
                    if a > 0, end <= lead + midLength { continue }
                    if address.contains("://") || address.contains("localhost:"),
                       !((tap.row - b)..<(tap.row + a)).allSatisfy(full) { continue }
                    if !out.contains(where: { $0.0 == address }) { out.append((address, a + b > 0)) }
                }
            }
        }
        return out.sorted { $0.0.count > $1.0.count }
    }
}
