import Foundation

/// One top-level Markdown block produced by `CommitLatticeMarkdown`.
/// Committed blocks are immutable and carry a stable `id` and 64-bit `contentHash`, so a background
/// renderer actor (`ReaderRenderer`) renders and syntax-highlights each closed block exactly once.
public struct MarkdownBlock: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case heading(level: Int)
        case paragraph
        case codeBlock(language: String?)
        case list
        case blockquote
        case table
        case thematicBreak
    }

    public var id: String
    public var kind: Kind
    public var raw: String
    public var contentHash: UInt64
    public var committed: Bool

    public init(id: String, kind: Kind, raw: String, contentHash: UInt64, committed: Bool) {
        self.id = id; self.kind = kind; self.raw = raw; self.contentHash = contentHash; self.committed = committed
    }
}

/// Incremental "Commit Lattice" streaming Markdown block splitter (portable across macOS, iOS, watchOS).
///
/// As tokens stream into the end of an assistant reply, `CommitLatticeMarkdown` scans ONLY the active
/// tail bytes past `committedByteOffset`. Once a block closes (blank line outside a code fence, closing
/// fence, ATX heading, or thematic break), it is sealed into `committed` with a stable id and FNV-1a
/// hash and never re-parsed again. This turns O(N^2) per-chunk streaming Markdown work into O(1),
/// keeping frame times far below the 8.3 ms budget for 120 Hz ProMotion displays.
///
/// If a late reference-link or footnote definition (`[label]: url` / `[^id]: ...`) appears after earlier
/// blocks were committed, the engine transparently falls back to a full re-parse for full fidelity.
public struct CommitLatticeMarkdown: Sendable {
    public private(set) var committed: [MarkdownBlock] = []
    public private(set) var tail: MarkdownBlock? = nil
    /// Total number of block parses performed (for verifying O(1) incremental work in benchmarks).
    public private(set) var blocksParsed = 0
    /// Number of full re-parses triggered (non-zero only on non-append edits or late reference definitions).
    public private(set) var fullReparses = 0

    private var committedUTF8Count = 0
    private var lastText = ""
    private var hasReferenceDef = false

    public init() {}

    /// All visible blocks in order (committed immutable prefix + optional active streaming tail).
    public var blocks: [MarkdownBlock] {
        if let tail { return committed + [tail] }
        return committed
    }

    /// Feeds the latest full text of a streaming message. O(delta) on append-only streams.
    public mutating func update(_ text: String) {
        guard text != lastText else { return }

        // Check whether `text` strictly extends our committed prefix.
        let canAdvanceIncrementally = committedUTF8Count == 0
            || (text.utf8.count >= committedUTF8Count && Self.matchesPrefix(text, against: lastText, byteCount: committedUTF8Count))

        if !canAdvanceIncrementally {
            fullReparse(text, finalize: false)
            return
        }

        let startIdx = text.utf8.index(text.utf8.startIndex, offsetBy: committedUTF8Count)
        let suffix = text[startIdx...]

        // If a late reference definition arrives after we already committed earlier blocks, re-parse once.
        if !hasReferenceDef && !committed.isEmpty && Self.containsReferenceDef(suffix) {
            hasReferenceDef = true
            fullReparse(text, finalize: false)
            return
        }

        scanSuffix(suffix, in: text, finalize: false)
        lastText = text
    }

    /// Seals the active tail block when streaming ends.
    public mutating func finalize() {
        if var t = tail {
            t.committed = true
            committed.append(t)
            tail = nil
            committedUTF8Count = lastText.utf8.count
        }
    }

    /// Reference full-document parse (useful for static settled turns and differential testing).
    public static func parseFull(_ text: String) -> [MarkdownBlock] {
        var engine = CommitLatticeMarkdown()
        engine.update(text)
        engine.finalize()
        return engine.committed
    }

    private mutating func fullReparse(_ text: String, finalize: Bool) {
        fullReparses += 1
        committed.removeAll(keepingCapacity: true)
        tail = nil
        committedUTF8Count = 0
        scanSuffix(text[...], in: text, finalize: finalize)
        lastText = text
    }

