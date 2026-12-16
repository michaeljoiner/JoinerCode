import SwiftUI
import JoinerRemoteKit
import UIKit
import JoinerProtocol
import JoinerCore

// Tool steps in the phone's Readable view: runs of tool calls fold into one card, each step expands to
// its command, output, diff or plan, and thinking shows as a quiet "Thought" row.

/// How much of the work between messages the Readable view shows. Stored under its own key; until
/// it is set, the old "Show every step" switch (`readerDetailed`) decides.
enum ReadableVisibility: String, CaseIterable, Identifiable {
    /// Every step, thought and CLI note.
    case showAll
    /// The clean view: steps folded to one line between messages, thinking and CLI chatter left out.
    case hideSuccessful
    /// The conversation only: your messages, replies, failed steps, questions, plans to approve and errors.
    case zen

    static let key = "readerVisibility"
    static let legacyKey = "readerDetailed"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .showAll: "Show all"
        case .hideSuccessful: "Hide successful"
        case .zen: "Zen"
        }
    }

    var icon: String {
        switch self {
        case .showAll: "list.bullet.indent"
        case .hideSuccessful: "list.bullet"
        case .zen: "text.bubble"
        }
    }

    /// The saved choice, or what the old switch meant when nothing is saved yet.
    static var stored: ReadableVisibility { stored(in: .standard) }

    static func stored(in defaults: UserDefaults) -> ReadableVisibility {
        if let raw = defaults.string(forKey: key), let v = ReadableVisibility(rawValue: raw) { return v }
        return defaults.bool(forKey: legacyKey) ? .showAll : .hideSuccessful
    }
}

/// One entry of the conversation as laid out on screen. Built once per change of turns.
enum ReadableItem: Identifiable {
    case brief(ReadableTurn)
    case owner(ReadableTurn)
    case agent(ReadableTurn)
    case tools([ReadableTurn])
    case plan(ReadableTurn)
    /// A question the agent asked (AskUserQuestion), with its options and the answer.
    case question(ReadableTurn)
    /// A plan the agent proposed for approval (ExitPlanMode); `call.input` is its Markdown.
    case proposal(ReadableTurn)
    /// A line the CLI prints between messages (a command, a notice, how long a turn took).
    case event(ReadableTurn)
    /// A message from another agent, or one this agent sent to another.
    case peer(ReadableTurn)
    /// Thinking still being written (chat mode streams it). A live row of its own until it ends; then it
    /// folds in with the steps around it like any thought.
    case thinking(ReadableTurn)

    var id: String {
        switch self {
        case .brief(let t), .owner(let t), .agent(let t), .plan(let t), .question(let t), .proposal(let t), .event(let t), .peer(let t),
             .thinking(let t): t.id
        case .tools(let ts): "tools:" + (ts.first?.id ?? "")
        }
    }

    var isTools: Bool { if case .tools = self { true } else { false } }

    /// The turns this row shows, for find. A peer card split from one message ("<id>#peer1") finds its turn.
    var turnIDs: [String] {
        switch self {
        case .brief(let t), .owner(let t), .agent(let t), .plan(let t), .question(let t), .proposal(let t), .event(let t),
             .thinking(let t): [t.id]
        case .peer(let t): [t.id.range(of: "#peer").map { String(t.id[..<$0.lowerBound]) } ?? t.id]
        case .tools(let ts): ts.map(\.id)
        }
    }

    /// Plan tools under any harness's name: Claude Code's TodoWrite, OpenCode's todowrite, Codex's update_plan.
    static func isPlanTool(_ tool: String?) -> Bool { ReadableToolName.kind(tool) == .plan }

    /// Thinking arrives as a tool turn with this name and folds in with the steps around it.
    static let thinkingTool = "Thinking"

