import Foundation
import JoinerProtocol

// What a harness's terminal is asking right now, read off the visible screen.
//
// Hooks and OSC 7501 say *when* an agent waits; only the screen says what it shows and where the
// cursor is. Each reader below knows one harness's menus, checked live against the installed CLIs
// (2026-11-01): Claude Code 2.1.316 (permission dialog, AskUserQuestion tabs and review screen),
// Codex 0.157 (command approval, request_user_input), Antigravity 1.4.12 (AskQuestion). Anything
// else falls back to a numbered menu with a cursor marker, the shape almost every TUI menu takes.
// Claude Code 2.1.337 (2026-12-05) changed three of its screens: a blank line under the question
// tabs, a review screen titled "Review your answers" with no key hint, and a plan approval menu
// whose third row takes text. The captures are in ScreenPromptLiveCaptureTests.
//
// Keys are worked out from the screen as it is (cursor row included), so the daemon reads the screen
// again right before it types an answer and uses the keys from that read.

/// A menu or question on an agent's screen.
public struct ScreenPrompt: Equatable, Sendable {
    public enum Kind: String, Sendable { case permission, question }

    public struct Option: Equatable, Sendable {
        public var label: String
        public var detail: String?
        /// Each string is written on its own; TUIs drop keys that arrive in one read.
        public var keys: [String]
        public var isPrimary: Bool
        /// Multiple choice: whether it's ticked. Nil on single choice.
        public var checked: Bool?
        /// The "submit" row a multiple-choice card adds (not a choice itself).
        public var isDone: Bool

        public init(label: String, detail: String? = nil, keys: [String], isPrimary: Bool = false,
                    checked: Bool? = nil, isDone: Bool = false) {
            self.label = label; self.detail = detail; self.keys = keys; self.isPrimary = isPrimary
            self.checked = checked; self.isDone = isDone
        }

        /// What choosing this option does, read from its label and keys. Only permission menus have
        /// an allow or a deny; anything not clearly one of them is `.other`, never a guessed deny.
        public func role(in kind: Kind) -> AttentionOptionRole {
            guard kind == .permission, !isDone else { return .other }
            let l = label.lowercased().trimmingCharacters(in: .whitespaces)
            let first = l.split(whereSeparator: { !$0.isLetter && $0 != "'" }).first.map(String.init) ?? ""
            if ["no", "deny", "reject", "decline", "don't", "dont"].contains(first) { return .deny }
            let standing = ["don't ask again", "don’t ask again", "dont ask again", "do not ask again", "always", "allow all",
                            "for this session", "during this session", "for the rest of", "auto mode"]
            if ["yes", "allow", "approve", "always", "proceed", "trust"].contains(first) {
                return standing.contains(where: l.contains) ? .allowAlways : .allow
            }
            if keys == ["\u{1b}"] { return .deny }
            return .other
        }
    }

    public var kind: Kind
    public var title: String
    public var detail: String?
    public var options: [Option]
    public var multiSelect: Bool
    /// Keys before and after a typed answer, when the menu takes one ("Type something", "Write-in",
    /// "None of the above" with notes). Nil when it doesn't.
    public var textBefore: [String]?
    public var textAfter: [String]
    /// "Question 2 of 3" when the menu says so.
    public var step: Int?
    public var steps: Int?

    public init(kind: Kind, title: String, detail: String? = nil, options: [Option], multiSelect: Bool = false,
                textBefore: [String]? = nil, textAfter: [String] = ["\r"], step: Int? = nil, steps: Int? = nil) {
        self.kind = kind; self.title = title; self.detail = detail; self.options = options
        self.multiSelect = multiSelect; self.textBefore = textBefore; self.textAfter = textAfter
        self.step = step; self.steps = steps
    }