    private mutating func scanSuffix(_ suffix: Substring, in full: String, finalize: Bool) {
        var cursor = suffix.startIndex
        let end = suffix.endIndex

        while cursor < end {
            // Skip leading blank lines between top-level blocks.
            let afterBlanks = skipBlankLines(from: cursor, to: end, in: full)
            if afterBlanks > cursor {
                committedUTF8Count = full.utf8.distance(from: full.startIndex, to: afterBlanks)
                cursor = afterBlanks
                if cursor == end { tail = nil; return }
            }

            let blockStart = cursor
            let (kind, blockEnd, closed) = scanOneBlock(from: blockStart, to: end, in: full)
            let raw = String(full[blockStart..<blockEnd])
            let trimmed = raw.trimmingCharacters(in: .newlines)

            if closed || finalize {
                if !trimmed.isEmpty {
                    let id = "b\(committed.count)"
                    committed.append(MarkdownBlock(
                        id: id, kind: kind, raw: trimmed,
                        contentHash: Self.fnv1a(trimmed), committed: true
                    ))
                    blocksParsed += 1
                }
                committedUTF8Count = full.utf8.distance(from: full.startIndex, to: blockEnd)
                cursor = blockEnd
                tail = nil
            } else {
                if !trimmed.isEmpty {
                    let id = "b\(committed.count)"
                    tail = MarkdownBlock(
                        id: id, kind: kind, raw: trimmed,
                        contentHash: Self.fnv1a(trimmed), committed: false
                    )
                    blocksParsed += 1
                } else {
                    tail = nil
                }
                return
            }
        }
    }

    private func skipBlankLines(from start: String.Index, to end: String.Index, in s: String) -> String.Index {
        var cur = start
        while cur < end {
            let nl = s[cur..<end].firstIndex(of: "\n")
            let lineEnd = nl ?? end
            if s[cur..<lineEnd].allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
                cur = nl.map { s.index(after: $0) } ?? end
            } else {
                break
            }
        }
        return cur
    }

    /// Scans one top-level Markdown block starting at `start`, returning `(kind, endIndex, isClosed)`.
    private func scanOneBlock(from start: String.Index, to end: String.Index, in s: String) -> (MarkdownBlock.Kind, String.Index, Bool) {
        let firstNL = s[start..<end].firstIndex(of: "\n")
        let firstLineEnd = firstNL ?? end
        let firstLine = s[start..<firstLineEnd]
        let trimmedFirst = firstLine.drop(while: { $0 == " " })

        // 1. Fenced code block (``` or ~~~).
        if let fence = parseFenceOpen(trimmedFirst) {
            var cur = firstNL.map { s.index(after: $0) } ?? end
            while cur < end {
                let nl = s[cur..<end].firstIndex(of: "\n")
                let lineEnd = nl ?? end
                let line = s[cur..<lineEnd]
                let nextCur = nl.map { s.index(after: $0) } ?? end
                if isFenceClose(line, char: fence.char, minLen: fence.len) {
                    // Only seal once the closing fence has a trailing newline (or end of stream on finalize).
                    return (.codeBlock(language: fence.lang), nextCur, nl != nil)
                }
                cur = nextCur
            }
            return (.codeBlock(language: fence.lang), end, false)
        }

        // 2. ATX Heading (# ... ###### ) — single-line block, closes on newline.
        if let level = parseHeadingLevel(trimmedFirst) {
            let nextCur = firstNL.map { s.index(after: $0) } ?? end
            return (.heading(level: level), nextCur, firstNL != nil)
        }

        // 3. Thematic break (---, ***, ___) — single-line block, closes on newline.
        if isThematicBreak(trimmedFirst) {
            let nextCur = firstNL.map { s.index(after: $0) } ?? end
            return (.thematicBreak, nextCur, firstNL != nil)
        }

        // 4. Multi-line block (blockquote, list, table, or paragraph): closes on a blank line or
        //    on the start of a code fence / heading on a subsequent line.
        let secondLine: Substring? = {
            guard let nl = firstNL else { return nil }
            let next = s.index(after: nl)
            guard next < end else { return nil }
            let nl2 = s[next..<end].firstIndex(of: "\n") ?? end
            return s[next..<nl2]
        }()
        let kind: MarkdownBlock.Kind
        if trimmedFirst.hasPrefix(">") { kind = .blockquote }
        else if isListMarker(trimmedFirst) { kind = .list }
        else if trimmedFirst.contains("|"),
                secondLine.map(MarkdownTable.isDelimiterRow) ?? trimmedFirst.hasPrefix("|") { kind = .table }
        else { kind = .paragraph }

        var cur = firstNL.map { s.index(after: $0) } ?? end
        while cur < end {
            let nl = s[cur..<end].firstIndex(of: "\n")
            let lineEnd = nl ?? end
            let line = s[cur..<lineEnd]
            if line.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
                let afterBlank = nl.map { s.index(after: $0) } ?? end
                return (kind, afterBlank, true)
            }
            let trimmedLine = line.drop(while: { $0 == " " })
            if parseFenceOpen(trimmedLine) != nil || parseHeadingLevel(trimmedLine) != nil {
                return (kind, cur, true)
            }
            cur = nl.map { s.index(after: $0) } ?? end
        }
        return (kind, end, false)
    }

    private func parseFenceOpen(_ line: Substring) -> (char: Character, len: Int, lang: String?)? {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        let fence = line.prefix(while: { $0 == first })
        guard fence.count >= 3 else { return nil }
        let rest = line[fence.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return (first, fence.count, lang?.isEmpty == true ? nil : lang)
    }

    private func isFenceClose(_ line: Substring, char: Character, minLen: Int) -> Bool {
        let trimmed = line.drop(while: { $0 == " " })
        let run = trimmed.prefix(while: { $0 == char })
        guard run.count >= minLen else { return false }
        return trimmed[run.endIndex...].allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" })
    }

    private func parseHeadingLevel(_ line: Substring) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" })
        guard hashes.count >= 1 && hashes.count <= 6 else { return nil }
        if hashes.endIndex == line.endIndex { return hashes.count }
        let next = line[hashes.endIndex]
        return (next == " " || next == "\t") ? hashes.count : nil
    }

    private func isThematicBreak(_ line: Substring) -> Bool {
        let stripped = line.filter { $0 != " " && $0 != "\t" && $0 != "\r" }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private func isListMarker(_ line: Substring) -> Bool {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return true }
        let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty && digits.count <= 9, digits.endIndex < line.endIndex else { return false }
        let punct = line[digits.endIndex]
        guard punct == "." || punct == ")" else { return false }
        let after = line.index(after: digits.endIndex)
        return after < line.endIndex && line[after] == " "
    }

    private static func containsReferenceDef(_ s: Substring) -> Bool {
        for line in s.split(separator: "\n", omittingEmptySubsequences: true) {
            let t = line.drop(while: { $0 == " " })
            if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
                let after = t.index(after: close)
                if after < t.endIndex && t[after] == ":" { return true }
            }
        }
        return false
    }

    @inline(__always)
    private static func matchesPrefix(_ haystack: String, against prior: String, byteCount: Int) -> Bool {
        guard byteCount > 0 else { return true }
        guard haystack.utf8.count >= byteCount && prior.utf8.count >= byteCount else { return false }
        let fast: Bool?? = haystack.utf8.withContiguousStorageIfAvailable { hBuf in
            prior.utf8.withContiguousStorageIfAvailable { pBuf in
                guard hBuf[byteCount - 1] == pBuf[byteCount - 1], hBuf[0] == pBuf[0] else { return false }
                return memcmp(hBuf.baseAddress!, pBuf.baseAddress!, byteCount) == 0
            }
        }
        if let result = fast.flatMap({ $0 }) { return result }
        return haystack.utf8.prefix(byteCount).elementsEqual(prior.utf8.prefix(byteCount))
    }

    @inline(__always)
    private static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return h
    }
}

