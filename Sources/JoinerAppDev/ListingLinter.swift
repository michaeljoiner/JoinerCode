import Foundation

public struct LocaleListing: Sendable, Equatable, Codable {
    public var name: String
    public var subtitle: String
    public var keywords: String
    public var promotionalText: String
    public var description: String
    public var whatsNew: String
    public init(name: String = "", subtitle: String = "", keywords: String = "", promotionalText: String = "",
                description: String = "", whatsNew: String = "") {
        self.name = name; self.subtitle = subtitle; self.keywords = keywords; self.promotionalText = promotionalText
        self.description = description; self.whatsNew = whatsNew
    }
}

public struct ListingDraft: Sendable, Equatable, Codable {
    public var primaryLocale: String
    public var locales: [String: LocaleListing]
    public init(primaryLocale: String, locales: [String: LocaleListing]) { self.primaryLocale = primaryLocale; self.locales = locales }
}

public enum LintSeverity: String, Sendable, Codable, Comparable {
    case info, warning, error
    private var rank: Int { switch self { case .info: 0; case .warning: 1; case .error: 2 } }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

public struct LintIssue: Sendable, Equatable, Codable {
    public var locale: String
    public var field: String
    public var rule: String
    public var severity: LintSeverity
    public var message: String
    public var fix: String?
}

public struct KeywordBudget: Sendable, Equatable, Codable {
    public var limit: Int
    public var bytesUsed: Int
    public var bytesLeft: Int { max(0, limit - bytesUsed) }
    public var terms: [String]
    /// Terms that already appear in name or subtitle (Apple indexes those), or repeat in the field.
    public var wastedTerms: [String]
    public var wastedBytes: Int
}

public struct LintReport: Sendable, Equatable, Codable {
    public var issues: [LintIssue]
    public var budgets: [String: KeywordBudget]
    public var errors: [LintIssue] { issues.filter { $0.severity == .error } }
    public var isPublishable: Bool { errors.isEmpty }
}

public struct ListingLinter: Sendable {
    public static let nameLimit = 30, subtitleLimit = 30, keywordBytes = 100
    public static let promoLimit = 170, descriptionLimit = 4000, whatsNewLimit = 4000

    public var trademarkTerms: Set<String>
    public var fillerTerms: Set<String> = ["app", "apps", "free", "ios", "iphone", "ipad", "application"]
    /// Locales the app should ship in besides the primary. Missing ones are flagged.
    public var expectedLocales: [String]

    public init(trademarkTerms: Set<String> = ["apple", "iphone", "ipad", "google", "facebook", "instagram", "tiktok",
                                                "whatsapp", "snapchat", "youtube", "netflix", "spotify", "amazon", "android"],
                expectedLocales: [String] = []) {
        self.trademarkTerms = trademarkTerms; self.expectedLocales = expectedLocales
    }

    static let stopwords: Set<String> = ["the", "and", "for", "you", "your", "with", "that", "this", "are", "from", "have", "has",
                                         "can", "will", "its", "our", "all", "any", "but", "not", "more", "get", "use", "into",
                                         "out", "one", "new", "now", "was", "were", "they", "their", "them", "then", "than",
                                         "when", "what", "which", "also", "each", "just", "like", "make", "most", "such", "only"]

