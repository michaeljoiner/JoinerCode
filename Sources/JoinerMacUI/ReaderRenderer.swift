import AppKit
import Foundation
import JoinerCore
import Synchronization

/// Immutable wrapper allowing a finished `NSAttributedString` built off-main to cross actor boundaries.
final class RenderedAttributedString: @unchecked Sendable {
    let attributed: NSAttributedString
    let estimatedBytes: Int

    init(_ attributed: NSAttributedString) {
        self.attributed = NSAttributedString(attributedString: attributed)
        // Rough decoded storage estimate (UTF-16 + attribute runs).
        self.estimatedBytes = max(64, attributed.length * 4)
    }
}

/// Single-pass O(n) tokenizer-based syntax highlighter (fixes R4 linear `masked.contains` scan
/// and main-thread re-highlighting on hover).
enum CodeSyntaxHighlighter {
    struct Palette: Sendable {
        var plain: NSColor
        var keyword: NSColor
        var string: NSColor
        var comment: NSColor
        var number: NSColor
        var type: NSColor
        var property: NSColor
        var diffAdd: NSColor
        var diffDel: NSColor
        var diffAddBg: NSColor
        var diffDelBg: NSColor

        static func forMode(dark: Bool) -> Palette {
            if dark {
                return Palette(
                    plain: NSColor(calibratedWhite: 0.91, alpha: 1),
                    keyword: NSColor(calibratedRed: 0.96, green: 0.48, blue: 0.65, alpha: 1),
                    string: NSColor(calibratedRed: 0.98, green: 0.64, blue: 0.46, alpha: 1),
                    comment: NSColor(calibratedWhite: 0.52, alpha: 1),
                    number: NSColor(calibratedRed: 0.84, green: 0.77, blue: 0.45, alpha: 1),
                    type: NSColor(calibratedRed: 0.47, green: 0.81, blue: 0.96, alpha: 1),
                    property: NSColor(calibratedRed: 0.56, green: 0.85, blue: 0.74, alpha: 1),
                    diffAdd: ReaderRenderer.ink(QI.Hex.done, dark: true),
                    diffDel: ReaderRenderer.ink(QI.Hex.error, dark: true),
                    diffAddBg: ReaderRenderer.ink(QI.Hex.done, alpha: QI.Alpha.diffBg, dark: true),
                    diffDelBg: ReaderRenderer.ink(QI.Hex.error, alpha: QI.Alpha.diffBg, dark: true)
                )
            }
            return Palette(
                plain: NSColor(calibratedWhite: 0.14, alpha: 1),
                keyword: NSColor(calibratedRed: 0.65, green: 0.12, blue: 0.42, alpha: 1),
                string: NSColor(calibratedRed: 0.76, green: 0.14, blue: 0.10, alpha: 1),
                comment: NSColor(calibratedWhite: 0.45, alpha: 1),
                number: NSColor(calibratedRed: 0.11, green: 0.00, blue: 0.81, alpha: 1),
                type: NSColor(calibratedRed: 0.15, green: 0.43, blue: 0.54, alpha: 1),
                property: NSColor(calibratedRed: 0.11, green: 0.46, blue: 0.36, alpha: 1),
                diffAdd: ReaderRenderer.ink(QI.Hex.done, dark: false),
                diffDel: ReaderRenderer.ink(QI.Hex.error, dark: false),
                diffAddBg: ReaderRenderer.ink(QI.Hex.done, alpha: QI.Alpha.diffBg, dark: false),
                diffDelBg: ReaderRenderer.ink(QI.Hex.error, alpha: QI.Alpha.diffBg, dark: false)
            )
        }
    }

    /// Times `highlight` has run. Tests read it to prove a hover or a repeated paint never re-highlights.
    static let runCount = Mutex(0)