/// Parsed GitHub-Flavored Markdown table (headers, column alignments, body rows). Portable across
/// macOS, iOS, and watchOS.
public struct MarkdownTable: Sendable, Hashable {
    public enum Alignment: Sendable, Hashable {
        case left, center, right
    }

    public var headers: [String]
    public var alignments: [Alignment]
    public var rows: [[String]]

    public init(headers: [String], alignments: [Alignment], rows: [[String]]) {
        self.headers = headers
        self.alignments = alignments
        self.rows = rows
    }

    /// True when `line` is a valid GFM table delimiter row (e.g., `| --- | :---: | ---: |`).
    public static func isDelimiterRow(_ line: Substring) -> Bool {
        let cells = splitCells(line)
        guard !cells.isEmpty else { return false }
        var sawDash = false
        for cell in cells {
            let t = cell.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return false }
            var core = t[...]
            if core.hasPrefix(":") { core = core.dropFirst() }
            if core.hasSuffix(":") { core = core.dropLast() }
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return false }
            sawDash = true
        }
        return sawDash
    }

    /// Parses a GFM table block. Returns `nil` when the block is not a valid table (e.g. a paragraph
    /// that happens to contain a pipe character).
    public static func parse(_ raw: String) -> MarkdownTable? {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2, isDelimiterRow(lines[1][...]) else { return nil }
        let headers = splitCells(lines[0][...])
        guard !headers.isEmpty else { return nil }
        let delims = splitCells(lines[1][...])
        let colCount = max(headers.count, delims.count)
        let normHeaders = pad(headers, to: colCount)
        let alignments: [Alignment] = (0..<colCount).map { i in
            let cell = i < delims.count ? delims[i].trimmingCharacters(in: .whitespaces) : ""
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":") && cell.count > 1
            if left && right { return .center }
            if right { return .right }
            return .left
        }
        var rows: [[String]] = []
        for line in lines.dropFirst(2) {
            guard line.contains("|") else { continue }
            rows.append(pad(splitCells(line[...]), to: colCount))
        }
        return MarkdownTable(headers: normHeaders, alignments: alignments, rows: rows)
    }

    /// Splits a GFM table row into trimmed cells, respecting escaped pipes (`\|`) and inline code spans.
    public static func splitCells(_ line: Substring) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }
        var cells: [String] = []
        var current = ""
        var inCode = false
        var escaped = false
        for ch in s {
            if escaped {
                if ch == "|" { current.append("|") } else { current.append("\\"); current.append(ch) }
                escaped = false
                continue
            }
            if ch == "\\" && !inCode { escaped = true; continue }
            if ch == "`" { inCode.toggle(); current.append(ch); continue }
            if ch == "|" && !inCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func pad(_ row: [String], to count: Int) -> [String] {
        if row.count == count { return row }
        if row.count > count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }
}