    public static func words(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    /// Crude singular stem so "photo" and "photos" collide.
    static func stem(_ w: String) -> String {
        if w.count > 4, w.hasSuffix("ies") { return String(w.dropLast(3)) + "y" }
        if w.count > 4, w.hasSuffix("es"), ["s", "x", "z", "ch", "sh"].contains(where: { w.dropLast(2).hasSuffix($0) }) { return String(w.dropLast(2)) }
        if w.count > 3, w.hasSuffix("s"), !w.hasSuffix("ss") { return String(w.dropLast()) }
        return w
    }

    public func lint(_ draft: ListingDraft) -> LintReport {
        var issues: [LintIssue] = []
        var budgets: [String: KeywordBudget] = [:]
        for (locale, l) in draft.locales.sorted(by: { $0.key < $1.key }) {
            let (i, b) = lint(locale: locale, l)
            issues += i; budgets[locale] = b
        }
        issues += localeCoverage(draft)
        return LintReport(issues: issues, budgets: budgets)
    }

    func localeCoverage(_ draft: ListingDraft) -> [LintIssue] {
        var out: [LintIssue] = []
        if draft.locales[draft.primaryLocale] == nil {
            out.append(LintIssue(locale: draft.primaryLocale, field: "locale", rule: "missing-primary", severity: .error,
                                 message: "Primary locale \(draft.primaryLocale) has no listing.", fix: "Add the primary locale first."))
        }
        for loc in expectedLocales where draft.locales[loc] == nil {
            out.append(LintIssue(locale: loc, field: "locale", rule: "missing-locale", severity: .warning,
                                 message: "No listing for \(loc).", fix: "Localize name, subtitle, keywords and description. Extra locales add indexed keyword space."))
        }
        if let p = draft.locales[draft.primaryLocale] {
            for (loc, l) in draft.locales where loc != draft.primaryLocale {
                for (field, primary, local) in [("subtitle", p.subtitle, l.subtitle), ("keywords", p.keywords, l.keywords),
                                                ("description", p.description, l.description), ("promotionalText", p.promotionalText, l.promotionalText)]
                where !primary.isEmpty && local.isEmpty {
                    out.append(LintIssue(locale: loc, field: field, rule: "missing-field", severity: .warning,
                                         message: "\(field) is set for \(draft.primaryLocale) but empty for \(loc).", fix: "Translate \(field) for \(loc)."))
                }
            }
        }
        return out
    }

    func lint(locale: String, _ l: LocaleListing) -> ([LintIssue], KeywordBudget) {
        var out: [LintIssue] = []
        func add(_ field: String, _ rule: String, _ sev: LintSeverity, _ msg: String, _ fix: String? = nil) {
            out.append(LintIssue(locale: locale, field: field, rule: rule, severity: sev, message: msg, fix: fix))
        }

        if l.name.isEmpty { add("name", "empty", .error, "Name is empty.", "Add a name of up to 30 characters.") }
        if l.name.count > Self.nameLimit { add("name", "too-long", .error, "Name is \(l.name.count) characters; limit is 30.", "Cut \(l.name.count - 30) characters.") }
        if l.subtitle.count > Self.subtitleLimit { add("subtitle", "too-long", .error, "Subtitle is \(l.subtitle.count) characters; limit is 30.", "Cut \(l.subtitle.count - 30) characters.") }
        if l.subtitle.isEmpty { add("subtitle", "empty", .info, "No subtitle. It is indexed for search and shown under the name.", "Add a 30 character benefit line with different words than the name.") }
        if l.promotionalText.count > Self.promoLimit { add("promotionalText", "too-long", .error, "Promotional text is \(l.promotionalText.count) characters; limit is 170.", "Cut \(l.promotionalText.count - 170) characters.") }
        if l.description.count > Self.descriptionLimit { add("description", "too-long", .error, "Description is \(l.description.count) characters; limit is 4000.", "Cut \(l.description.count - 4000) characters.") }
        if l.whatsNew.count > Self.whatsNewLimit { add("whatsNew", "too-long", .error, "What's New is \(l.whatsNew.count) characters; limit is 4000.", "Cut \(l.whatsNew.count - 4000) characters.") }

        // Keywords
        let bytes = l.keywords.utf8.count
        if bytes > Self.keywordBytes { add("keywords", "too-long", .error, "Keywords use \(bytes) bytes; limit is 100.", "Remove \(bytes - 100) bytes. Non-ASCII characters cost more than one byte.") }
        if l.keywords.contains(", ") || l.keywords.contains(" ,") {
            add("keywords", "spaces-after-comma", .warning, "Spaces around commas waste bytes.", "Use commas with no spaces: \(Self.compact(l.keywords)).")
        }
        let terms = l.keywords.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        let nameWords = Set((Self.words(l.name) + Self.words(l.subtitle)).map(Self.stem))
        var wasted: [String] = []
        var seenStems: [String: String] = [:]
        for t in terms {
            let ws = Self.words(t)
            let stems = ws.map(Self.stem)
            if stems.allSatisfy({ nameWords.contains($0) }) && !stems.isEmpty {
                wasted.append(t)
                add("keywords", "repeated-in-title", .warning, "'\(t)' is already indexed from the name or subtitle.", "Remove '\(t)' and use the \(t.utf8.count + 1) bytes for a new term.")
                continue
            }
            let key = stems.joined(separator: " ")
            if let prior = seenStems[key] {
                wasted.append(t)
                if prior == t { add("keywords", "duplicate", .warning, "'\(t)' appears twice.", "Remove the duplicate.") }
                else { add("keywords", "plural-duplicate", .warning, "'\(t)' duplicates '\(prior)' (Apple matches singular and plural).", "Keep one of them.") }
            } else { seenStems[key] = t }
            for w in ws where fillerTerms.contains(w) {
                wasted.append(t)
                add("keywords", "filler", .warning, "'\(w)' is filler; it adds no ranking value.", "Replace with a descriptive term.")
            }
        }
        for w in Set(Self.words(l.name)).intersection(Self.words(l.subtitle)).subtracting(Self.stopwords) where w.count > 2 {
            add("subtitle", "repeated-in-name", .warning, "'\(w)' appears in both name and subtitle.", "Use a different word in the subtitle to widen indexed terms.")
        }
        for w in Self.words(l.name + " " + l.subtitle) where fillerTerms.contains(w) {
            add("name", "filler", .info, "'\(w)' in the name or subtitle uses space without helping ranking.", "Replace it with a feature or benefit word.")
        }
        let tm = Set(Self.words(l.name + " " + l.subtitle + " " + terms.joined(separator: " "))).intersection(trademarkTerms)
        for t in tm.sorted() {
            add("keywords", "trademark", .warning, "'\(t)' is a trademarked or competitor term; Apple can reject listings that use them.", "Remove it unless you have the right to use it.")
        }
        if terms.isEmpty { add("keywords", "empty", .warning, "No keywords set.", "Fill the 100 byte budget with terms not in your name or subtitle.") }
        let budget = KeywordBudget(limit: Self.keywordBytes, bytesUsed: bytes, terms: terms, wastedTerms: Array(Set(wasted)).sorted(),
                                   wastedBytes: Set(wasted).reduce(0) { $0 + $1.utf8.count + 1 })
        if !l.keywords.isEmpty && budget.bytesLeft > 20 {
            add("keywords", "unused-budget", .info, "\(budget.bytesLeft) keyword bytes unused.", "Add more terms; unused bytes are lost ranking surface.")
        }

        // Description density and keyword presence
        let dWords = Self.words(l.description).filter { $0.count > 2 && !Self.stopwords.contains($0) }
        if dWords.count >= 50 {
            var freq: [String: Int] = [:]
            for w in dWords { freq[Self.stem(w), default: 0] += 1 }
            for (w, n) in freq.sorted(by: { $0.value > $1.value }).prefix(3) where Double(n) / Double(dWords.count) > 0.05 && n >= 8 {
                add("description", "keyword-stuffing", .warning, "'\(w)' appears \(n) times (\(Int(Double(n) / Double(dWords.count) * 100))% of words).", "Rewrite for readers; heavy repetition can fail review and does not help ranking.")
            }
        }
        let descStems = Set(Self.words(l.description).map(Self.stem))
        let missing = terms.filter { t in !Self.words(t).map(Self.stem).allSatisfy(descStems.contains) }
        if !l.description.isEmpty, !missing.isEmpty, missing.count == terms.count, terms.count >= 3 {
            add("description", "keywords-absent", .info, "None of your keywords appear in the description.", "Work two or three of them in naturally.")
        }
        if l.description.lowercased().contains("best app") || l.description.lowercased().contains("#1") {
            add("description", "superlative", .info, "Unverifiable superlatives ('best app', '#1') can draw review rejections.", "Replace with specific facts.")
        }
        return (out, budget)
    }

    static func compact(_ k: String) -> String {
        k.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ",")
    }

    /// Keywords with duplicates, filler and title words removed, packed in original order within 100 bytes.
    public func optimizedKeywords(_ l: LocaleListing) -> String {
        let titleStems = Set((Self.words(l.name) + Self.words(l.subtitle)).map(Self.stem))
        var seen = Set<String>(), kept: [String] = [], used = 0
        for t in l.keywords.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) where !t.isEmpty {
            let ws = Self.words(t).map(Self.stem)
            if ws.allSatisfy(titleStems.contains) || ws.contains(where: { fillerTerms.contains($0) }) { continue }
            let key = ws.joined(separator: " ")
            guard seen.insert(key).inserted else { continue }
            let cost = t.utf8.count + (kept.isEmpty ? 0 : 1)
            if used + cost > Self.keywordBytes { continue }
            kept.append(t); used += cost
        }
        return kept.joined(separator: ",")
    }
}