    /// Consecutive tool calls (and thinking) fold into one group; only the newest plan gets a card of its own.
    /// Hide successful leaves out thinking and the CLI's chatter, as the Mac does; Zen also leaves out the
    /// steps that worked, the plan card and every CLI line but warnings, errors and interrupts. Thinking
    /// still being written shows as a live row in every mode.
    static func build(_ rawTurns: [ReadableTurn], isSubagent: Bool, visibility: ReadableVisibility = .showAll) -> [ReadableItem] {
        // One Thought row per run of thinking blocks, however many the model sent.
        let turns = ReadableThinking.merged(rawTurns)
        var out: [ReadableItem] = []
        var run: [ReadableTurn] = []
        let lastPlan = turns.last { isPlanTool($0.tool) && $0.call?.todos?.isEmpty == false }?.id
        func flush() { if !run.isEmpty { out.append(.tools(run)); run = [] } }
        // Picture paths the owner's messages attached so far (`ReadableAttachments`).
        var owned = Set<String>()
        for t in turns {
            if t.kind == .tool, t.tool == thinkingTool, t.streaming == true {
                flush(); out.append(.thinking(t)); continue
            }
            if visibility != .showAll {
                if t.kind == .event, !cleanShows(t.event?.style ?? .info) { continue }
                if t.tool == thinkingTool { continue }
            }
            if visibility == .zen {
                if t.kind == .event, !zenShows(t.event?.style ?? .info) { continue }
                if t.kind == .tool, !t.failed, standalone(t) == nil, t.call?.peer == nil { continue }
            }
            switch t.kind {
            case .owner:
                flush()
                // Another agent's message or a subagent's report that reached the agent as user text:
                // a card, not the person's bubble.
                if !isSubagent, let messages = ReadablePeerText.parse(t.text) {
                    for (i, m) in messages.enumerated() where !m.body.isEmpty {
                        out.append(.peer(ReadableTurn(
                            id: messages.count == 1 ? t.id : t.id + "#peer\(i)", kind: .event, text: m.body, at: t.at,
                            event: ReadableEvent(style: .peer, peer: ReadablePeer(name: m.name, direction: .incoming,
                                                                                  digest: m.digest ? true : nil, agentID: m.agentID)))))
                    }
                } else {
                    if !isSubagent { owned.formUnion(ReadableAttachments.split(t.text).paths) }
                    out.append(isSubagent ? .brief(t) : .owner(t))
                }
            case .agent: flush(); out.append(.agent(t))
            case .event: flush(); out.append(t.event?.style == .peer ? .peer(t) : .event(t))
            case .tool:
                // Questions and proposed plans read as rows of their own, not as one more folded step.
                if let own = standalone(t) { flush(); out.append(own) }
                else if t.id == lastPlan, !t.failed { flush(); out.append(.plan(t)) }
                else if t.call?.peer != nil { flush(); out.append(.peer(t)) }
                // A step that read the owner's picture: the picture shows on their bubble, not here.
                else { run.append(ReadableAttachments.hidingOwnerImages(t, owned: owned)) }
            }
        }
        flush()
        return out
    }

    /// A step that reads as its own quiet row rather than folding into "used 1 tool": a question with
    /// its options (from daemons that send `call.questions`) or a proposed plan with its text. Older
    /// daemons send neither, and those steps fold in with the rest as before.
    static func standalone(_ t: ReadableTurn) -> ReadableItem? {
        switch ReadableToolName.kind(t.tool) {
        case .question where t.call?.questions?.isEmpty == false: .question(t)
        case .planProposal where t.call?.input?.isEmpty == false: .proposal(t)
        default: nil
        }
    }
}

extension ReadableItem {
    /// CLI lines the clean view keeps: what the owner ran, and what changed the conversation or went wrong.
    static func cleanShows(_ style: ReadableEvent.Style) -> Bool {
        switch style {
        case .command, .compact, .interrupt, .warning, .error, .peer: true
        case .duration, .model, .mode, .hook, .recap, .notification, .info, .notice: false
        }
    }

    /// CLI lines Zen keeps: only what went wrong, what stopped the turn, and messages between agents.
    static func zenShows(_ style: ReadableEvent.Style) -> Bool {
        switch style {
        case .warning, .error, .interrupt, .peer: true
        default: false
        }
    }
}

/// Thinking blocks as the Reader shows them: one row for a run of thought (the Mac does the same).
enum ReadableThinking {
    static func isThinking(_ t: ReadableTurn) -> Bool { t.kind == .tool && t.tool == ReadableItem.thinkingTool }

    /// Consecutive thinking turns folded into the first, which keeps its id so the row stays put as more
    /// thought arrives. It streams only while the newest block does; the thoughts are joined.
    static func merged(_ turns: [ReadableTurn]) -> [ReadableTurn] {
        guard turns.contains(where: isThinking) else { return turns }
        var out: [ReadableTurn] = []
        out.reserveCapacity(turns.count)
        for t in turns {
            guard isThinking(t), let last = out.last, isThinking(last) else { out.append(t); continue }
            out[out.count - 1] = fold(last, t)
        }
        return out
    }

    private static func fold(_ a: ReadableTurn, _ b: ReadableTurn) -> ReadableTurn {
        var m = a
        m.streaming = b.streaming
        m.failed = a.failed || b.failed
        m.text = label(a.text, b.text)
        let parts = [a.call?.output, b.call?.output].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parts.isEmpty { m.call = a.call ?? b.call } else {
            var call = a.call ?? b.call ?? ReadableToolCall()
            call.output = parts.joined(separator: "\n\n")
            if b.call?.truncated == true { call.truncated = true }
            m.call = call
        }
        return m
    }

    /// "Thought for 4s" when only one block says how long it took, else "Thought".
    private static func label(_ a: String, _ b: String) -> String {
        if a == b { return a }
        let timed = [a, b].filter { $0.hasPrefix("Thought for") }
        return timed.count == 1 ? timed[0] : "Thought"
    }
}

enum ReadableToolInfo {
    /// A tool's name as people read it: `mcp__claude-in-chrome__browser_batch` is "claude-in-chrome: browser_batch".
    static func displayName(_ tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        let parts = tool.dropFirst(5).components(separatedBy: "__")
        guard parts.count >= 2 else { return String(tool.dropFirst(5)) }
        return parts[0] + ": " + parts.dropFirst().joined(separator: "__")
    }