    private static let keywords: Set<String> = [
        // Swift / Kotlin / Java / C-family
        "func", "let", "var", "struct", "class", "enum", "actor", "protocol", "extension", "import",
        "return", "if", "else", "guard", "switch", "case", "default", "for", "while", "repeat",
        "in", "do", "try", "catch", "throw", "throws", "rethrows", "async", "await", "public", "private",
        "internal", "fileprivate", "open", "static", "mutating", "nonisolated", "isolated", "sending",
        "self", "Self", "super", "nil", "null", "true", "false", "where", "some", "any", "as", "is",
        "init", "deinit", "typealias", "associatedtype", "weak", "unowned", "override", "final", "lazy",
        "val", "fun", "object", "companion", "sealed", "data", "void", "int", "bool", "float", "double",
        "char", "const", "constexpr", "auto", "namespace", "template", "typename", "virtual", "using",
        // JS / TS
        "function", "export", "from", "type", "interface", "extends", "implements", "new", "this",
        "typeof", "instanceof", "undefined", "yield", "of", "readonly", "declare", "keyof", "infer",
        // Rust / Go
        "fn", "pub", "impl", "trait", "match", "mod", "use", "crate", "mut", "ref", "move", "unsafe",
        "loop", "break", "continue", "package", "defer", "go", "chan", "select", "range", "map", "make",
        // Python / Ruby / Shell
        "def", "None", "True", "False", "elif", "lambda", "with", "pass", "raise", "and", "or", "not",
        "del", "global", "nonlocal", "end", "then", "fi", "esac", "done", "local", "echo",
        // SQL
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "CREATE", "TABLE", "INDEX",
        "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "ON", "GROUP", "ORDER", "BY", "LIMIT", "AS", "AND",
        "OR", "NOT", "NULL", "VALUES", "SET", "DISTINCT", "HAVING", "UNION", "select", "from", "where",
    ]

    /// Highlights up to `maxBytes` in a single linear pass over UTF-16 code units, building one `NSMutableAttributedString`.
    static func highlight(_ code: String, language: String?, dark: Bool, fontSize: CGFloat = 12,
                          maxBytes: Int = 60_000) -> NSAttributedString {
        runCount.withLock { $0 += 1 }
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let palette = Palette.forMode(dark: dark)
        let para = NSMutableParagraphStyle()
        let lineH = (fontSize * 1.48).rounded()
        para.minimumLineHeight = lineH
        para.maximumLineHeight = lineH
        let out = NSMutableAttributedString(string: code, attributes: [
            .font: font,
            .foregroundColor: palette.plain,
            .paragraphStyle: para,
        ])
        guard code.utf8.count <= maxBytes else { return out }

        let lang = language?.lowercased() ?? ""
        if lang == "diff" || lang == "patch" {
            highlightDiff(code, in: out, palette: palette)
            return out
        }

        let units = Array(code.utf16)
        let n = units.count
        let hashComments = ["py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "rb", "ruby", "dockerfile", "makefile", "r", "perl"].contains(lang)
        let dashComments = ["sql", "lua", "haskell", "hs"].contains(lang)
        let backtickStrings = ["js", "javascript", "ts", "typescript", "tsx", "jsx", "go", "sh", "bash", "zsh", "sql"].contains(lang)
        let isJSON = lang == "json" || lang == "jsonc" || lang == "json5"
        var i = 0

        @inline(__always) func isIdentStart(_ u: UInt16) -> Bool {
            (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95 || u == 64 || (u == 35 && !hashComments)
        }
        @inline(__always) func isIdent(_ u: UInt16) -> Bool {
            ((u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95 || (u >= 48 && u <= 57))
        }

        while i < n {
            let c = units[i]

            // Line comment `//`, `#`, or `--` (SQL/Lua).
            if (c == 47 && i + 1 < n && units[i + 1] == 47)
                || (hashComments && c == 35)
                || (dashComments && c == 45 && i + 1 < n && units[i + 1] == 45) {
                let start = i
                while i < n && units[i] != 10 { i += 1 }
                out.addAttribute(.foregroundColor, value: palette.comment, range: NSRange(location: start, length: i - start))
                continue
            }

            // Block comment `/* ... */`.
            if c == 47 && i + 1 < n && units[i + 1] == 42 {
                let start = i
                i += 2
                while i + 1 < n && !(units[i] == 42 && units[i + 1] == 47) { i += 1 }
                i = min(n, i + 2)
                out.addAttribute(.foregroundColor, value: palette.comment, range: NSRange(location: start, length: i - start))
                continue
            }

            // String literal `"..."`, `'...'`, or template `` `...` ``.
            if c == 34 || c == 39 || (backtickStrings && c == 96) {
                let quote = c
                let start = i
                i += 1
                while i < n {
                    if units[i] == 92 && i + 1 < n { i += 2; continue }
                    if units[i] == quote { i += 1; break }
                    if units[i] == 10 && quote != 96 { break }
                    i += 1
                }
                var color = palette.string
                if isJSON && quote == 34 {
                    var k = i
                    while k < n && (units[k] == 32 || units[k] == 9) { k += 1 }
                    if k < n && units[k] == 58 { color = palette.property }
                }
                out.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: i - start))
                continue
            }

            // Number literal.
            if c >= 48 && c <= 57 && (i == 0 || !isIdent(units[i - 1])) {
                let start = i
                while i < n && ((units[i] >= 48 && units[i] <= 57) || units[i] == 46 || units[i] == 95 || units[i] == 120 || (units[i] >= 97 && units[i] <= 102) || (units[i] >= 65 && units[i] <= 70)) {
                    i += 1
                }
                out.addAttribute(.foregroundColor, value: palette.number, range: NSRange(location: start, length: i - start))
                continue
            }

            // Identifier / keyword / attribute / macro / PascalCase type / YAML key.
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < n && isIdent(units[i]) { i += 1 }
                let len = i - start
                let word = String(utf16CodeUnits: Array(units[start..<i]), count: len)
                if keywords.contains(word) || c == 64 || c == 35 {
                    out.addAttribute(.foregroundColor, value: palette.keyword, range: NSRange(location: start, length: len))
                } else if (lang == "yaml" || lang == "yml" || lang == "toml") && i < n && units[i] == 58 {
                    out.addAttribute(.foregroundColor, value: palette.property, range: NSRange(location: start, length: len))
                } else if c >= 65 && c <= 90 && len > 1 {
                    out.addAttribute(.foregroundColor, value: palette.type, range: NSRange(location: start, length: len))
                }
                continue
            }

            i += 1
        }
        return out
    }

