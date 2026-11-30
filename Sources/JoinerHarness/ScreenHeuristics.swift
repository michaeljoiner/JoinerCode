import Foundation
import JoinerProtocol

// Not called outside tests: the daemon reads screens through PromptSync (ScreenPrompts.swift in
// JoinerDaemonKit). Kept, with its known defects fixed, for when heuristic harnesses get an
// event-driven quiet-screen check.

/// Screen-model heuristics for harnesses without hooks (agy, generic, pi).
/// The daemon feeds the visible screen lines (bottom last) and how long output has been quiet.
public struct ScreenHeuristics: Sendable {
    public var sessionID: SessionID
    /// Quiet time before a menu or question counts as waiting (lets a redraw finish).
    public var promptQuiet: TimeInterval
    /// Quiet time before a bare ready prompt counts as done.
    public var idleQuiet: TimeInterval
    public var extraPatterns: [String]

    public init(sessionID: SessionID, promptQuiet: TimeInterval = 1.0, idleQuiet: TimeInterval = 3.0,
                extraPatterns: [String] = []) {
        self.sessionID = sessionID; self.promptQuiet = promptQuiet
        self.idleQuiet = idleQuiet; self.extraPatterns = extraPatterns
    }

    // Compiled once; `nil` only if a pattern is invalid, which the tests would catch.
    private static func regex(_ p: String, _ o: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: p, options: o)
    }
    private static let limitPattern = regex(#"rate[- ]limit(ed)?|usage limit|hit your (\w+ )?limit|limit reached|quota (exceeded|exhausted)|too many requests|resource[_ ]exhausted"#)
    private static let ynPattern = regex(#"[\[(]\s*(y/n|yes/no)\s*[\])]"#)
    private static let askPattern = regex(#"do you want|would you like to|allow (this|the|me|it)|approve|proceed\?|permission to|trust (this|the) (folder|directory|workspace)"#)
    private static let menuLine = regex(#"^\s*(?:[❯>›▶●○*]\s*)?\[?(\d{1,2})[.):\]]\s+(\S.*?)\s*[│|]?\s*$"#, [])
    private static let readyPrompt = regex(#"^\s*[│|]?\s*[>❯›]\s*[│|]?\s*$"#)
    /// Only the last few lines can say the agent hit a limit: code or prose about rate limits higher
    /// up the screen must not.
    static let limitLines = 3

    public func evaluate(screenLines: [String], quietFor: TimeInterval) -> HookOutcome? {
        let lines = screenLines.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r")) }
        guard let lastIdx = lines.lastIndex(where: { !$0.isEmpty }) else { return nil }
        // Only look at the bottom of the screen; older scrollback must not retrigger.
        let window = Array(lines[max(0, lastIdx - 24)...lastIdx])

        let tail = window.filter { !$0.isEmpty }.suffix(Self.limitLines)
        if let line = tail.last(where: { matches(Self.limitPattern, $0) }) {
            let a = Attention(sessionID: sessionID, kind: .limit, title: "Rate limit reached", detail: clip(line))
            return HookOutcome(newState: .rateLimited, attention: a, lastMessage: clip(line))
        }
        guard quietFor >= promptQuiet else { return nil }

        let menu = numberedMenu(window)
        let context = window.reversed().drop(while: { $0.isEmpty }).prefix(14).joined(separator: "\n")
        let asks = matches(Self.askPattern, context) || extraPatterns.contains { matches(Self.regex($0), context) }

        if menu.options.count >= 2 && (menu.hasSelectionMarker || asks) {
            let kind: AttentionKind = asks ? .permission : .question
            let options = menu.options.map { o -> AttentionOption in
                var o = o; o.role = kind == .permission ? Self.role(of: o.label) : .other; return o
            }
            let a = Attention(sessionID: sessionID, kind: kind, title: menu.title ?? "Choose an option",
                              options: options)
            return HookOutcome(newState: .needsInput, attention: a)
        }
        if let last = window.last(where: { !$0.isEmpty }), matches(Self.ynPattern, last) {
            let a = Attention(sessionID: sessionID, kind: asks ? .permission : .question, title: clip(last) ?? "Confirm",
                              options: [AttentionOption(id: "yes", label: "Yes", keystrokes: "y\r", isPrimary: true,
                                                        role: asks ? .allow : .other),
                                        AttentionOption(id: "no", label: "No", keystrokes: "n\r", role: asks ? .deny : .other)])
            return HookOutcome(newState: .needsInput, attention: a)
        }
        if asks, let q = window.last(where: { matches(Self.askPattern, $0) }), q.hasSuffix("?") || q.hasSuffix(":") {
            // No menu to pick from: a bare Enter would submit the composer if the question is gone,
            // so the card only takes a typed answer.
            let a = Attention(sessionID: sessionID, kind: .permission, title: clip(q) ?? "Confirm", acceptsText: true)
            return HookOutcome(newState: .needsInput, attention: a)
        }
        if quietFor >= idleQuiet, let last = window.last(where: { !$0.isEmpty }),
           matches(Self.readyPrompt, last) || window.suffix(4).contains(where: { matches(Self.readyPrompt, $0) }) {
            return HookOutcome(newState: .done, resolvesAttention: true)
        }
        return nil
    }

    /// Extracts a numbered menu from the bottom of the window.
    func numberedMenu(_ window: [String]) -> (options: [AttentionOption], title: String?, hasSelectionMarker: Bool) {
        guard let re = Self.menuLine else { return ([], nil, false) }
        var items: [(Int, String, Bool)] = []
        var firstIdx: Int?
        var i = window.count - 1
        // Walk up from the bottom, skipping blank, box-drawing and hint lines, collecting contiguous items.
        while i >= 0 {
            let line = window[i]
            if let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let nr = Range(m.range(at: 1), in: line), let lr = Range(m.range(at: 2), in: line), let n = Int(line[nr]) {
                let marked = line.drop(while: { $0 == " " || $0 == "│" }).first.map { "❯>›▶".contains($0) } ?? false
                items.append((n, String(line[lr]), marked)); firstIdx = i
            } else if !items.isEmpty, !line.isEmpty, !isDecoration(line) {
                if line.hasPrefix(" ") || line.hasPrefix("\t") { /* wrapped option text */ } else { break }
            } else if !items.isEmpty && line.isEmpty { break }
            i -= 1
        }
        items.reverse()
        guard items.count >= 2, items.first?.0 == 1 else { return ([], nil, false) }
        let opts = items.map { AttentionOption(id: "opt\($0.0)", label: $0.1, keystrokes: String($0.0), isPrimary: $0.0 == 1) }
        var title: String?
        if let f = firstIdx {
            title = window[..<f].reversed().first(where: { !$0.isEmpty && !isDecoration($0) }).flatMap(clip)
        }
        return (opts, title, items.contains { $0.2 })
    }

    private func isDecoration(_ s: String) -> Bool {
        s.allSatisfy { "─━│┃╭╮╰╯┌┐└┘═║ -_|+".contains($0) }
    }

    private func matches(_ re: NSRegularExpression?, _ s: String) -> Bool {
        guard let re else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Allow, allow always or deny, from a permission menu row's label. Unclear rows are `.other`.
    static func role(of label: String) -> AttentionOptionRole {
        let l = label.lowercased()
        let first = l.split(whereSeparator: { !$0.isLetter && $0 != "'" }).first.map(String.init) ?? ""
        if ["no", "deny", "reject", "decline", "don't", "dont"].contains(first) { return .deny }
        guard ["yes", "allow", "approve", "always", "proceed", "trust"].contains(first) else { return .other }
        let standing = ["don't ask again", "dont ask again", "do not ask again", "always", "allow all", "this session"]
        return standing.contains(where: l.contains) ? .allowAlways : .allow
    }

    private func clip(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: " │|\t"))
        guard !t.isEmpty else { return nil }
        return t.count > 200 ? String(t.prefix(199)) + "…" : t
    }
}