    /// What the working line says: the newest turn while it streams, else what the harness reported, else nil ("Working").
    static func workingActivity(_ turns: [ReadableTurn], session: String?) -> String? {
        if let t = turns.last, t.streaming == true {
            if ReadableThinking.isThinking(t) { return "Thinking" }
            if t.kind == .agent { return "Writing" }
            if let tool = t.tool, !tool.isEmpty { return "Running " + displayName(tool) }
        }
        let s = (session ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    static func icon(_ tool: String?) -> String {
        let t = tool ?? ""
        switch t {
        // OpenCode and Codex name their tools in lower case.
        case "Edit", "MultiEdit", "Write", "NotebookEdit", "edit", "write", "patch", "apply_patch": return "pencil"
        case "Read", "read": return "doc.text"
        case "Bash", "bash", "shell", "exec_command": return "terminal"
        case "Grep", "Glob", "grep", "glob", "list": return "magnifyingglass"
        case "WebFetch", "WebSearch", "webfetch", "websearch": return "globe"
        case "Task", "Agent", "task": return "arrow.triangle.branch"
        case "TodoWrite", "todowrite": return "checklist"
        case ReadableItem.thinkingTool: return "brain"
        default:
            if t.contains("screenshot") { return "camera.viewfinder" }
            if t.contains("sim_") || t.contains("device") { return "iphone" }
            if t.contains("browser") { return "safari" }
            return t.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }

    /// "2 edits, 1 command"
    static func summary(_ turns: some Sequence<ReadableTurn>) -> String {
        var counts: [(String, Int)] = []
        func bump(_ k: String) { if let i = counts.firstIndex(where: { $0.0 == k }) { counts[i].1 += 1 } else { counts.append((k, 1)) } }
        for t in turns {
            switch icon(t.tool) {
            case "pencil": bump("edit")
            case "terminal": bump("command")
            case "doc.text": bump("read")
            case "magnifyingglass", "globe": bump("search")
            case "brain": bump("thought")
            default: bump("tool call")
            }
        }
        return counts.map { "\($0.1) \($0.0)\($0.1 == 1 ? "" : ($0.0 == "search" ? "es" : "s"))" }.joined(separator: ", ")
    }

    /// One line for a folded run of steps, the way Claude Code labels it:
    /// "Read 3 files, ran 2 commands, edited 2 files +40 −3, called joiner 3 times".
    static func label(_ ts: [ReadableTurn]) -> String {
        var thought: Double = 0, thoughts = 0, reads = 0, searches = 0, commands = 0, fetches = 0, agents = 0, other = 0
        var plan = false
        var edited = Set<String>(), added = 0, removed = 0
        var servers: [(String, Int)] = []
        for t in ts {
            switch t.tool ?? "" {
            case ReadableItem.thinkingTool: thoughts += 1; thought += seconds(t.text)
            case "Read", "read": reads += 1
            case "Grep", "Glob", "grep", "glob", "list": searches += 1
            case "Bash", "bash", "shell", "exec_command": commands += 1
            case "WebFetch", "WebSearch", "webfetch", "websearch": fetches += 1
            case "Task", "Agent", "task": agents += 1
            case "TodoWrite", "todowrite": plan = true
            case "Edit", "MultiEdit", "Write", "NotebookEdit", "edit", "write", "patch", "apply_patch":
                edited.insert(t.call?.path ?? t.id)
                for h in t.call?.patch ?? [] {
                    added += h.lines.filter { $0.hasPrefix("+") }.count
                    removed += h.lines.filter { $0.hasPrefix("-") }.count
                }
            case let tool where tool.hasPrefix("mcp__"):
                let server = tool.split(separator: "_", omittingEmptySubsequences: true).dropFirst().first.map(String.init) ?? "a tool"
                if let i = servers.firstIndex(where: { $0.0 == server }) { servers[i].1 += 1 } else { servers.append((server, 1)) }
            default: other += 1
            }
        }
        func n(_ k: Int, _ one: String, _ many: String) -> String { "\(k) \(k == 1 ? one : many)" }
        var parts: [String] = []
        if thoughts > 0 { parts.append(thought >= 1 ? "thought for " + duration(thought) : "thought") }
        if reads > 0 { parts.append("read " + n(reads, "file", "files")) }
        if searches > 0 { parts.append("searched " + n(searches, "time", "times")) }
        if commands > 0 { parts.append("ran " + n(commands, "command", "commands")) }
        if !edited.isEmpty {
            parts.append("edited " + n(edited.count, "file", "files") + (added + removed > 0 ? " +\(added) \u{2212}\(removed)" : ""))
        }
        if fetches > 0 { parts.append("checked " + n(fetches, "web page", "web pages")) }
        if agents > 0 { parts.append("ran " + n(agents, "subagent", "subagents")) }
        for (server, k) in servers { parts.append("called \(server) " + (k == 1 ? "once" : "\(k) times")) }
        if plan { parts.append("updated the plan") }
        if other > 0 { parts.append("used " + n(other, "tool", "tools")) }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Seconds in "Thought for 1m 5s".
    private static func seconds(_ text: String) -> Double {
        var total = 0.0, number = ""
        for c in text {
            if c.isNumber { number.append(c); continue }
            if let v = Double(number) { total += c == "m" ? v * 60 : c == "h" ? v * 3600 : c == "s" ? v : 0 }
            number = ""
        }
        return total
    }

    private static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t < 60 ? "\(t)s" : "\(t / 60)m" + (t % 60 > 0 ? " \(t % 60)s" : "")
    }

    /// A step in one line: the agent's own description of a command, else the tool line.
    static func line(_ t: ReadableTurn) -> String { t.call?.summary ?? shortened(t.text) }

    /// A step's text with a leading MCP tool name shortened ("mcp__github__create_issue #4" reads "github: create_issue #4").
    static func shortened(_ text: String) -> String {
        guard text.hasPrefix("mcp__") else { return text }
        let name = text.prefix { !$0.isWhitespace }
        return displayName(String(name)) + text.dropFirst(name.count)
    }

    /// The first line with words in it, without Markdown emphasis ("**Checking the timer**").
    static func firstLine(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#")))
    }

    static func abbreviate(_ path: String) -> String {
        // Mac and Windows paths alike (`...\App\src\main.rs`).
        ComputerPath.abbreviate(path)
    }
}

// MARK: Group

/// A run of tool steps as one quiet card. Folded, it reads "4 steps: 2 edits, 1 command". In the clean
/// view it is a single dim line instead ("Read 2 files, ran 1 command") with the pictures the steps
/// returned under it, opening to the card on a tap.
struct ReadableToolGroup: View {
    let turns: [ReadableTurn]
    /// The newest group at the end of the conversation keeps its latest step visible while folded.
    let isLast: Bool
    var readable: ReadableModel
    var clean = false
    static let visible = 8

    /// The newest step, when it is still running.
    private var running: ReadableTurn? { turns.last.flatMap { $0.streaming == true ? $0 : nil } }

    var body: some View {
        if clean { cleanBody } else { cardBody }
    }

    @ViewBuilder
    private var cleanBody: some View {
        let key = "c:" + (turns.first?.id ?? "")
        let open = readable.isExpanded(key)
        let failures = turns.filter(\.failed).count
        let images = turns.flatMap { $0.images ?? [] }
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { readable.toggle(key) }
            } label: {
                HStack(spacing: 6) {
                    // A group whose newest step is still running turns instead of showing it is done.
                    if running != nil { SpinningRing(color: JC.accent, size: 12) }
                    Text(ReadableRowCache.toolLabel(turns)).font(.footnote).foregroundStyle(JC.text2)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    if let running { RunningElapsed(since: running.at).font(.caption).monospacedDigit().foregroundStyle(JC.text2) }
                    if failures > 0 { Text("\(failures) failed").font(.footnote).foregroundStyle(JC.red) }
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(JC.text2.opacity(0.7))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Folded")
            .accessibilityHint("Shows the steps")
            if open {
                cardBody
            } else if !images.isEmpty {
                // Screenshots and renders the steps returned stay in view while the steps are folded.
                ReadableImageStrip(sessionID: readable.sessionID, subagentID: readable.subagentID, images: images)
            }
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        if turns.count == 1, let only = turns.first {
            card { ReadableToolRow(turn: only, readable: readable) }
        } else {
            let key = "g:" + (turns.first?.id ?? "")
            let open = readable.isExpanded(key)
            let failures = turns.filter(\.failed).count
            card {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { readable.toggle(key) }
                    } label: {
                        HStack(spacing: 8) {
                            if running != nil {
                                SpinningRing(color: JC.accent, size: 12).frame(width: 14)
                            } else {
                                Image(systemName: "chevron.right").font(.caption2.weight(.bold)).frame(width: 14)
                                    .rotationEffect(.degrees(open ? 90 : 0))
                            }
                            Text("\(turns.count) steps").font(.footnote.weight(.semibold))
                            Text(ReadableToolInfo.summary(turns)).font(.footnote).lineLimit(1)
                            if failures > 0 { Text("\(failures) failed").font(.footnote).foregroundStyle(JC.red) }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(JC.text2)
                        .padding(.horizontal, 12).frame(minHeight: 40)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(open ? "Expanded" : "Folded")
                    .accessibilityHint("Shows the steps")
                    if open { steps(key: key) }
                    else if isLast, let latest = turns.last {
                        ReadableToolRow(turn: latest, readable: readable)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func steps(key: String) -> some View {
        let all = readable.isExpanded("ga:" + (turns.first?.id ?? ""))
        // Folding a single step saves nothing.
        let hidden = all || turns.count <= Self.visible + 1 ? 0 : turns.count - Self.visible
        if hidden > 0 {
            Button {
                withAnimation(.snappy(duration: 0.22)) { readable.toggle("ga:" + (turns.first?.id ?? "")) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.up").font(.caption2.weight(.bold))
                    Text("\(hidden) earlier steps").font(.footnote)
                    Text(ReadableToolInfo.summary(turns.prefix(hidden))).font(.footnote).lineLimit(1).opacity(0.7)
                }
                .foregroundStyle(JC.text2)
                .padding(.horizontal, 12).frame(minHeight: 34)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        ForEach(turns.suffix(turns.count - hidden)) { t in
            ReadableToolRow(turn: t, readable: readable)
        }
    }

    /// No box: the steps sit in the conversation like the Mac's, set off only by their quieter type.
    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Row

/// One tool step: a line that expands to the command, output, diff or plan behind it.
struct ReadableToolRow: View {
    let turn: ReadableTurn
    var readable: ReadableModel

    private var hasDetail: Bool {
        guard let c = turn.call else { return turn.detail != nil }
        return c.input != nil || c.output != nil || !(c.patch ?? []).isEmpty || c.path != nil || !(c.todos ?? []).isEmpty
            || c.subagentID != nil || turn.detail != nil
    }

    var body: some View {
        if turn.tool == ReadableItem.thinkingTool { ReadableThoughtRow(turn: turn, readable: readable) } else { step }
    }

    private var step: some View {
        let open = readable.isExpanded(turn.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetail else { return }
                withAnimation(.snappy(duration: 0.22)) { readable.toggle(turn.id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    if turn.streaming == true {
                        SpinningRing(color: JC.accent, size: 12).frame(width: 16)
                    } else {
                        Image(systemName: ReadableToolInfo.icon(turn.tool)).font(.caption).frame(width: 16)
                            .foregroundStyle(turn.failed ? JC.red : JC.text2)
                    }
                    // A command the agent described reads as that description; the command shows when expanded.
                    if let summary = turn.call?.summary, !summary.isEmpty {
                        Text(summary + (turn.failed ? ", failed" : ""))
                            .font(.footnote).lineLimit(2)
                            .foregroundStyle(turn.failed ? JC.red : JC.text.opacity(0.85))
                    } else {
                        Text(ReadableToolInfo.shortened(turn.text))
                            .font(.system(.footnote, design: .monospaced)).lineLimit(2)
                            .foregroundStyle(turn.failed ? JC.red : JC.text2)
                    }
                    if let p = turn.call?.patch, !p.isEmpty, !turn.text.contains(" +") { patchCounts(p) }
                    Spacer(minLength: 4)
                    // How long a running step has gone. The system draws the clock: nothing of ours ticks.
                    if turn.streaming == true {
                        RunningElapsed(since: turn.at).font(.caption).monospacedDigit().foregroundStyle(JC.text2)
                    }
                    if hasDetail {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .foregroundStyle(JC.text2.opacity(open ? 1 : 0.6))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .frame(minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(hasDetail ? (open ? "Hides the details" : "Shows the details") : "")
            if let images = turn.images, !images.isEmpty {
                ReadableImageStrip(sessionID: readable.sessionID, subagentID: readable.subagentID, images: images)
                    .padding(.horizontal, 12).padding(.bottom, 10).padding(.leading, 25)
            }
            if open { ReadableToolDetail(turn: turn, readable: readable).padding(.horizontal, 12).padding(.bottom, 12) }
        }
    }

    private func patchCounts(_ hunks: [ReadablePatchHunk]) -> some View {
        let add = hunks.reduce(0) { $0 + $1.lines.reduce(0) { $0 + ($1.hasPrefix("+") ? 1 : 0) } }
        let del = hunks.reduce(0) { $0 + $1.lines.reduce(0) { $0 + ($1.hasPrefix("-") ? 1 : 0) } }
        return HStack(spacing: 4) {
            Text("+\(add)").foregroundStyle(JC.green)
            Text("\u{2212}\(del)").foregroundStyle(JC.red)
        }
        .font(.system(.caption, design: .monospaced))
    }
}

/// Thinking still being written: the brain mark, a spinner and the newest lines, updating as it streams.
struct ReadableLiveThinkingRow: View {
    let turn: ReadableTurn
    @AppStorage(JC.readerSerifKey) private var serif = false
    /// How many of the newest lines show; the whole thought is there once it ends and folds in.
    static let lines = 3

    var body: some View {
        let text = Self.tail(turn.call?.output ?? "", lines: Self.lines)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Image(systemName: "brain").font(.caption).frame(width: 16).foregroundStyle(JC.text2)
                Text("Thinking").font(.footnote).foregroundStyle(JC.text.opacity(0.85))
                SpinningRing(color: JC.text2, size: 11)
                Spacer(minLength: 0)
            }
            if !text.isEmpty {
                Text(text).font(JC.reading(.footnote, serif: serif)).italic().foregroundStyle(JC.text2)
                    .lineLimit(Self.lines).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 25)
                    .contentTransition(.identity)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Thinking")
    }

    /// The last `lines` non-empty lines of `text`, scanning back from the end only.
    static func tail(_ text: String, lines: Int) -> String {
        var kept: [Substring] = []
        var end = text.endIndex
        while kept.count < lines {
            let newline = text[..<end].lastIndex(of: "\n")
            let start = newline.map { text.index(after: $0) } ?? text.startIndex
            let line = text[start..<end]
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { kept.append(line) }
            guard let newline else { break }
            end = newline
        }
        return kept.reversed().joined(separator: "\n")
    }
}

/// The agent's thinking: one quiet line with its first words, expanding to the whole thought.
private struct ReadableThoughtRow: View {
    let turn: ReadableTurn
    var readable: ReadableModel
    @AppStorage(JC.readerSerifKey) private var serif = false

    var body: some View {
        let text = turn.call?.output ?? ""
        let open = readable.isExpanded(turn.id) && !text.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { readable.toggle(turn.id) }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "brain").font(.caption).frame(width: 16).foregroundStyle(JC.text2)
                    Text(turn.text.hasPrefix("Thought") ? turn.text : "Thought").font(.footnote).foregroundStyle(JC.text.opacity(0.85))
                    if !open {
                        Text(ReadableToolInfo.firstLine(text)).font(.footnote).italic().foregroundStyle(JC.text2)
                            .lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    if !text.isEmpty {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .foregroundStyle(JC.text2.opacity(open ? 1 : 0.6))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .padding(.horizontal, 12).frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(text.isEmpty)
            .accessibilityHint(open ? "Hides the thought" : "Shows the thought")
            if open {
                Text(ReadableMarkdown.inline(text.trimmingCharacters(in: .whitespacesAndNewlines)))
                    .font(JC.reading(.footnote, serif: serif)).foregroundStyle(JC.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 12).padding(.leading, 25)
            }
        }
    }
}

// MARK: Detail

private struct ReadableToolDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    let turn: ReadableTurn
    var readable: ReadableModel
    /// The whole output, fetched on opening when the page cut it short (`outputCut`).
    @State private var whole: String?
    @State private var failed = false

    var body: some View {
        let c = turn.call ?? ReadableToolCall()
        VStack(alignment: .leading, spacing: 10) {
            if let path = c.path {
                Label(ReadableToolInfo.abbreviate(path), systemImage: "doc")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(JC.accent)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let input = c.input, !input.isEmpty {
                ReadableMonoBox(text: input, prompt: isShell ? "$" : nil, limit: 10)
            }
            if let patch = c.patch, !patch.isEmpty { ReadableDiff(hunks: patch) }
            if let todos = c.todos, !todos.isEmpty { ReadablePlanCard(todos: todos, compact: true) }
            if let out = whole ?? c.output ?? turn.detail, !out.isEmpty {
                ReadableMonoBox(text: out, prompt: nil, limit: 14, tint: turn.failed ? JC.red : nil)
                if whole == nil, c.outputCut == true {
                    HStack(spacing: 6) {
                        if !failed { ProgressView().controlSize(.mini) }
                        Text(failed ? "Couldn't load the rest of the output." : "Loading the rest of the output…")
                            .font(.caption).foregroundStyle(JC.text2)
                    }
                } else if c.truncated == true {
                    Text("Cut short here. The terminal has the full output.").font(.caption).foregroundStyle(JC.text2)
                }
            }
            if let sub = c.subagentID,
               computer?.store.subagents[readable.sessionID]?.contains(where: { $0.id == sub }) == true {
                NavigationLink {
                    SubagentReaderView(sessionID: readable.sessionID, subagentID: sub)
                } label: {
                    Label("Open this subagent's conversation", systemImage: "arrow.triangle.branch")
                        .font(.footnote.weight(.medium)).foregroundStyle(JC.accent)
                }
            }
        }
        .padding(.leading, 25)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A step still running sends a newer cut: fetch again.
        .task(id: turn.call?.output) { whole = nil; await loadWhole() }
    }

    private func loadWhole() async {
        guard turn.call?.outputCut == true, let store = computer?.store else { return }
        failed = false
        let call = await ReadableModel.fullOutput(turnID: turn.id, sessionID: readable.sessionID, store: store)
        guard !Task.isCancelled else { return }
        if let out = call?.output { whole = out } else { failed = true }
    }

    private var isShell: Bool { ReadableToolInfo.icon(turn.tool) == "terminal" }
}

/// Monospaced text in a dark box. Wraps lines, cuts past `limit` lines with "Show more", and copies on a tap of the icon.
private struct ReadableMonoBox: View {
    let text: String
    var prompt: String?
    var limit: Int
    var tint: Color?
    @State private var all = false
    /// Even "Show more" stops here; the terminal has the rest.
    private static let hardLimit = 400

    var body: some View {
        let cap = all ? Self.hardLimit : limit
        let pieces = text.split(separator: "\n", maxSplits: cap, omittingEmptySubsequences: false)
        let more = pieces.count > cap
        let shown = more ? pieces.prefix(cap).joined(separator: "\n") : text
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let prompt { Text(prompt).font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text2) }
                Text(ReadableLoopNotice.styled(shown, base: tint ?? JC.text))
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if more || all && text.split(separator: "\n", maxSplits: limit, omittingEmptySubsequences: false).count > limit {
                Button(all ? "Show less" : "Show more") { withAnimation(.snappy(duration: 0.2)) { all.toggle() } }
                    .font(.footnote.weight(.semibold)).foregroundStyle(JC.accent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button { UIPasteboard.general.string = text } label: {
                Image(systemName: "doc.on.doc").font(.caption2).foregroundStyle(JC.text2)
                    .frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .accessibilityLabel("Copy")
        }
    }
}

/// The warning joinerd adds to a tool's output when an agent keeps repeating the same failing call
/// (`DoomLoopDetector`). Its lines show in amber and bold so a stuck agent stands out.
enum ReadableLoopNotice {
    static let prefix = "[JoinerCode loop detector]"

    static func styled(_ text: String, base: Color) -> AttributedString {
        var out = AttributedString(text)
        out.foregroundColor = base
        guard text.contains(prefix) else { return out }
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[lineStart..<lineEnd]
            if line.trimmingCharacters(in: .whitespaces).hasPrefix(prefix),
               let lo = AttributedString.Index(lineStart, within: out),
               let hi = AttributedString.Index(lineEnd, within: out) {
                out[lo..<hi].foregroundColor = JC.amber
                out[lo..<hi].inlinePresentationIntent = .stronglyEmphasized
            }
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        return out
    }
}

/// An edit's hunks with line numbers, like a code review. Codex patches have no start lines and show without numbers.
/// `collapsed` is how many rows show before "Show more" (fewer on an approval card).
struct ReadableDiff: View {
    let hunks: [ReadablePatchHunk]
    var collapsed = 40
    @State private var all = false
    private static let hardLimit = 600

    private struct Row: Identifiable {
        var id: Int
        var header: String?
        var number: Int?
        var mark: Character
        var text: String
    }

    private func rows(limit: Int) -> (rows: [Row], more: Bool) {
        var out: [Row] = []
        var more = false
        var n = 0
        outer: for (h, hunk) in hunks.enumerated() {
            if h > 0 || hunk.oldStart > 1 {
                out.append(Row(id: n, header: hunk.newStart > 0 ? "@@ line \(hunk.newStart) @@" : "@@", number: nil, mark: " ", text: ""))
                n += 1
            }
            let known = hunk.oldStart > 0 || hunk.newStart > 0
            var o = max(1, hunk.oldStart), nw = max(1, hunk.newStart)
            for raw in hunk.lines {
                if out.count >= limit { more = true; break outer }
                let mark = raw.first ?? " "
                let text = String(raw.dropFirst())
                var number: Int?
                switch mark {
                case "+": number = known ? nw : nil; nw += 1
                case "-": number = known ? o : nil; o += 1
                default: number = known ? nw : nil; o += 1; nw += 1
                }
                out.append(Row(id: n, header: nil, number: number, mark: mark == "+" || mark == "-" ? mark : " ", text: text))
                n += 1
            }
        }
        return (out, more)
    }

    var body: some View {
        let (shown, more) = rows(limit: all ? Self.hardLimit : collapsed)
        let numbered = shown.contains { $0.number != nil }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { r in
                if let header = r.header {
                    Text(header).font(.system(.caption2, design: .monospaced)).foregroundStyle(JC.accent.opacity(0.7))
                        .padding(.horizontal, 8).frame(height: 20)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        if numbered {
                            Text(r.number.map(String.init) ?? "").frame(width: 30, alignment: .trailing)
                                .foregroundStyle(JC.text2.opacity(0.7))
                        }
                        Text(String(r.mark)).frame(width: 16)
                        Text(r.text.isEmpty ? " " : r.text).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(r.mark == "+" ? JC.green : r.mark == "-" ? JC.red : JC.text.opacity(0.7))
                    .padding(.vertical, 1).padding(.trailing, 6)
                    .background(r.mark == "+" ? JC.green.opacity(0.12) : r.mark == "-" ? JC.red.opacity(0.12) : .clear)
                }
            }
            if more || all && Self.total(hunks) > collapsed {
                Button(all ? "Show less" : "Show more") { withAnimation(.snappy(duration: 0.2)) { all.toggle() } }
                    .font(.footnote.weight(.semibold)).foregroundStyle(JC.accent)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private static func total(_ hunks: [ReadablePatchHunk]) -> Int { hunks.reduce(0) { $0 + $1.lines.count } }
}

// MARK: Plan

/// The agent's plan (TodoWrite) as a checklist with progress.
struct ReadablePlanCard: View {
    let todos: [ReadableTodo]
    var compact = false

    var body: some View {
        let done = todos.filter { $0.status == .completed }.count
        let active = todos.filter { $0.status == .inProgress }.count
        VStack(alignment: .leading, spacing: 8) {
            if !compact {
                HStack {
                    Label("Plan", systemImage: "checklist").font(.footnote.weight(.semibold)).foregroundStyle(JC.text)
                    Spacer()
                    Text(active > 0 ? "\(done) of \(todos.count) done, \(active) in progress" : "\(done) of \(todos.count) done")
                        .font(.caption).foregroundStyle(JC.text2).monospacedDigit()
                }
                ProgressView(value: Double(done), total: Double(max(1, todos.count))).tint(JC.green)
                    .accessibilityLabel("Plan progress")
            }
            ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: t.status == .completed ? "checkmark.circle.fill" : t.status == .inProgress ? "circle.dotted.circle" : "circle")
                        .font(.footnote)
                        .foregroundStyle(t.status == .completed ? JC.green : t.status == .inProgress ? JC.accent : JC.text2)
                    Text(t.text).font(.subheadline.weight(t.status == .inProgress ? .semibold : .regular))
                        .foregroundStyle(t.status == .completed ? JC.text2 : JC.text)
                        .strikethrough(t.status == .completed, color: JC.text2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(t.status == .completed ? "Done" : t.status == .inProgress ? "In progress" : "To do")
            }
        }
        .padding(compact ? 0 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(compact ? nil : RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
    }
}

/// A CLI line between messages: a command with its output, a notice, a compaction, a turn's duration.
struct ReadableEventRow: View {
    let turn: ReadableTurn
    @State private var open = false

    var body: some View {
        let style = turn.event?.style ?? .info
        let detail = turn.event?.body
        let lines = detail.map { $0.split(separator: "\n", omittingEmptySubsequences: false).count } ?? 0
        // Short command output is always shown, the way the CLI prints it under the command.
        let inline = style == .command && lines <= 6
        let foldable = detail != nil && !inline
        VStack(alignment: .leading, spacing: 6) {
            Button { if foldable { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: Self.icon(style)).font(.caption).frame(width: 16)
                    Text(turn.text)
                        .font(style == .command ? .footnote.monospaced() : .footnote)
                        .multilineTextAlignment(.leading)
                    if foldable {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(style == .error ? Color.red : style == .warning ? Color.orange : Color.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!foldable)
            if open || inline, let detail {
                Group {
                    if [.compact, .notification, .recap, .info, .notice].contains(style) {
                        Text(ReadableMarkdown.inline(detail)).font(.footnote)
                    } else {
                        Text(detail).font(.caption.monospaced())
                    }
                }
                .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                    .padding(.leading, 24)
            }
        }
    }

    static func icon(_ style: ReadableEvent.Style) -> String {
        switch style {
        case .command: "chevron.right.square"
        case .duration: "clock"
        case .model: "cpu"
        case .mode: "shield.lefthalf.filled"
        case .compact: "arrow.down.right.and.arrow.up.left"
        case .hook: "link"
        case .recap: "text.bubble"
        case .notification: "bell"
        case .interrupt: "stop.circle"
        case .info, .notice: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .peer: "bubble.left.and.bubble.right"
        }
    }
}

// MARK: Questions and proposed plans

/// A question the agent asked: each question with its options, the picked ones ticked, and the
/// owner's own words when they answered outside the options.
struct ReadableQuestionRow: View {
    let turn: ReadableTurn

    var body: some View {
        let questions = turn.call?.questions ?? []
        VStack(alignment: .leading, spacing: 10) {
            Label(turn.failed ? "Asked you, not answered" : "Asked you", systemImage: "questionmark.bubble")
                .font(.footnote.weight(.semibold)).foregroundStyle(JC.text2)
            ForEach(Array(questions.enumerated()), id: \.offset) { _, q in
                VStack(alignment: .leading, spacing: 6) {
                    Text(q.question).font(.subheadline).foregroundStyle(JC.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(Array(q.options.enumerated()), id: \.offset) { _, o in
                        let picked = q.picked(o)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                .font(.caption).foregroundStyle(picked ? JC.green : JC.text2.opacity(0.6))
                            Text(o.label).font(.footnote.weight(picked ? .semibold : .regular))
                                .foregroundStyle(picked ? JC.text : JC.text2)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(picked ? "Chosen" : "")
                    }
                    if let a = q.answer, !q.options.contains(where: { q.picked($0) }) {
                        Text("You answered: " + a).font(.footnote).foregroundStyle(JC.text)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
    }
}

/// A plan the agent proposed: its Markdown, folded past a dozen lines, and whether it was turned down.
struct ReadableProposalRow: View {
    let turn: ReadableTurn
    var readable: ReadableModel
    static let collapsedLines = 12

    var body: some View {
        let text = turn.call?.input ?? ""
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let long = lines.count > Self.collapsedLines
        let open = readable.isExpanded(turn.id)
        let shown = long && !open ? lines.prefix(Self.collapsedLines).joined(separator: "\n") : text
        VStack(alignment: .leading, spacing: 10) {
            Label(turn.failed ? "Proposed a plan, not approved" : "Proposed a plan", systemImage: "list.bullet.clipboard")
                .font(.footnote.weight(.semibold)).foregroundStyle(JC.text2)
            ForEach(Array(ReadableMarkdown.blocks(shown, cacheKey: turn.id + (long && !open ? "#c" : "")).enumerated()), id: \.offset) { _, b in
                switch b {
                case .text(let a):
                    Text(a).font(.subheadline).foregroundStyle(JC.text).frame(maxWidth: .infinity, alignment: .leading)
                case .code(let c):
                    Text(c).font(.system(.caption, design: .monospaced)).foregroundStyle(JC.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if long {
                Button(open ? "Show less" : "Show more") { withAnimation(.snappy(duration: 0.2)) { readable.toggle(turn.id) } }
                    .font(.footnote.weight(.semibold)).foregroundStyle(JC.accent)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
    }
}