    private static func highlightDiff(_ code: String, in out: NSMutableAttributedString, palette: Palette) {
        let units = Array(code.utf16)
        let n = units.count
        var i = 0
        while i < n {
            let start = i
            while i < n && units[i] != 10 { i += 1 }
            let lineLen = i - start
            if lineLen > 0 {
                let first = units[start]
                let second: UInt16 = lineLen > 1 ? units[start + 1] : 0
                let third: UInt16 = lineLen > 2 ? units[start + 2] : 0
                let range = NSRange(location: start, length: lineLen)
                if first == 43 && !(second == 43 && third == 43) {
                    out.addAttributes([.foregroundColor: palette.diffAdd, .backgroundColor: palette.diffAddBg], range: range)
                } else if first == 45 && !(second == 45 && third == 45) {
                    out.addAttributes([.foregroundColor: palette.diffDel, .backgroundColor: palette.diffDelBg], range: range)
                } else if (first == 64 && second == 64) || (first == 43 && second == 43 && third == 43) || (first == 45 && second == 45 && third == 45) {
                    out.addAttribute(.foregroundColor, value: palette.comment, range: range)
                }
            }
            if i < n { i += 1 }
        }
    }
}

/// Byte budgets for everything the Reader keeps decoded or rendered, so the Mac GUI stays inside its
/// memory budget: rendered text (`ReaderRenderCache`) plus decoded thumbnails (`ReaderImageCache`).
enum ReaderCacheBudget {
    static let renderedText = 32 * 1024 * 1024
    static let images = 56 * 1024 * 1024
    /// Both together, under the 96 MB the Reader may hold.
    static let total = renderedText + images
}

/// Thread-safe LRU of rendered Markdown blocks. Committed blocks (never edited again) are cached by
/// `(block id, content hash, theme)`; a streaming tail is rendered each time and not cached. Cells read
/// it synchronously on the main actor, the `ReaderRenderer` actor reads it off-main.
final class ReaderRenderCache: @unchecked Sendable {
    struct CacheKey: Hashable, Sendable {
        var blockID: String
        var contentHash: UInt64
        var dark: Bool
        /// The app's text size (`UIScale.factor`): a block rendered at one zoom is never shown at another.
        var scale: CGFloat
    }

    private struct CacheEntry {
        var value: RenderedAttributedString
        var stamp: UInt64
    }

    static let shared = ReaderRenderCache(maxBytes: ReaderCacheBudget.renderedText)

    private let lock = NSLock()
    private let maxBytes: Int
    private var cache: [CacheKey: CacheEntry] = [:]
    private var totalBytes = 0
    private var clock: UInt64 = 0
    private var hitCount = 0
    private var missCount = 0