    /// Cursor movement changes the keys, not the question. Commands, target paths,
    /// choices, selection state and question numbers all affect what an answer means.
    public var signature: String {
        var fields = [kind.rawValue, title, detail ?? "", String(step ?? 0), String(steps ?? 0),
                      String(multiSelect), String(textBefore != nil)]
        for option in options {
            fields += [option.label, option.detail ?? "", String(option.isDone),
                       option.checked.map { String($0) } ?? "", option.role(in: kind).rawValue]
        }
        return fields.map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// Keys for a typed answer, or nil when the menu takes none.
    public func keys(forText text: String) -> [String]? {
        guard let before = textBefore else { return nil }
        let line = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return before + [line] + textAfter
    }
}

public enum ScreenPromptReader {
    /// The prompt on `lines` (the visible screen, top to bottom), or nil when nothing is asked.
    public static func read(harness: String, lines: [String]) -> ScreenPrompt? {
        let window = bottom(lines)
        guard !window.isEmpty else { return nil }
        switch harness {
        case "claude":
            return claudeQuestion(window) ?? claudeReview(window) ?? claudePlan(window) ?? claudeNumbered(window) ?? selectMenu(window)
        case "codex": return codexQuestion(window) ?? numbered(window, permissionCue: codexCue) ?? selectMenu(window)
        case "agy": return agyQuestion(window) ?? agySelect(window) ?? numbered(window, permissionCue: genericCue)
        default: return numbered(window, permissionCue: genericCue) ?? selectMenu(window)
        }
    }

    /// True when the bottom of the screen ends in a dialog's key hint ("Enter to confirm · Esc to
    /// cancel"): the agent is stopped on an interactive prompt, whether or not a reader above could
    /// make out its options.
    public static func waitsOnPrompt(_ lines: [String], harness: String? = nil) -> Bool {
        waits(bottom(lines), harness: harness)
    }

    /// `waitsOnPrompt` for a window `bottom` already cut. Claude Code's newer dialogs carry no key hint
    /// (the review screen, plan approval), so there a numbered menu with the cursor on a row, sitting
    /// at the very bottom of the screen, counts too.
    static func waits(_ w: [String], harness: String?) -> Bool {
        if hintIndex(w, harness: harness) != nil { return true }
        return harness == "claude" && cursorMenuAtBottom(w)
    }

    /// A Claude menu with the cursor on one of its rows and at most three lines of text under its last
    /// row. A numbered list in a message the person sent is echoed with the same "❯ 1." but has the
    /// input box and the status lines under it.
    static func cursorMenuAtBottom(_ w: [String]) -> Bool {
        guard let rows = menu(w, claude: true), let last = rows.last else { return false }
        return w[(last.index + 1)...].filter { !trimmed($0).isEmpty && !isRule($0) }.count <= 3
    }

    // MARK: Lines

    /// The bottom of the screen, right-trimmed, without box borders. Menus live there; older
    /// scrollback must not count.
    static func bottom(_ lines: [String]) -> [String] {
        let cleaned = lines.map { line -> String in
            var s = line
            while let f = s.first, "│┃|".contains(f) { s.removeFirst() }
            while let l = s.last, "│┃| ".contains(l) { s.removeLast() }
            return s
        }
        guard let last = cleaned.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return [] }
        return Array(cleaned[max(0, last - 39)...last])
    }