/// An inline or standalone Markdown image reference (`![alt](source)`), portable across platforms.
public struct MarkdownImageRef: Sendable, Hashable, Identifiable {
    public var alt: String
    public var source: String
    public var id: String { "\(alt)|\(source)" }

    public init(alt: String, source: String) {
        self.alt = alt
        self.source = source
    }

    /// Extracts all `![alt](target)` references outside backtick code spans from `raw`.
    /// Returns the text with standalone image references removed alongside the extracted images.
    public static func extract(from raw: String) -> (cleaned: String, images: [MarkdownImageRef]) {
        guard raw.contains("![") else { return (raw, []) }
        let chars = Array(raw)
        let n = chars.count
        var images: [MarkdownImageRef] = []
        var ranges: [Range<Int>] = []
        var inCode = false
        var i = 0
        while i < n {
            if chars[i] == "`" {
                inCode.toggle()
                i += 1
                continue
            }
            if !inCode, chars[i] == "!", i + 1 < n, chars[i + 1] == "[" {
                if let (ref, end) = parseImage(chars, at: i) {
                    images.append(ref)
                    ranges.append(i..<end)
                    i = end
                    continue
                }
            }
            i += 1
        }
        guard !images.isEmpty else { return (raw, []) }
        var out = ""
        out.reserveCapacity(raw.count)
        var cursor = 0
        for r in ranges {
            if cursor < r.lowerBound { out.append(String(chars[cursor..<r.lowerBound])) }
            cursor = r.upperBound
        }
        if cursor < n { out.append(String(chars[cursor..<n])) }
        let cleaned = out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return (cleaned, images)
    }

    private static func parseImage(_ chars: [Character], at start: Int) -> (MarkdownImageRef, Int)? {
        let n = chars.count
        var j = start + 2
        while j < n && chars[j] != "]" && chars[j] != "\n" {
            if chars[j] == "\\" && j + 1 < n { j += 2; continue }
            j += 1
        }
        guard j < n, chars[j] == "]", j + 1 < n, chars[j + 1] == "(" else { return nil }
        let alt = String(chars[(start + 2)..<j])
        var k = j + 2
        while k < n && chars[k] == " " { k += 1 }
        guard k < n else { return nil }
        var target = ""
        if chars[k] == "<" {
            k += 1
            let tStart = k
            while k < n && chars[k] != ">" && chars[k] != "\n" { k += 1 }
            guard k < n, chars[k] == ">" else { return nil }
            target = String(chars[tStart..<k])
            k += 1
            while k < n && chars[k] != ")" && chars[k] != "\n" { k += 1 }
        } else {
            var depth = 0
            let tStart = k
            while k < n && chars[k] != "\n" {
                if chars[k] == "(" { depth += 1 }
                else if chars[k] == ")" {
                    if depth == 0 { break }
                    depth -= 1
                } else if chars[k] == "\"" || chars[k] == "'" {
                    break
                }
                k += 1
            }
            target = String(chars[tStart..<k]).trimmingCharacters(in: .whitespaces)
            while k < n && chars[k] != ")" && chars[k] != "\n" { k += 1 }
        }
        guard k < n, chars[k] == ")", !target.isEmpty else { return nil }
        return (MarkdownImageRef(alt: alt, source: target), k + 1)
    }
}