    init(maxBytes: Int) { self.maxBytes = max(65_536, maxBytes) }

    func render(block: JoinerCore.MarkdownBlock, dark: Bool, scale: CGFloat = 1) -> RenderedAttributedString {
        let key = CacheKey(blockID: block.id, contentHash: block.contentHash, dark: dark, scale: scale)
        lock.lock()
        if var existing = cache[key] {
            hitCount += 1
            clock &+= 1
            existing.stamp = clock
            cache[key] = existing
            lock.unlock()
            return existing.value
        }
        missCount += 1
        lock.unlock()
        // Built outside the lock: highlighting a big block must not stall other readers.
        let rendered = RenderedAttributedString(ReaderRenderer.buildAttributed(for: block, dark: dark, scale: scale))
        if block.committed {
            lock.lock()
            store(key: key, value: rendered)
            lock.unlock()
        }
        return rendered
    }

    func stats() -> (entries: Int, bytes: Int, hits: Int, misses: Int) {
        lock.lock(); defer { lock.unlock() }
        return (cache.count, totalBytes, hitCount, missCount)
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll(); totalBytes = 0
    }

    /// Caller holds the lock.
    private func store(key: CacheKey, value: RenderedAttributedString) {
        clock &+= 1
        if let old = cache[key] { totalBytes -= old.value.estimatedBytes }
        cache[key] = CacheEntry(value: value, stamp: clock)
        totalBytes += value.estimatedBytes
        guard totalBytes > maxBytes else { return }
        // Evict oldest entries by LRU stamp down to 75% of the budget.
        let ordered = cache.sorted { $0.value.stamp < $1.value.stamp }
        let target = (maxBytes * 3) / 4
        for (k, entry) in ordered {
            cache.removeValue(forKey: k)
            totalBytes -= entry.value.estimatedBytes
            if totalBytes <= target { break }
        }
    }
}