    static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }

    static func isRule(_ s: String) -> Bool {
        let t = trimmed(s)
        return !t.isEmpty && t.allSatisfy { "─━═╌┄-_╭╮╰╯┌┐└┘ ".contains($0) }
    }

    /// One numbered menu row: its number, text, whether the cursor is on it, and its indent.
    struct Row {
        var index: Int          // line index in the window
        var number: Int
        var text: String
        var cursor: Bool
        var indent: Int
    }

    private static let rowPattern = try? NSRegularExpression(pattern: #"^(\s*)([❯›>▶]\s*)?(\d{1,2})\.\s+(\S.*)$"#)
    /// Claude Code's menus mark the cursor with ❯ only; `>` there is a quoted line (`> 1. foo`).
    private static let claudeRowPattern = try? NSRegularExpression(pattern: #"^(\s*)(❯\s*)?(\d{1,2})\.\s+(\S.*)$"#)

    static func row(_ line: String, at i: Int, claude: Bool = false) -> Row? {
        guard let re = claude ? claudeRowPattern : rowPattern,
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let n = Range(m.range(at: 3), in: line).flatMap({ Int(line[$0]) }),
              let tr = Range(m.range(at: 4), in: line) else { return nil }
        let indent = Range(m.range(at: 1), in: line).map { line[$0].count } ?? 0
        return Row(index: i, number: n, text: trimmed(String(line[tr])), cursor: m.range(at: 2).location != NSNotFound, indent: indent)
    }

    /// The last run of rows numbered 1, 2, 3… in the window, with the lines between them (wrapped
    /// text, descriptions) allowed. Nil unless at least two rows and one carries the cursor.
    static func menu(_ w: [String], needsCursor: Bool = true, claude: Bool = false) -> [Row]? {
        var rows: [Row] = []
        for (i, line) in w.enumerated() {
            guard let r = row(line, at: i, claude: claude) else { continue }
            if r.number == 1 { rows = [r] }
            else if let last = rows.last, r.number == last.number + 1, i - last.index <= 4 { rows.append(r) }
        }
        guard rows.count >= 2, !needsCursor || rows.contains(where: \.cursor) else { return nil }
        return rows
    }

    /// Lines between two menu rows that belong to the first (descriptions, wrapped labels).
    static func continuation(_ w: [String], after r: Row, before next: Int) -> String? {
        let extra = w[(r.index + 1)..<min(next, w.count)].map(trimmed).filter { !$0.isEmpty && !isRule($0) }
        return extra.isEmpty ? nil : extra.joined(separator: " ")
    }

    /// The nearest text above `index`, skipping rules, as a title.
    static func titleAbove(_ w: [String], _ index: Int) -> (title: String, at: Int)? {
        var i = index - 1
        while i >= 0 {
            let t = trimmed(w[i])
            if !t.isEmpty, !isRule(t) { return (t, i) }
            i -= 1
        }
        return nil
    }

    static func splitColumns(_ text: String) -> (String, String?) {
        guard let r = text.range(of: #"\s{2,}"#, options: .regularExpression) else { return (text, nil) }
        let detail = trimmed(String(text[r.upperBound...]))
        return (trimmed(String(text[..<r.lowerBound])), detail.isEmpty ? nil : detail)
    }

    /// Moves the cursor from `from` to `to` with arrow keys.
    static func arrows(from: Int, to: Int) -> [String] {
        to >= from ? Array(repeating: "\u{1b}[B", count: to - from) : Array(repeating: "\u{1b}[A", count: from - to)
    }

    // MARK: Generic numbered menu

    static let claudeCue = #"do you want|would you like|allow|permission|proceed\?|requires approval"#
    static let codexCue = #"would you like to (run|make|apply)|approve|allow|proceed"#
    static let genericCue = #"do you want|would you like|allow|approve|permission|proceed\?|trust (this|the)"#

    /// A numbered menu with a cursor: a permission when the lines above ask for one, else a question.
    /// Digits pick an option in every TUI checked; a "(y)" style hint is used when present.
    static func numbered(_ w: [String], permissionCue: String, claude: Bool = false) -> ScreenPrompt? {
        guard let rows = menu(w, claude: claude) else { return nil }
        let first = rows[0]
        guard var (title, titleAt) = titleAbove(w, first.index) else { return nil }
        // The question line beats the nearest line (Codex puts the command between them).
        let questions = (max(0, first.index - 8)..<first.index).reversed().filter { trimmed(w[$0]).hasSuffix("?") }
        let asking = questions.first { w[$0].range(of: permissionCue, options: [.regularExpression, .caseInsensitive]) != nil }
        if let q = asking ?? questions.first {
            title = trimmed(w[q]); titleAt = q
        }
        let context = w[max(0, titleAt - 8)...titleAt].joined(separator: "\n")
        let asks = context.range(of: permissionCue, options: [.regularExpression, .caseInsensitive]) != nil
        // The command or file the agent wants to touch: below the question (Codex) or above it (Claude).
        let below = w[(titleAt + 1)..<first.index].map(trimmed).filter { !$0.isEmpty && !isRule($0) }
        let above = below.isEmpty ? w[max(0, titleAt - 8)..<titleAt].map(trimmed).filter { !$0.isEmpty && !isRule($0) } : below
        var options: [ScreenPrompt.Option] = []
        for (k, r) in rows.enumerated() {
            let next = k + 1 < rows.count ? rows[k + 1].index : r.index + 1
            var (label, detail) = splitColumns(r.text)
            var keys = ["\(r.number)"]
            // Codex shortcut hints: "Yes, proceed (y)", "No, and tell Codex what to do differently (esc)".
            if let h = label.range(of: #"\s*\((y|p|n|a|esc)\)$"#, options: .regularExpression) {
                let hint = label[h].trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
                keys = [hint == "esc" ? "\u{1b}" : hint]
                label = String(label[..<h.lowerBound])
            }
            if detail == nil { detail = continuation(w, after: r, before: next) }
            options.append(.init(label: label, detail: detail == label ? nil : detail, keys: keys, isPrimary: r.number == 1))
        }
        return ScreenPrompt(kind: asks ? .permission : .question, title: title,
                            detail: asks && !above.isEmpty ? above.suffix(4).joined(separator: "\n") : nil,
                            options: options)
    }

    // MARK: Unnumbered select menu

    /// The key hint under a dialog's choices. Claude Code: "Enter to confirm · Esc to cancel"; other
    /// TUIs: "enter to select", "esc to go back", "↑↓ to navigate".
    static let selectHint = #"\benter to (confirm|select|continue|submit|choose)\b|\besc to (cancel|exit|go back|close)\b|↑\s*/?\s*↓ to (select|navigate|move)"#
    static let cursorMarks: Set<Character> = ["❯", "›", "▶", "➤", "→"]

    /// The line of the window holding the dialog's key hint, when it sits at the bottom (the last
    /// few lines), else nil.
    static func hintIndex(_ w: [String], harness: String? = nil) -> Int? {
        // Antigravity's status bar says "esc to cancel" the whole time it works, so only its dialogs'
        // own hint counts there.
        if harness == "agy" { return agyHintIndex(w) }
        guard let i = w.lastIndex(where: { $0.range(of: selectHint, options: [.regularExpression, .caseInsensitive]) != nil }),
              i >= w.count - 6 else { return nil }
        return i
    }

    /// A choice list with no numbers: one row carries the cursor, the others sit at its text's
    /// column, and a key hint follows. Claude Code draws its folder dialogs this way (2.1.326, the
    /// `--add-dir` trust question: "❯ No, exit" / "Yes, add it" / "Enter to confirm · Esc to cancel"),
    /// as do many TUI confirm boxes. An option is picked by moving the cursor with arrows, then Return.
    static func selectMenu(_ w: [String]) -> ScreenPrompt? {
        guard let hint = hintIndex(w) else { return nil }
        // The block of rows right above the hint (a blank line or two may sit between).
        var end = hint - 1
        while end >= 0, trimmed(w[end]).isEmpty, end >= hint - 3 { end -= 1 }
        guard end >= 0, !trimmed(w[end]).isEmpty else { return nil }
        var start = end
        while start > 0, start > end - 12, !trimmed(w[start - 1]).isEmpty, !isRule(w[start - 1]) { start -= 1 }
        // Exactly one cursor row in the block, and its label's column.
        func cursorText(_ line: String) -> (column: Int, text: String)? {
            let lead = line.prefix(while: { $0 == " " }).count
            let rest = line.dropFirst(lead)
            guard let mark = rest.first, cursorMarks.contains(mark) else { return nil }
            let after = rest.dropFirst()
            let gap = after.prefix(while: { $0 == " " }).count
            let text = trimmed(String(after))
            guard gap > 0, !text.isEmpty else { return nil }
            return (lead + 1 + gap, text)
        }
        let cursors = (start...end).filter { cursorText(w[$0]) != nil }
        guard cursors.count == 1, let c = cursors.first, let cur = cursorText(w[c]) else { return nil }
        // Rows: lines at the cursor text's column (one off is fine). Lines indented further belong to the
        // row above them; a line further left ends the menu there.
        var rows: [(index: Int, label: String, detail: [String])] = []
        var first = c
        while first > start {
            let l = w[first - 1]
            let indent = l.prefix(while: { $0 == " " }).count
            guard abs(indent - cur.column) <= 1 || indent > cur.column + 1 else { break }
            first -= 1
        }
        for i in first...end {
            let l = w[i]
            if i == c { rows.append((i, cur.text, [])); continue }
            let indent = l.prefix(while: { $0 == " " }).count
            let text = trimmed(l)
            if abs(indent - cur.column) <= 1 {
                rows.append((i, text, []))
            } else if indent > cur.column + 1, !rows.isEmpty {
                rows[rows.count - 1].detail.append(text)
            } else if i > c {
                break
            }
        }
        guard (2...9).contains(rows.count), rows.allSatisfy({ $0.label.count <= 120 }),
              let at = rows.firstIndex(where: { $0.index == c }) else { return nil }
        // The dialog's text above the rows: back to a rule, a box's top edge, two blank lines, or 14 lines.
        var body: [String] = []
        var i = rows[0].index - 1
        var blanks = 0
        while i >= 0, i >= rows[0].index - 14 {
            let raw = w[i]
            let t = trimmed(raw)
            // A top edge, maybe with the dialog's title in it ("╭─ Adding a new directory ─╮").
            if let f = t.first, "╭┌─━═".contains(f) {
                let titled = t.trimmingCharacters(in: CharacterSet(charactersIn: "╭╮┌┐─━═ "))
                if !titled.isEmpty { body.insert(titled, at: 0) }
                break
            }
            if isRule(raw) { break }
            if t.isEmpty {
                blanks += 1
                if blanks >= 2, !body.isEmpty { break }
            } else {
                blanks = 0
                body.insert(t, at: 0)
            }
            i -= 1
        }
        var title = body.first ?? "Choose an option"
        if title.hasSuffix(":") { title.removeLast() }
        let rest = Array(body.dropFirst().prefix(6))
        let options = rows.enumerated().map { k, r in
            ScreenPrompt.Option(label: r.label, detail: r.detail.isEmpty ? nil : r.detail.joined(separator: " "),
                                keys: arrows(from: at, to: k) + ["\r"])
        }
        return ScreenPrompt(kind: .question, title: title, detail: rest.isEmpty ? nil : rest.joined(separator: "\n"),
                            options: options)
    }

    /// Claude's own folder trust question ("Yes, I trust this folder"), which StatusTrust.swift answers
    /// with its own card and keys.
    static func isWorkspaceTrust(_ p: ScreenPrompt?) -> Bool {
        p?.options.contains { $0.label.contains("I trust this folder") } == true
    }

    // MARK: Claude Code

    /// Claude's permission dialog ends with a key hint ("Esc to cancel · Tab to amend") right under
    /// its options. A numbered list in the agent's text or an echoed message has none.
    static let claudeMenuHint = #"esc to (cancel|go back|exit)|enter to (select|confirm)"#

    static func claudeNumbered(_ w: [String]) -> ScreenPrompt? {
        guard let rows = menu(w, claude: true), let last = rows.last else { return nil }
        let below = w[(last.index + 1)..<min(w.count, last.index + 4)].joined(separator: " ")
        guard below.range(of: claudeMenuHint, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return numbered(w, permissionCue: claudeCue, claude: true)
    }

    /// AskUserQuestion: an optional tab bar (`☐ Color  ☒ Sizes  ✔ Submit`), the question, then
    /// numbered options with "Type something." and "Chat about this" at the end.
    static func claudeQuestion(_ w: [String]) -> ScreenPrompt? {
        guard let rows = menu(w, claude: true), let typeRow = rows.first(where: { $0.text.hasPrefix("Type something") || $0.text.contains("] Type something") })
              ?? rows.first(where: { $0.text.contains("Type something") }) else { return nil }
        let choices = rows.filter { $0.number < typeRow.number }
        guard !choices.isEmpty else { return nil }
        let multi = choices.allSatisfy { $0.text.hasPrefix("[") }
        // The question: text lines above the first option, below the tab bar.
        var qLines: [String] = []
        var i = choices[0].index - 1
        var steps: Int?
        while i >= 0 {
            let t = trimmed(w[i])
            if t.isEmpty || isRule(t) {
                if !qLines.isEmpty {
                    // 2.1.337 leaves a blank line between the tab bar and the question.
                    if t.isEmpty, i > 0, let tabs = claudeTabs(trimmed(w[i - 1])) { steps = tabs }
                    break
                }
                i -= 1; continue
            }
            if t.contains("☐") || t.contains("☒") || t.contains("✔ Submit") {
                steps = claudeTabs(t)
                break
            }
            qLines.insert(t, at: 0)
            i -= 1
        }
        guard !qLines.isEmpty else { return nil }
        var options: [ScreenPrompt.Option] = []
        for (k, r) in choices.enumerated() {
            var label = r.text
            var checked: Bool?
            if multi, let close = label.firstIndex(of: "]") {
                checked = label[label.index(after: label.startIndex)..<close].contains(where: { $0 != " " })
                label = trimmed(String(label[label.index(after: close)...]))
            }
            let next = k + 1 < choices.count ? choices[k + 1].index : typeRow.index
            let d = continuation(w, after: r, before: next)
            options.append(.init(label: label, detail: d == label ? nil : d, keys: ["\(r.number)"],
                                 isPrimary: !multi && r.number == 1, checked: checked))
        }
        let cursor = rows.first(where: \.cursor)?.number ?? 1
        let n = choices.count
        if multi {
            options.append(.init(label: steps.map { _ in "Next" } ?? "Submit", keys: ["\t"], isPrimary: true, isDone: true))
            return ScreenPrompt(kind: .question, title: qLines.joined(separator: " "), options: options, multiSelect: true,
                                textBefore: arrows(from: cursor, to: n + 1), textAfter: ["\t", "\r"], steps: steps)
        }
        return ScreenPrompt(kind: .question, title: qLines.joined(separator: " "), options: options,
                            textBefore: ["\(n + 1)"], textAfter: ["\r"], steps: steps)
    }

    /// The question tabs in a tab bar line (`←  ☐ Color  ☒ Sizes  ✔ Submit  →`), when there are several.
    static func claudeTabs(_ t: String) -> Int? {
        guard t.contains("☐") || t.contains("☒") || t.contains("✔ Submit") else { return nil }
        let tabs = t.components(separatedBy: .whitespaces).filter { $0 == "☐" || $0 == "☒" }.count
        return tabs > 1 ? tabs : nil
    }

    /// The review screen after the last question: "Ready to submit your answers?" (to 2.1.326) or
    /// "Review your answers" (2.1.337, with no key hint under it), then 1 Submit, 2 Cancel. The keys
    /// move the cursor to the row and press Return, which every version takes.
    static func claudeReview(_ w: [String]) -> ScreenPrompt? {
        guard let head = w.lastIndex(where: {
            let t = trimmed($0)
            return t.hasPrefix("Ready to submit your answers") || t == "Review your answers"
        }), let rows = menu(w, claude: true), rows[0].index > head, let at = rows.firstIndex(where: \.cursor) else { return nil }
        let answers = w[head...].map(trimmed).filter { $0.hasPrefix("→") || $0.hasPrefix("●") }
        return ScreenPrompt(kind: .question, title: "Submit your answers?",
                            detail: answers.isEmpty ? nil : answers.joined(separator: "\n"),
                            options: rows.enumerated().map { k, r in
                                .init(label: r.text, keys: arrows(from: at, to: k) + ["\r"], isPrimary: r.number == 1)
                            })
    }

    /// Plan approval (ExitPlanMode), 2.1.337:
    ///
    ///     Would you like to proceed?
    ///     ❯ 1. Yes, and use auto mode
    ///       2. Yes, manually approve edits
    ///       3. Tell Claude what to change
    ///          shift+tab to approve with this feedback
    ///     ctrl+g to edit in Vim · ~/.claude/plans/…
    ///
    /// No "Esc to cancel" hint, so `claudeNumbered` passes it by. The third row is a text field: the
    /// cursor goes there, the text is typed, Return sends it back as what to change.
    static func claudePlan(_ w: [String]) -> ScreenPrompt? {
        guard let rows = menu(w, claude: true), let at = rows.firstIndex(where: \.cursor),
              let head = titleAbove(w, rows[0].index), head.title.hasPrefix("Would you like to proceed"),
              cursorMenuAtBottom(w), rows.contains(where: { $0.text.hasPrefix("Yes") }) else { return nil }
        let textAt = rows.firstIndex { $0.text.hasPrefix("Tell Claude what to change") }
        var options: [ScreenPrompt.Option] = []
        for (k, r) in rows.enumerated() where k != textAt {
            options.append(.init(label: r.text, keys: arrows(from: at, to: k) + ["\r"], isPrimary: options.isEmpty))
        }
        // The plan itself, between "Here is Claude's plan:" and the question.
        var plan: [String] = []
        if let start = w[..<head.at].lastIndex(where: { trimmed($0).hasPrefix("Here is Claude's plan") }) {
            plan = w[(start + 1)..<head.at].map(trimmed).filter { !$0.isEmpty && !isRule($0) }
        }
        return ScreenPrompt(kind: .permission, title: "Approve the plan?",
                            detail: plan.isEmpty ? nil : plan.prefix(12).joined(separator: "\n"), options: options,
                            textBefore: textAt.map { arrows(from: at, to: $0) }, textAfter: ["\r"])
    }

    // MARK: Codex

    /// request_user_input: "Question 1/2 (2 unanswered)", the question, options with a description
    /// column, and "None of the above" that takes notes (Tab). A digit picks and moves on (and
    /// submits on the last question).
    static func codexQuestion(_ w: [String]) -> ScreenPrompt? {
        guard let qi = w.lastIndex(where: { trimmed($0).range(of: #"^Question \d+/\d+"#, options: .regularExpression) != nil }),
              let rows = menu(Array(w[qi...])) else { return nil }
        let head = trimmed(w[qi])
        let nums = head.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let shifted = rows.map { r -> Row in var r = r; r.index += qi; return r }
        let question = w[(qi + 1)..<shifted[0].index].map(trimmed).filter { !$0.isEmpty }.joined(separator: " ")
        guard !question.isEmpty else { return nil }
        var options: [ScreenPrompt.Option] = []
        var noneRow: Row?
        for r in shifted {
            let (label, detail) = splitColumns(r.text)
            if label.hasPrefix("None of the above") { noneRow = r; continue }
            options.append(.init(label: label, detail: detail, keys: ["\(r.number)"], isPrimary: r.number == 1))
        }
        let cursor = shifted.first(where: \.cursor)?.number ?? 1
        return ScreenPrompt(kind: .question, title: question, options: options,
                            textBefore: noneRow.map { arrows(from: cursor, to: $0.number) + ["\t"] }, textAfter: ["\r"],
                            step: nums.first, steps: nums.count > 1 ? nums[1] : nil)
    }

    // MARK: Antigravity

    /// The hint under an Antigravity dialog: "↑/↓ Navigate · enter Confirm" (cli 1.5.12, folder trust).
    /// The slash-command list ("· tab Complete") and /config ("Clear Search") are the person typing.
    static let agyHint = #"↑\s*/\s*↓\s+navigate\s*·\s*enter\s+(confirm|select)\b"#

    static func agyHintIndex(_ w: [String]) -> Int? {
        guard let i = w.lastIndex(where: { $0.range(of: agyHint, options: [.regularExpression, .caseInsensitive]) != nil }),
              i >= w.count - 6 else { return nil }
        let l = w[i].lowercased()
        if l.contains("tab complete") || l.contains("search") { return nil }
        return i
    }

    /// A choice list over Antigravity's hint, the cursor row marked "> " and the others indented two:
    ///
    ///     Do you trust the contents of this project?
    ///     Antigravity CLI requires permission to read, edit, and execute files here.
    ///     > Yes, I trust this folder
    ///       No, exit
    ///       ↑/↓ Navigate · enter Confirm
    ///
    /// Digits don't pick here (a "1" or "2" landed on "No, exit", Nov 19), so keys are arrows, then Return.
    static func agySelect(_ w: [String]) -> ScreenPrompt? {
        guard let hint = agyHintIndex(w) else { return nil }
        var end = hint - 1
        while end >= 0, trimmed(w[end]).isEmpty, end >= hint - 3 { end -= 1 }
        guard end >= 0 else { return nil }
        func choice(_ line: String) -> (cursor: Bool, text: String)? {
            if line.hasPrefix("> ") { let t = trimmed(String(line.dropFirst(2))); return t.isEmpty ? nil : (true, t) }
            if line.hasPrefix("  "), let c = line.dropFirst(2).first, c != " " { return (false, trimmed(line)) }
            return nil
        }
        var start = end
        while start > 0, start > end - 9, choice(w[start - 1]) != nil { start -= 1 }
        let rows = (start...end).compactMap { choice(w[$0]) }
        guard rows.count == end - start + 1, (2...9).contains(rows.count),
              rows.filter(\.cursor).count == 1, let at = rows.firstIndex(where: \.cursor) else { return nil }
        // The dialog's text above: back to a rule or 14 lines.
        var body: [String] = []
        var i = start - 1
        while i >= 0, i >= start - 14, !isRule(w[i]) {
            let t = trimmed(w[i])
            if !t.isEmpty { body.insert(t, at: 0) }
            i -= 1
        }
        let qi = body.lastIndex(where: { $0.hasSuffix("?") })
        var title = qi.map { body[$0] } ?? body.last ?? "Choose an option"
        if title.hasSuffix(":") { title.removeLast() }
        let rest = body.enumerated().filter { $0.offset != (qi ?? body.count - 1) }.map(\.element).suffix(4)
        let asks = body.joined(separator: "\n").range(of: genericCue, options: [.regularExpression, .caseInsensitive]) != nil
        let options = rows.enumerated().map { k, r in
            ScreenPrompt.Option(label: r.text, keys: arrows(from: at, to: k) + ["\r"], isPrimary: k == 0)
        }
        return ScreenPrompt(kind: asks ? .permission : .question, title: title,
                            detail: rest.isEmpty ? nil : rest.joined(separator: "\n"), options: options)
    }

    /// AskQuestion: "Question 1/2: Pick a color", options, "Write-in...". Single choice takes a digit;
    /// multiple choice ticks with Space on the cursor row, then Enter submits (→ moves on).
    static func agyQuestion(_ w: [String]) -> ScreenPrompt? {
        guard let qi = w.lastIndex(where: { trimmed($0).range(of: #"^Question \d+/\d+:"#, options: .regularExpression) != nil }),
              let rows = menu(Array(w[qi...])) else { return nil }
        let head = trimmed(w[qi])
        let nums = head.split(separator: ":", maxSplits: 1)[0].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let question = head.split(separator: ":", maxSplits: 1).dropFirst().first.map { trimmed(String($0)) } ?? ""
        guard !question.isEmpty else { return nil }
        let hints = w[qi...].joined(separator: " ")
        let isLast = hints.contains("Submit All") || (nums.count > 1 && nums[0] == nums[1])
        let writeIn = rows.first { $0.text.hasPrefix("Write-in") }
        let choices = rows.filter { !$0.text.hasPrefix("Write-in") }
        let multi = choices.allSatisfy { $0.text.hasPrefix("[") }
        let cursor = rows.first(where: \.cursor)?.number ?? 1
        var options: [ScreenPrompt.Option] = []
        for r in choices {
            var label = r.text
            var checked: Bool?
            if multi, let close = label.firstIndex(of: "]") {
                checked = label[label.index(after: label.startIndex)..<close].contains(where: { $0 != " " })
                label = trimmed(String(label[label.index(after: close)...]))
            }
            options.append(.init(label: label, keys: multi ? arrows(from: cursor, to: r.number) + [" "] : ["\(r.number)"],
                                 isPrimary: !multi && r.number == 1, checked: checked))
        }
        if multi {
            options.append(.init(label: isLast ? "Submit" : "Next", keys: [isLast ? "\r" : "\u{1b}[C"], isPrimary: true, isDone: true))
        }
        return ScreenPrompt(kind: .question, title: question, options: options, multiSelect: multi,
                            textBefore: writeIn.map { multi ? arrows(from: cursor, to: $0.number) + ["\r"] : ["\($0.number)"] },
                            textAfter: ["\r"], step: nums.first, steps: nums.count > 1 ? nums[1] : nil)
    }
}
