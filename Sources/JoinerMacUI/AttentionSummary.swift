import Foundation
import JoinerProtocol

/// What an attention item asks, worked out for the card over the terminal: the tool, and either the
/// command it wants to run, the file it wants to change with a diff preview, or plain text.
///
/// A card from the harness's permission hook says exactly what it is about (`Attention.request`).
/// Older daemons and other sources word it several ways ("Allow Bash?" with the command as detail,
/// "Bash(npm test)", a command with "Bash" as detail, or a dialog read off the screen with the diff in
/// the detail). This is the one place that reads them.
struct AttentionSummary: Equatable {
    enum Body: Equatable {
        /// A shell command.
        case command(String)
        /// A file the agent wants to write, with the changed lines when known.
        case file(path: String, diff: [DiffLine])
        /// Anything else: the item's own words.
        case text(String)
    }

    struct DiffLine: Equatable {
        enum Kind: Equatable { case added, removed, context, hunk }
        var kind: Kind
        var text: String
    }

    /// "Bash", "Edit", "WebFetch"; nil when the item doesn't say.
    var tool: String?
    var body: Body
    /// Detail lines not used for the body (a question's context, a dialog's notes).
    var note: String?
    /// The subagent that asked ("Explore"), when it wasn't the main agent.
    var subagent: String?

    static let commandTools: Set<String> = ["Bash", "BashOutput", "Shell", "shell", "exec", "run_shell_command"]
    static let fileTools: Set<String> = ["Edit", "MultiEdit", "Write", "NotebookEdit", "apply_patch", "edit", "write"]
    /// The most diff lines the card shows; the terminal has the rest.
    static let diffLimit = 12

    init(tool: String?, body: Body, note: String? = nil, subagent: String? = nil) {
        self.tool = tool; self.body = body; self.note = note; self.subagent = subagent
    }

    init(_ a: Attention) {
        if let r = a.request, a.kind == .permission, !a.isTrustPrompt, let made = Self.from(r, title: a.title) {
            self = made
            return
        }
        let detail = a.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = detail.map { $0.components(separatedBy: "\n") } ?? []
        guard a.kind == .permission, !a.isTrustPrompt else {
            self.init(tool: nil, body: .text(a.title), note: detail.flatMap { $0.isEmpty ? nil : $0 })
            return
        }
        var tool: String?
        var subject: String?
        var rest = lines
        if let t = Self.allowTool(a.title) {
            // "Allow Bash?" with the command (or path) as the detail's first line.
            tool = t
            subject = rest.first
            rest = Array(rest.dropFirst())
        } else if let (t, arg) = Self.call(a.title) {
            // "Bash(npm test)"
            tool = t; subject = arg
        } else if lines.count == 1, let only = lines.first, Self.isToolName(only) {
            // A command, with only the tool's name as detail.
            tool = only; subject = a.title; rest = []
        } else if let t = Self.leadingTool(a.title) {
            // A dialog read off the screen: "Edit file Sources/App.swift", "Bash command".
            tool = t.tool
            subject = t.rest ?? rest.first
            if t.rest == nil { rest = Array(rest.dropFirst()) }
        }
        let note = rest.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tool, let subject = subject?.trimmingCharacters(in: .whitespaces), !subject.isEmpty else {
            self.init(tool: tool, body: .text(a.title), note: detail.flatMap { $0.isEmpty ? nil : $0 })
            return
        }
        if Self.fileTools.contains(tool) {
            let diff = Self.diff(rest)
            let others = rest.filter { Self.diffLine($0) == nil }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            self.init(tool: tool, body: .file(path: subject, diff: diff), note: others.isEmpty ? nil : others)
        } else if Self.commandTools.contains(tool) {
            self.init(tool: tool, body: .command(subject), note: note.isEmpty ? nil : note)
        } else {
            self.init(tool: tool, body: .text(subject), note: note.isEmpty ? nil : note)
        }
    }

    /// A hook card: its fields say what it is. Nil when they don't say enough (the wording is read instead).
    static func from(_ r: AttentionRequest, title: String) -> AttentionSummary? {
        let by = r.agentID == nil ? nil : (r.agentType ?? "a subagent")
        if let c = r.command, !c.isEmpty { return AttentionSummary(tool: r.tool, body: .command(c), subagent: by) }
        if let p = r.path, !p.isEmpty {
            return AttentionSummary(tool: r.tool, body: .file(path: p, diff: diff((r.diff ?? "").components(separatedBy: "\n"))),
                                    subagent: by)
        }
        if let u = r.url, !u.isEmpty { return AttentionSummary(tool: r.tool, body: .text(u), subagent: by) }
        guard let tool = r.tool else { return nil }
        return AttentionSummary(tool: tool, body: .text(title), subagent: by)
    }

    /// The tool in "Allow Bash?".
    static func allowTool(_ title: String) -> String? {
        guard title.hasPrefix("Allow "), title.hasSuffix("?") else { return nil }
        let name = String(title.dropFirst(6).dropLast())
        return isToolName(name) ? name : nil
    }

    /// "Tool(argument)", the way Claude Code writes a step.
    static func call(_ title: String) -> (String, String)? {
        guard title.hasSuffix(")"), let open = title.firstIndex(of: "(") else { return nil }
        let name = String(title[..<open])
        guard isToolName(name) else { return nil }
        return (name, String(title[title.index(after: open)..<title.index(before: title.endIndex)]))
    }

    /// A known tool name at the start of a dialog title, and what follows it ("file Sources/App.swift").
    static func leadingTool(_ title: String) -> (tool: String, rest: String?)? {
        let words = title.split(separator: " ", maxSplits: 1).map(String.init)
        guard let first = words.first, commandTools.contains(first) || fileTools.contains(first) else { return nil }
        var rest = words.count > 1 ? words[1] : ""
        for filler in ["command", "file", "to"] where rest == filler || rest.hasPrefix(filler + " ") {
            rest = String(rest.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
        }
        return (first, rest.isEmpty ? nil : rest)
    }

    static func isToolName(_ s: String) -> Bool {
        guard let first = s.first, first.isLetter, s.count <= 48 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ":" || $0 == "." }
    }

    /// The diff lines in `lines`, at most `diffLimit`, then a line saying how many more there are
    /// (counting the "… N more lines" a daemon puts after a preview it cut).
    static func diff(_ lines: [String]) -> [DiffLine] {
        let all = lines.compactMap(diffLine)
        let cut = lines.last.flatMap(moreCount) ?? 0
        let more = max(0, all.count - diffLimit) + cut
        return Array(all.prefix(diffLimit)) + (more > 0 ? [DiffLine(kind: .hunk, text: "\u{2026} \(more) more line\(more == 1 ? "" : "s")")] : [])
    }

    /// N in "… N more lines".
    static func moreCount(_ line: String) -> Int? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("\u{2026}") || t.hasPrefix("..."), t.hasSuffix("more lines") || t.hasSuffix("more line") else { return nil }
        return Int(t.filter(\.isNumber))
    }

    static func diffLine(_ line: String) -> DiffLine? {
        if line.hasPrefix("@@") { return DiffLine(kind: .hunk, text: line) }
        if line.hasPrefix("+++") || line.hasPrefix("---") { return nil }
        if line.hasPrefix("+") { return DiffLine(kind: .added, text: String(line.dropFirst())) }
        if line.hasPrefix("-") { return DiffLine(kind: .removed, text: String(line.dropFirst())) }
        if line.hasPrefix(" ") && line.count > 1 { return DiffLine(kind: .context, text: String(line.dropFirst())) }
        return nil
    }
}