/// Off-main background rendering actor for Reader v2. Owns Markdown block rendering, single-pass
/// syntax highlighting, and capped diff rendering behind a strict memory-bounded LRU cache.
actor ReaderRenderer {
    static let shared = ReaderRenderer(cache: .shared)

    /// Read synchronously by the table's cells; the actor adds off-main callers.
    nonisolated let cache: ReaderRenderCache

    init(maxCacheBytes: Int = ReaderCacheBudget.renderedText) {
        cache = ReaderRenderCache(maxBytes: maxCacheBytes)
    }

    private init(cache: ReaderRenderCache) { self.cache = cache }

    /// A token color for the light or the dark Reader.
    nonisolated static func ink(_ pair: QI.Pair, alpha: CGFloat = 1, dark: Bool) -> NSColor {
        QI.srgb(dark ? pair.dark : pair.light, alpha: alpha)
    }

    /// Reader prose: `readerBody` with its line height, at the app's text size.
    nonisolated static func bodyParagraph(scale: CGFloat = 1) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        let h = (QI.Typo.Size.readerBody * scale * QI.Typo.readerLineHeight).rounded()
        p.minimumLineHeight = h
        p.maximumLineHeight = h
        return p
    }

    /// Renders one `JoinerCore.MarkdownBlock` off-main, returning a cached `NSAttributedString` on repeat lookups.
    func render(block: JoinerCore.MarkdownBlock, dark: Bool, scale: CGFloat = 1) -> RenderedAttributedString {
        cache.render(block: block, dark: dark, scale: scale)
    }

    /// Renders a unified diff into ONE single `NSAttributedString`, capped at `maxLines` (fixes R5).
    func renderDiff(_ patch: String, dark: Bool, maxLines: Int = 400) -> (rendered: RenderedAttributedString, omittedLines: Int) {
        Self.renderDiffNow(patch, dark: dark, maxLines: maxLines)
    }

    nonisolated static func renderDiffNow(_ patch: String, dark: Bool, maxLines: Int = 400,
                                          scale: CGFloat = 1) -> (rendered: RenderedAttributedString, omittedLines: Int) {
        let lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(maxLines)
        let omitted = max(0, lines.count - shown.count)
        let font = NSFont.monospacedSystemFont(ofSize: QI.Typo.Size.code * scale, weight: .regular)
        let para = NSMutableParagraphStyle()
        let lineH = (QI.Typo.Size.code * scale * 1.48).rounded()
        para.minimumLineHeight = lineH
        para.maximumLineHeight = lineH
        let out = NSMutableAttributedString()
        let addFg = ink(QI.Hex.done, dark: dark)
        let delFg = ink(QI.Hex.error, dark: dark)
        let addBg = ink(QI.Hex.done, alpha: QI.Alpha.diffBg, dark: dark)
        let delBg = ink(QI.Hex.error, alpha: QI.Alpha.diffBg, dark: dark)
        let metaFg = ink(QI.Hex.textMuted, dark: dark)
        let metaBg = ink(QI.Hex.text, alpha: dark ? 0.05 : 0.04, dark: dark)
        let plainFg = ink(QI.Hex.text, dark: dark)

        for (idx, line) in shown.enumerated() {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: plainFg, .paragraphStyle: para]
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                attrs[.foregroundColor] = addFg
                attrs[.backgroundColor] = addBg
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                attrs[.foregroundColor] = delFg
                attrs[.backgroundColor] = delBg
            } else if line.hasPrefix("@@") {
                attrs[.foregroundColor] = metaFg
                attrs[.backgroundColor] = metaBg
            } else if line.hasPrefix("diff ") || line.hasPrefix("+++") || line.hasPrefix("---") {
                attrs[.foregroundColor] = metaFg
            }
            out.append(NSAttributedString(string: String(line) + (idx + 1 < shown.count ? "\n" : ""), attributes: attrs))
        }
        return (RenderedAttributedString(out), omitted)
    }

    func stats() -> (entries: Int, bytes: Int, hits: Int, misses: Int) { cache.stats() }

    /// Strips the opening/closing ``` or ~~~ fence lines from a `.codeBlock` raw string.
    nonisolated static func codeBlockBody(from raw: String) -> String {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2 else { return raw }
        let lastTrim = lines.last?.trimmingCharacters(in: .whitespaces) ?? ""
        let dropLast = lastTrim.hasPrefix("```") || lastTrim.hasPrefix("~~~")
        return lines.dropFirst().dropLast(dropLast ? 1 : 0).joined(separator: "\n")
    }

    /// Renders inline Markdown (bold, italic, strikethrough, inline code pills, links) into an
    /// `NSAttributedString` with real AppKit fonts, colors, and background tints.
    nonisolated static func inlineAttributed(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor,
        paragraph: NSParagraphStyle? = nil,
        dark: Bool,
        scale: CGFloat = 1
    ) -> NSMutableAttributedString {
        let baseFont = NSFont.systemFont(ofSize: size, weight: weight)
        let boldWeight: NSFont.Weight = weight == .regular ? .semibold : .bold
        let boldFont = NSFont.systemFont(ofSize: size, weight: boldWeight)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, size - 1.5 * scale), weight: .medium)
        let codeFg = dark
            ? NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.45, alpha: 1)
            : NSColor(calibratedRed: 0.65, green: 0.25, blue: 0.08, alpha: 1)
        let codeBg = ink(QI.Hex.text, alpha: dark ? 0.09 : 0.07, dark: dark)
        let linkFg = ink(QI.Hex.accent, dark: dark)
        let mutedFg = ink(QI.Hex.textMuted, dark: dark)

        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            var attrs: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: color]
            if let paragraph { attrs[.paragraphStyle] = paragraph }
            return NSMutableAttributedString(string: text, attributes: attrs)
        }

        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let sub = String(parsed[run.range].characters)
            guard !sub.isEmpty else { continue }
            let intent = run.inlinePresentationIntent ?? []
            var attrs: [NSAttributedString.Key: Any] = [:]
            if let paragraph { attrs[.paragraphStyle] = paragraph }

            if intent.contains(.code) {
                attrs[.font] = codeFont
                attrs[.foregroundColor] = run.link != nil ? linkFg : codeFg
                attrs[.backgroundColor] = codeBg
            } else {
                var f = intent.contains(.stronglyEmphasized) ? boldFont : baseFont
                if intent.contains(.emphasized) {
                    let desc = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(.italic))
                    f = NSFont(descriptor: desc, size: size) ?? f
                }
                attrs[.font] = f
                attrs[.foregroundColor] = intent.contains(.strikethrough) ? mutedFg : color
            }
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = linkFg
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attrs[.underlineColor] = linkFg.withAlphaComponent(0.35)
            }
            out.append(NSAttributedString(string: sub, attributes: attrs))
        }
        return out
    }

    /// One block as attributed text. `scale` is the app's text size (`UIScale.factor`): every point
    /// size here is multiplied by it, as `JC.ui` does for SwiftUI text.
    nonisolated static func buildAttributed(for block: JoinerCore.MarkdownBlock, dark: Bool, scale: CGFloat = 1) -> NSAttributedString {
        let fg = ink(QI.Hex.text, dark: dark)
        let mute = ink(QI.Hex.textMuted, dark: dark)
        let doneFg = ink(QI.Hex.done, dark: dark)
        let bodySize = QI.Typo.Size.readerBody * scale
        let body = bodyParagraph(scale: scale)

        switch block.kind {
        case .codeBlock(let lang):
            let inner = codeBlockBody(from: block.raw)
            return CodeSyntaxHighlighter.highlight(inner, language: lang, dark: dark, fontSize: QI.Typo.Size.code * scale)

        case .heading(let level):
            let text = block.raw.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            let size: CGFloat
            let weight: NSFont.Weight
            switch level {
            case ...1: size = 20 * scale; weight = .bold
            case 2: size = 17.5 * scale; weight = .semibold
            case 3: size = 15.5 * scale; weight = .semibold
            default: size = 14.5 * scale; weight = .semibold
            }
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = (size * 1.32).rounded()
            p.maximumLineHeight = (size * 1.32).rounded()
            let color = level >= 4 ? mute : fg
            return inlineAttributed(text, size: size, weight: weight, color: color, paragraph: p, dark: dark, scale: scale)

        case .blockquote:
            let cleaned = block.raw.split(separator: "\n", omittingEmptySubsequences: false).map {
                let s = $0.drop(while: { $0 == " " })
                return s.hasPrefix(">") ? String(s.dropFirst()).trimmingCharacters(in: .whitespaces) : String(s)
            }.joined(separator: "\n")
            let p = NSMutableParagraphStyle()
            let h = (bodySize * QI.Typo.readerLineHeight).rounded()
            p.minimumLineHeight = h
            p.maximumLineHeight = h
            p.firstLineHeadIndent = 12 * scale
            p.headIndent = 12 * scale
            return inlineAttributed(cleaned, size: bodySize, color: mute, paragraph: p, dark: dark, scale: scale)

        case .thematicBreak:
            return NSAttributedString(string: "────────", attributes: [.font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: mute])

        case .list:
            return buildListAttributed(block.raw, bodySize: bodySize, fg: fg, mute: mute, doneFg: doneFg, dark: dark, scale: scale)

        case .table:
            if let table = MarkdownTable.parse(block.raw) {
                return buildTableFallbackAttributed(table, dark: dark, scale: scale)
            }
            return inlineAttributed(block.raw, size: bodySize, color: fg, paragraph: body, dark: dark, scale: scale)

        case .paragraph:
            return inlineAttributed(block.raw, size: bodySize, color: fg, paragraph: body, dark: dark, scale: scale)
        }
    }

    private nonisolated static func buildListAttributed(
        _ raw: String,
        bodySize: CGFloat,
        fg: NSColor,
        mute: NSColor,
        doneFg: NSColor,
        dark: Bool,
        scale: CGFloat
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        let lineH = (bodySize * QI.Typo.readerLineHeight).rounded()
        let markerFont = NSFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .regular)

        for (idx, rawLine) in lines.enumerated() {
            let expanded = rawLine.replacingOccurrences(of: "\t", with: "    ")
            let spaces = expanded.prefix { $0 == " " }.count
            let depth = min(4, spaces / 2)
            let trimmed = expanded.dropFirst(spaces)
            let indent = CGFloat(depth) * 18 * scale
            let markerWidth: CGFloat = 20 * scale
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = lineH
            p.maximumLineHeight = lineH
            p.firstLineHeadIndent = indent
            p.headIndent = indent + markerWidth
            p.tabStops = [NSTextTab(textAlignment: .left, location: indent + markerWidth)]
            p.paragraphSpacing = idx + 1 < lines.count ? 4 * scale : 0

            if let parsed = parseListLine(trimmed) {
                let markerColor: NSColor
                let textColor: NSColor
                switch parsed.kind {
                case .checked: markerColor = doneFg; textColor = mute
                case .unchecked: markerColor = mute; textColor = fg
                case .bullet(let marker):
                    _ = marker; markerColor = mute; textColor = fg
                case .ordered:
                    markerColor = mute; textColor = fg
                }
                let glyph: String
                switch parsed.kind {
                case .checked: glyph = "\u{2713}"
                case .unchecked: glyph = "\u{25CB}"
                case .bullet: glyph = depth == 0 ? "\u{2022}" : (depth == 1 ? "\u{25E6}" : "\u{25AA}")
                case .ordered(let n): glyph = n
                }
                out.append(NSAttributedString(string: glyph + "\t", attributes: [
                    .font: markerFont,
                    .foregroundColor: markerColor,
                    .paragraphStyle: p,
                ]))
                out.append(inlineAttributed(parsed.body, size: bodySize, color: textColor, paragraph: p, dark: dark, scale: scale))
            } else {
                // Continuation line indented under the previous list item.
                let cont = NSMutableParagraphStyle()
                cont.minimumLineHeight = lineH
                cont.maximumLineHeight = lineH
                cont.firstLineHeadIndent = indent + markerWidth
                cont.headIndent = indent + markerWidth
                cont.paragraphSpacing = idx + 1 < lines.count ? 4 * scale : 0
                out.append(inlineAttributed(String(trimmed), size: bodySize, color: fg, paragraph: cont, dark: dark, scale: scale))
            }
            if idx + 1 < lines.count {
                out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: p]))
            }
        }
        return out
    }

    private enum ListMarkerKind {
        case checked
        case unchecked
        case bullet(String)
        case ordered(String)
    }

    private nonisolated static func parseListLine(_ trimmed: Substring) -> (kind: ListMarkerKind, body: String)? {
        if let first = trimmed.first, first == "-" || first == "*" || first == "+", trimmed.dropFirst().first == " " {
            let rest = trimmed.dropFirst(2)
            if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
                return (.checked, String(rest.dropFirst(4)))
            }
            if rest.hasPrefix("[ ] ") {
                return (.unchecked, String(rest.dropFirst(4)))
            }
            return (.bullet(String(first)), String(rest))
        }
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        if !digits.isEmpty, digits.count <= 4 {
            let afterDigits = trimmed.dropFirst(digits.count)
            if let punct = afterDigits.first, punct == "." || punct == ")", afterDigits.dropFirst().first == " " {
                return (.ordered(String(digits) + "."), String(afterDigits.dropFirst(2)))
            }
        }
        return nil
    }

    /// Aligned monospaced fallback for `.table` blocks in plain-`NSTextView` contexts.
    private nonisolated static func buildTableFallbackAttributed(_ table: MarkdownTable, dark: Bool, scale: CGFloat) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: QI.Typo.Size.code * scale, weight: .regular)
        let bold = NSFont.monospacedSystemFont(ofSize: QI.Typo.Size.code * scale, weight: .semibold)
        let fg = ink(QI.Hex.text, dark: dark)
        let mute = ink(QI.Hex.textMuted, dark: dark)
        let colCount = table.headers.count
        var widths = table.headers.map(\.count)
        for row in table.rows {
            for i in 0..<min(colCount, row.count) { widths[i] = max(widths[i], row[i].count) }
        }
        func formatRow(_ cells: [String]) -> String {
            cells.enumerated().map { i, c in
                let w = i < widths.count ? widths[i] : c.count
                let pad = max(0, w - c.count)
                let align = i < table.alignments.count ? table.alignments[i] : .left
                switch align {
                case .right: return String(repeating: " ", count: pad) + c
                case .center:
                    let l = pad / 2
                    return String(repeating: " ", count: l) + c + String(repeating: " ", count: pad - l)
                case .left: return c + String(repeating: " ", count: pad)
                }
            }.joined(separator: "  │  ")
        }
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: formatRow(table.headers) + "\n", attributes: [.font: bold, .foregroundColor: fg]))
        let rule = widths.map { String(repeating: "─", count: max(1, $0)) }.joined(separator: "──┼──")
        out.append(NSAttributedString(string: rule, attributes: [.font: font, .foregroundColor: mute]))
        for row in table.rows {
            out.append(NSAttributedString(string: "\n" + formatRow(row), attributes: [.font: font, .foregroundColor: fg]))
        }
        return out
    }
}
