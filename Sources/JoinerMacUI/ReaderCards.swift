import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore

// Rich rows of the Reader (`ReaderTableView` hosts them in table cells) and the interactive cards
// that sit under the feed: plan, question and approval. Everything here is driven by the data a row
// or an `Attention` carries (`driverCapabilities`, `responseMode`, `planMarkdown`), never by which
// harness runs the session.

/// What the table remembers about rows between cell reuses: which rows are open, fetched output, how
/// much of a diff is shown. Lives with the table, not in the cells, so scrolling never loses it.
@MainActor
final class ReaderRowState {
    var expanded: Set<String> = []
    var outputs: [String: String] = [:]
    var loadingOutput: Set<String> = []
    var diffLimit: [String: Int] = [:]
    private var diffs: [String: (limit: Int, rendered: NSAttributedString, omitted: Int)] = [:]

    static let diffStep = 400

    func isOpen(_ id: String) -> Bool { expanded.contains(id) }

    func toggle(_ id: String) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
    }

    /// The diff of `patch` capped at this row's limit. Built once per (row, limit, theme); a click on
    /// "Show more" raises the limit.
    func diff(id: String, patch: String, dark: Bool) -> (rendered: NSAttributedString, omitted: Int) {
        let limit = diffLimit[id] ?? Self.diffStep
        let scale = UIScale.shared.factor
        let key = id + (dark ? "d" : "l") + "@\(scale)"
        if let hit = diffs[key], hit.limit == limit { return (hit.rendered, hit.omitted) }
        let r = ReaderRenderer.renderDiffNow(patch, dark: dark, maxLines: limit, scale: scale)
        diffs[key] = (limit, r.rendered.attributed, r.omittedLines)
        return (r.rendered.attributed, r.omittedLines)
    }

    func prune(keeping ids: Set<String>) {
        if expanded.isEmpty && outputs.isEmpty && diffLimit.isEmpty { return }
        expanded = expanded.filter { ids.contains($0) || $0.contains("/") }
    }
}

/// What the cards in a Reader can do. One per Reader (works for live sessions, subagents, and past
/// conversations alike).
@MainActor
final class ReaderActions {
    let model: AppModel
    let feed: TranscriptFeed
    let sessionID: SessionID?
    let state = ReaderRowState()
    var dark = true
    /// Paths of pictures the owner attached in this feed, so Read steps don't duplicate them.
    var ownedImages: Set<String> = []
    /// Set by the table: a row changed size (opened, loaded more).
    var rowChanged: (String) -> Void = { _ in }

    init(model: AppModel, feed: TranscriptFeed, sessionID: SessionID? = nil) {
        self.model = model
        self.feed = feed
        if let sessionID {
            self.sessionID = sessionID
        } else {
            switch feed.source {
            case .session(let id), .subagent(let id, _): self.sessionID = id
            case .transcript: self.sessionID = nil
            }
        }
    }

    private var subagentID: String? {
        if case .subagent(_, let a) = feed.source { a } else { nil }
    }

    private var transcriptFeedSessionID: SessionID? {
        if let sessionID { return sessionID }
        if case .transcript(_, let tid) = feed.source { return "transcript:" + tid }
        return nil
    }

    /// Working directory for resolving relative Markdown image paths (`![alt](shots/a.png)`).
    var baseDirectory: String? {
        switch feed.source {
        case .session(let sid), .subagent(let sid, _):
            if let s = model.store.session(sid) { return s.worktree?.path ?? s.cwd }
            return nil
        case .transcript(let pid, _):
            return model.store.project(pid)?.rootPath
        }
    }

    func toggle(_ id: String, row: String) {
        state.toggle(id)
        rowChanged(row)
    }

    func showMore(_ id: String, row: String) {
        state.diffLimit[id, default: ReaderRowState.diffStep] += ReaderRowState.diffStep
        rowChanged(row)
    }

    func loadOutput(_ turn: ReadableTurn, row: String) {
        guard !state.loadingOutput.contains(turn.id), state.outputs[turn.id] == nil else { return }
        state.loadingOutput.insert(turn.id)
        rowChanged(row)
        Task {
            let text = await feed.fullOutput(turnID: turn.id, store: model.store)
            state.loadingOutput.remove(turn.id)
            state.outputs[turn.id] = text ?? turn.call?.output ?? ""
            rowChanged(row)
        }
    }

    func imageKey(_ image: ReadableImage) -> String { "\(transcriptFeedSessionID ?? "")|\(subagentID ?? "")|\(image.id)" }

    func loadImage(_ image: ReadableImage) async -> NSImage? {
        guard let sid = transcriptFeedSessionID else { return nil }
        let store = model.store, sub = subagentID
        return await ReaderImageCache.shared.image(key: imageKey(image)) {
            let reply = try? await store.request(.readableImage(sessionID: sid, subagentID: sub, imageID: image.id),
                                                 as: ReadableImageData.self, timeout: .seconds(20))
            return reply?.data
        }
    }

    /// Opens the window's lightbox on the turn's wire pictures.
    func openImage(_ image: ReadableImage, in turn: ReadableTurn) {
        guard let sid = transcriptFeedSessionID else { return }
        let list = (turn.images ?? []).map {
            AgentImage(source: turn.kind == .owner ? .owner : .agent, content: .transcript($0), at: turn.at, turnID: turn.id)
        }
        guard let state = ImageViewerState(session: sid, images: list, selected: "t:" + image.id) else { return }
        withAnimation(.easeOut(duration: 0.15)) { AgentImageCenter.shared.viewer = state }
    }

    /// Opens a single local file image (Markdown image or read image file) in the lightbox.
    func openLocalImage(_ path: String, in turn: ReadableTurn) {
        let sid = transcriptFeedSessionID ?? "local"
        let src: AgentImage.Source = turn.kind == .owner ? .owner : AgentImageList.source(tool: turn.tool)
        let img = AgentImage(source: src, content: .file(path), at: turn.at, turnID: turn.id)
        guard let state = ImageViewerState(session: sid, images: [img], selected: img.id) else { return }
        withAnimation(.easeOut(duration: 0.15)) { AgentImageCenter.shared.viewer = state }
    }

    /// Opens mixed local + wire images from an owner turn in the lightbox.
    func openOwnerImages(localPaths: [String], transcriptImages: [ReadableImage], selected id: String, turn: ReadableTurn) {
        let sid = transcriptFeedSessionID ?? "local"
        let list = localPaths.map { AgentImage(source: .owner, content: .file($0), at: turn.at, turnID: turn.id) }
            + transcriptImages.map { AgentImage(source: .owner, content: .transcript($0), at: turn.at, turnID: turn.id) }
        guard let state = ImageViewerState(session: sid, images: list, selected: id) else { return }
        withAnimation(.easeOut(duration: 0.15)) { AgentImageCenter.shared.viewer = state }
    }

    func openSubagent(_ id: String) {
        guard let sessionID else { return }
        withAnimation(.smooth(duration: 0.2)) { model.viewingSubagent[sessionID] = id }
    }
}

// MARK: Row kinds

/// Marker the daemon puts in a tool result when the loop detector steps in.
enum ReaderLoopMarker {
    static let text = "[JoinerCode loop detector]"
    static func isLoop(_ t: ReadableTurn) -> Bool {
        t.text.contains(text) || t.detail?.contains(text) == true || t.call?.output?.contains(text) == true
    }
}

/// A usage-limit line in the transcript. The reset time is the session's (`Session.usageLimit`).
enum ReaderUsageLimit {
    static func matches(_ t: ReadableTurn) -> Bool {
        guard t.kind == .event, let style = t.event?.style, style == .error || style == .warning || style == .notice else { return false }
        let s = t.text.lowercased()
        return s.contains("usage limit") || s.contains("rate limit") || s.contains("limit reached") || s.contains("hit your limit")
    }
}

/// A Task or Agent tool call that started a subagent.
enum ReaderSubagentRow {
    static func id(_ t: ReadableTurn) -> String? { t.kind == .tool ? t.call?.subagentID : nil }
}

// MARK: Tool steps

/// Semantic SF Symbol and compact diff stats for tool rows across all harnesses.
enum ReaderToolStyle {
    static func symbol(for tool: String?) -> String {
        let raw = (tool ?? "").lowercased()
        let bare = raw.components(separatedBy: "__").last.flatMap { $0.components(separatedBy: ".").last } ?? raw
        if bare.hasPrefix("sim_") || bare.hasPrefix("emu_") || bare.hasPrefix("phone_") { return "iphone" }
        if bare.hasPrefix("browser_") { return "globe" }
        switch bare {
        case "thinking", "think": return "sparkles"
        case "read", "read_file", "view", "view_image", "notebookread": return "doc.text"
        case "edit", "multiedit", "write", "apply_patch", "notebookedit", "write_file", "replace", "patch": return "pencil.line"
        case "bash", "shell", "exec", "execute", "run_shell_command", "bashoutput", "exec_command", "run_command": return "terminal"
        case "grep", "glob", "search", "find", "list", "ls", "codebase_search", "search_file_content": return "magnifyingglass"
        case "websearch", "web_search", "google_web_search", "webfetch", "web_fetch", "fetch": return "globe"
        case "todowrite", "todoread", "update_plan", "todo": return "checklist"
        case "task", "agent": return "person.2"
        default: return "wrench"
        }
    }

    /// Strips a leading verb from `text` when it repeats `tool` (e.g. "Ran grep..." under "Bash",
    /// "Searched foo" under "Grep", "Read a.swift" under "Read").
    static func cleanDescription(tool: String?, text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefixes: [String]
        switch (tool ?? "").lowercased() {
        case "bash", "shell", "exec", "execute", "run_shell_command", "exec_command":
            prefixes = ["Ran ", "Run "]
        case "grep", "glob", "search", "find", "codebase_search", "search_file_content":
            prefixes = ["Searched ", "Search ", "Found "]
        case "read", "read_file", "view":
            prefixes = ["Read "]
        case "edit", "write", "write_file", "apply_patch", "patch", "replace":
            prefixes = ["Edited ", "Wrote "]
        default:
            prefixes = []
        }
        for p in prefixes where trimmed.hasPrefix(p) {
            return String(trimmed.dropFirst(p.count))
        }
        return trimmed
    }

    /// Added and removed line counts across a tool call's unified diff hunks.
    static func diffStats(for hunks: [ReadablePatchHunk]?) -> (added: Int, removed: Int)? {
        guard let hunks, !hunks.isEmpty else { return nil }
        var added = 0, removed = 0
        for h in hunks {
            for line in h.lines {
                if line.hasPrefix("+") && !line.hasPrefix("+++") { added += 1 }
                else if line.hasPrefix("-") && !line.hasPrefix("---") { removed += 1 }
            }
        }
        return (added > 0 || removed > 0) ? (added, removed) : nil
    }
}

struct ReaderToolGroupCard: View {
    let rowID: String
    let turns: [ReadableTurn]
    let actions: ReaderActions
    @State private var hovering = false

    private var failedCount: Int { turns.count { $0.failed } }
    /// The step still running, if any: the group turns, not checks, until it ends.
    private var running: ReadableTurn? { turns.last { $0.streaming == true } }

    @ViewBuilder private var mark: some View {
        if running != nil {
            SpinningRing(color: QI.accent, size: JC.z(12)).frame(width: JC.z(14))
        } else {
            ReaderStepMark(failed: failedCount == turns.count && failedCount > 0)
        }
    }

    /// "Thought for 4s" for a single thinking block, else "Thought 2 times · Searched twice · Ran 1 command".
    private var label: String {
        if turns.count == 1, let only = turns.first, ReaderThinking.isThinking(only) {
            return ReaderThinking.title(only)
        }
        return ReaderToolSummary.line(turns)
    }

    var body: some View {
        let open = actions.state.isOpen(rowID)
        Group {
            if open {
                expandedCard
            } else {
                collapsedRow
            }
        }
        .padding(.vertical, JC.z(4))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var collapsedRow: some View {
        Button { actions.toggle(rowID, row: rowID) } label: {
            HStack(alignment: .center, spacing: JC.z(7)) {
                if turns.count == 1, let only = turns.first, ReaderThinking.isThinking(only) {
                    Image(systemName: "sparkles")
                        .font(JC.ui(QI.Typo.Size.code - 1))
                        .foregroundStyle(QI.textMuted.opacity(0.85))
                        .frame(width: JC.z(14))
                } else {
                    mark
                }
                Text(label)
                    .font(QI.Typo.secondary)
                    .foregroundStyle(hovering || running != nil ? QI.text : QI.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if failedCount > 0 && failedCount < turns.count {
                    Text("\(failedCount) failed")
                        .font(QI.Typo.chip)
                        .foregroundStyle(QI.errorText.opacity(0.95))
                        .padding(.horizontal, JC.z(6))
                        .frame(height: JC.z(18))
                        .background(Capsule().fill(QI.error.opacity(0.14)))
                }
                DisclosureChevron(open: false)
                Spacer(minLength: 0)
                if let r = running, !ReaderThinking.isThinking(r) {
                    ElapsedClock(since: r.at, size: QI.Typo.Size.chip, color: QI.textMuted)
                }
            }
            .padding(.horizontal, JC.z(8))
            .padding(.vertical, JC.z(5))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                .fill(hovering ? QI.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show \(turns.count) \(turns.count == 1 ? "step" : "steps")")
    }

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { actions.toggle(rowID, row: rowID) } label: {
                HStack(alignment: .center, spacing: JC.z(8)) {
                    mark
                    Text("\(turns.count) \(turns.count == 1 ? "step" : "steps")")
                        .font(JC.ui(QI.Typo.Size.secondary, weight: .semibold))
                        .foregroundStyle(QI.text)
                    Text(label)
                        .font(QI.Typo.secondary)
                        .foregroundStyle(QI.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if failedCount > 0 {
                        Text("\(failedCount) failed")
                            .font(QI.Typo.chip)
                            .foregroundStyle(QI.errorText)
                            .padding(.horizontal, JC.z(6))
                            .frame(height: JC.z(18))
                            .background(Capsule().fill(QI.error.opacity(0.14)))
                    }
                    Spacer(minLength: 8)
                    DisclosureChevron(open: true)
                }
                .padding(.horizontal, JC.z(12))
                .padding(.vertical, JC.z(8))
                .background(hovering ? QI.hover : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Collapse steps")

            Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(turns.enumerated()), id: \.element.id) { idx, t in
                    if idx > 0 {
                        Rectangle()
                            .fill(QI.separator.opacity(0.45))
                            .frame(height: QI.Metric.hairline)
                            .padding(.leading, JC.z(36))
                    }
                    ReaderToolStepCard(rowID: rowID, turn: t, actions: actions, nested: true)
                }
            }
        }
        .background(QI.panel)
        .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
            .strokeBorder(QI.separator, lineWidth: 1))
    }
}

/// One tool step. Closed it is one line: the tool's mark (a spinner while it runs), its name, what it
/// did, and while running how long it has run. A click opens the detail (input, diff, output). Nothing
/// opens a step but a click: a running step stays one line until you open it.
struct ReaderToolStepCard: View {
    let rowID: String
    let turn: ReadableTurn
    let actions: ReaderActions
    var nested = false
    @State private var hovering = false

    private var isThinking: Bool { ReaderThinking.isThinking(turn) }

    private var readsOwner: Bool {
        ReadableAttachments.readsOwnerImage(turn, owned: actions.ownedImages)
    }

    private var visibleWireImages: [ReadableImage] {
        guard !readsOwner else { return [] }
        return turn.images ?? []
    }

    /// A local image file read by a tool when the harness didn't embed wire base64 (e.g. ACP/OpenCode/Codex).
    private var localReadImagePath: String? {
        guard visibleWireImages.isEmpty, !readsOwner, !turn.failed, turn.streaming != true,
              let path = turn.call?.path, path.hasPrefix("/"),
              ReadableAttachments.isImage(path), AgentImageList.isRead(turn.tool),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    private var hasDetail: Bool {
        guard let c = turn.call else { return turn.detail?.isEmpty == false || !visibleWireImages.isEmpty }
        return c.input != nil || c.patch?.isEmpty == false || c.output != nil
            || c.questions?.isEmpty == false || c.todos?.isEmpty == false
            || !visibleWireImages.isEmpty || localReadImagePath != nil || turn.detail?.isEmpty == false
    }

    var body: some View {
        if ReaderLoopMarker.isLoop(turn) {
            ReaderLoopBanner(turn: turn)
                .padding(.vertical, 3)
        } else if let sub = ReaderSubagentRow.id(turn) {
            ReaderSubagentCard(turn: turn, subagentID: sub, actions: actions)
                .padding(.vertical, 3)
        } else if let todos = turn.call?.todos, !todos.isEmpty, !nested {
            ReaderTodoChecklistCard(title: turn.text.isEmpty ? "Plan" : turn.text, items: todos)
                .padding(.vertical, 4)
        } else {
            step
                .padding(.vertical, nested ? 0 : 3)
        }
    }

    private var step: some View {
        let open = actions.state.isOpen(turn.id)
        let stats = ReaderToolStyle.diffStats(for: turn.call?.patch)
        let summary = ReaderToolStyle.cleanDescription(tool: turn.tool, text: turn.text)
        return VStack(alignment: .leading, spacing: JC.z(6)) {
            Button { if hasDetail { actions.toggle(turn.id, row: rowID) } } label: {
                HStack(alignment: .center, spacing: JC.z(8)) {
                    if turn.streaming == true {
                        SpinningRing(color: QI.accent, size: JC.z(12)).frame(width: JC.z(16))
                    } else if turn.failed {
                        Image(systemName: "xmark.circle.fill")
                            .font(JC.ui(QI.Typo.Size.secondary))
                            .foregroundStyle(QI.error)
                            .frame(width: JC.z(16))
                    } else {
                        Image(systemName: ReaderToolStyle.symbol(for: turn.tool))
                            .font(JC.ui(QI.Typo.Size.secondary))
                            .foregroundStyle(isThinking ? QI.textMuted.opacity(0.9) : QI.textMuted)
                            .frame(width: JC.z(16))
                    }
                    if isThinking {
                        Text(ReaderThinking.title(turn))
                            .font(QI.Typo.row)
                            .foregroundStyle(hovering ? QI.text : QI.textMuted)
                            .lineLimit(1)
                    } else {
                        Text(turn.tool.map(ReaderWorkingLine.toolName) ?? "Step")
                            .font(JC.ui(QI.Typo.Size.row, weight: .medium))
                            .foregroundStyle(turn.failed ? QI.errorText : QI.text)
                            .fixedSize()
                        if !summary.isEmpty {
                            Text(summary)
                                .font(QI.Typo.code)
                                .foregroundStyle(turn.failed ? QI.errorText.opacity(0.85) : QI.textMuted)
                                .lineLimit(open && turn.streaming != true ? 3 : 1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer(minLength: JC.z(8))
                    if turn.streaming == true {
                        // How long it has run (or thought). A timer-style Text redraws itself; no timer of ours.
                        Text(timerInterval: turn.at...Date.distantFuture, countsDown: false)
                            .font(JC.mono(QI.Typo.Size.chip))
                            .monospacedDigit()
                            .foregroundStyle(QI.textMuted)
                            .fixedSize()
                    }
                    if let stats {
                        HStack(spacing: JC.z(4)) {
                            if stats.added > 0 {
                                Text("+\(stats.added)")
                                    .font(JC.mono(QI.Typo.Size.chip, weight: .medium))
                                    .foregroundStyle(QI.done)
                            }
                            if stats.removed > 0 {
                                Text("-\(stats.removed)")
                                    .font(JC.mono(QI.Typo.Size.chip, weight: .medium))
                                    .foregroundStyle(QI.error)
                            }
                        }
                        .fixedSize()
                    }
                    if turn.failed {
                        Text("Failed")
                            .font(QI.Typo.chip)
                            .foregroundStyle(QI.errorText)
                            .padding(.horizontal, JC.z(6))
                            .frame(height: JC.z(18))
                            .background(Capsule().fill(QI.error.opacity(0.14)))
                    }
                    if hasDetail { DisclosureChevron(open: open) }
                }
                .padding(.horizontal, nested ? JC.z(12) : JC.z(8))
                .padding(.vertical, nested ? JC.z(8) : JC.z(5))
                .background(
                    Group {
                        if nested {
                            hovering && hasDetail ? QI.hover : Color.clear
                        } else {
                            RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                                .fill(hovering && hasDetail ? QI.hover : Color.clear)
                        }
                    }
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            if !visibleWireImages.isEmpty, !open {
                ReaderImageStrip(turn: turn, images: visibleWireImages, actions: actions)
                    .padding(.leading, JC.z(36))
                    .padding(.bottom, nested ? JC.z(8) : 0)
            } else if let localPath = localReadImagePath, !open {
                ReaderLocalThumb(path: localPath) { actions.openLocalImage(localPath, in: turn) }
                    .padding(.leading, JC.z(36))
                    .padding(.bottom, nested ? JC.z(8) : 0)
            }
            if open {
                detail
                    .padding(.bottom, nested ? JC.z(10) : JC.z(4))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var detail: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            if isThinking, let thought = output, !thought.isEmpty {
                Text(verbatim: String(thought.prefix(8000)))
                    .font(QI.Typo.secondary)
                    .lineSpacing(JC.z(4.5))
                    .foregroundStyle(QI.textMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(JC.z(10))
                    .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
                    .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                        .strokeBorder(QI.separator.opacity(0.7), lineWidth: 1))
            } else {
                if let path = turn.call?.path, !path.isEmpty {
                    filePathChip(path)
                }
                if let todos = turn.call?.todos, !todos.isEmpty {
                    ReaderTodoChecklistCard(title: "Plan", items: todos)
                }
                if let questions = turn.call?.questions, !questions.isEmpty {
                    questionsBlock(questions)
                }
                if let input = turn.call?.input, !input.isEmpty {
                    ReaderCopyableCodeWell(label: "Input", text: String(input.prefix(4000)), failed: false)
                }
                if let patch = patchText {
                    let d = actions.state.diff(id: turn.id, patch: patch, dark: actions.dark)
                    ReaderCopyableDiffWell(
                        label: turn.call?.path.map { ($0 as NSString).lastPathComponent } ?? "Diff",
                        raw: patch,
                        rendered: d.rendered
                    )
                    if d.omitted > 0 {
                        Button("Show \(min(d.omitted, ReaderRowState.diffStep)) more of \(d.omitted) lines") {
                            actions.showMore(turn.id, row: rowID)
                        }
                        .buttonStyle(NeedCardButtonStyle(filled: false))
                    }
                }
                if let out = output, !out.isEmpty {
                    ReaderCopyableCodeWell(label: "Output", text: String(out.prefix(6000)), failed: turn.failed)
                }
                if turn.call?.outputCut == true || turn.call?.truncated == true, actions.state.outputs[turn.id] == nil {
                    Button(actions.state.loadingOutput.contains(turn.id) ? "Loading" : "Show full output") {
                        actions.loadOutput(turn, row: rowID)
                    }
                    .buttonStyle(NeedCardButtonStyle(filled: false))
                    .disabled(actions.state.loadingOutput.contains(turn.id))
                }
                if !visibleWireImages.isEmpty {
                    ReaderImageStrip(turn: turn, images: visibleWireImages, actions: actions)
                } else if let localPath = localReadImagePath {
                    ReaderLocalThumb(path: localPath) { actions.openLocalImage(localPath, in: turn) }
                }
            }
        }
        .padding(.leading, nested ? JC.z(36) : JC.z(24))
        .padding(.trailing, nested ? JC.z(12) : JC.z(4))
    }

    private func filePathChip(_ path: String) -> some View {
        let exists = FileManager.default.fileExists(atPath: path)
        return Button {
            if exists { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        } label: {
            HStack(spacing: JC.z(5)) {
                Image(systemName: "doc").font(JC.ui(JC.Size.footnote)).foregroundStyle(QI.textMuted)
                Text(abbreviatedPath(path))
                    .font(QI.Typo.code)
                    .foregroundStyle(exists ? QI.accent : QI.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, JC.z(8))
            .padding(.vertical, JC.z(3))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
            .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!exists)
        .help(exists ? "Reveal \(path) in Finder" : path)
    }

    private func questionsBlock(_ questions: [ReadableQuestion]) -> some View {
        VStack(alignment: .leading, spacing: JC.z(6)) {
            ForEach(Array(questions.enumerated()), id: \.offset) { _, q in
                VStack(alignment: .leading, spacing: JC.z(3)) {
                    Text(q.question).font(QI.Typo.rowStrong).foregroundStyle(QI.text)
                    if let ans = q.answer, !ans.isEmpty {
                        Text(ans).font(QI.Typo.secondary).foregroundStyle(QI.done)
                    }
                }
            }
        }
        .padding(JC.z(10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
    }

    private var output: String? {
        actions.state.outputs[turn.id] ?? turn.call?.output ?? (turn.failed ? turn.detail : nil)
    }

    private var patchText: String? {
        guard let hunks = turn.call?.patch, !hunks.isEmpty else { return nil }
        var out: [String] = []
        if let p = turn.call?.path { out.append("--- " + p) }
        for h in hunks {
            out.append("@@ -\(h.oldStart) +\(h.newStart) @@")
            out.append(contentsOf: h.lines)
        }
        return out.joined(separator: "\n")
    }
}

/// Code/output well inside an expanded tool step, with a quiet header strip and Copy button.
private struct ReaderCopyableCodeWell: View {
    let label: String
    let text: String
    let failed: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label).font(QI.Typo.chip).foregroundStyle(failed ? QI.errorText : QI.textMuted)
                Spacer(minLength: 0)
                Button(action: copy) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(JC.ui(QI.Typo.Size.chip))
                        .foregroundStyle(copied ? QI.done : QI.textMuted)
                }
                .buttonStyle(.plain)
                .help("Copy \(label.lowercased())")
            }
            .padding(.horizontal, JC.z(10))
            .frame(height: JC.z(24))
            .background(QI.panel)
            Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)
            Text(verbatim: text)
                .font(QI.Typo.code)
                .foregroundStyle(failed ? QI.errorText : QI.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(JC.z(10))
        }
        .background(QI.inset)
        .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
            .strokeBorder(failed ? QI.error.opacity(0.35) : QI.separator, lineWidth: 1))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

/// Unified diff well inside an expanded tool step, with horizontal scroll and Copy button.
private struct ReaderCopyableDiffWell: View {
    let label: String
    let raw: String
    let rendered: NSAttributedString
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label).font(JC.mono(QI.Typo.Size.chip, weight: .medium)).foregroundStyle(QI.textMuted).lineLimit(1)
                Spacer(minLength: 0)
                Button(action: copy) {
                    HStack(spacing: JC.z(3)) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(JC.ui(QI.Typo.Size.chip))
                            .foregroundStyle(copied ? QI.done : QI.textMuted)
                        if copied { Text("Copied").font(QI.Typo.chip).foregroundStyle(QI.done) }
                    }
                }
                .buttonStyle(.plain)
                .help("Copy diff")
            }
            .padding(.horizontal, JC.z(10))
            .frame(height: JC.z(24))
            .background(QI.panel)
            Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)
            ViewThatFits(in: .horizontal) {
                Text(AttributedString(rendered))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(JC.z(10))
                    .frame(maxWidth: .infinity, alignment: .leading)
                ReaderHorizontalScroller {
                    Text(AttributedString(rendered))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(JC.z(10))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(QI.inset)
        .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
            .strokeBorder(QI.separator, lineWidth: 1))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(raw, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

/// The mark at the start of a tool line: a `done` check, or an `error` cross for a failed step.
struct ReaderStepMark: View {
    let failed: Bool
    var body: some View {
        Image(systemName: failed ? "xmark" : "checkmark").font(JC.ui(QI.Typo.Size.code - 2, weight: .bold))
            .foregroundStyle(failed ? QI.error : QI.done)
            .frame(width: JC.z(12))
            .accessibilityLabel(failed ? "Failed" : "Done")
    }
}

struct ReaderLoopBanner: View {
    let turn: ReadableTurn
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            Text("The agent was repeating itself and JoinerCode stepped in.").font(QI.Typo.secondary).foregroundStyle(QI.text)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ReaderSubagentCard: View {
    let turn: ReadableTurn
    let subagentID: String
    let actions: ReaderActions

    var body: some View {
        let sub = actions.sessionID.flatMap { actions.model.store.live($0).subagents.first { $0.id == subagentID } }
        HStack(spacing: 8) {
            Image(systemName: "person.2").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            VStack(alignment: .leading, spacing: 1) {
                Text(sub?.title ?? turn.text).font(QI.Typo.row).foregroundStyle(QI.text).lineLimit(1)
                Text(status(sub)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
            }
            Spacer(minLength: 8)
            if sub?.hasTranscript == true {
                Button("Open") { actions.openSubagent(subagentID) }
                    .buttonStyle(NeedCardButtonStyle(filled: false))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ s: Subagent?) -> String {
        guard let s else { return "Subagent" }
        let tools = s.toolCount == 1 ? "1 tool call" : "\(s.toolCount) tool calls"
        switch s.state {
        case .running: return "Running, " + tools + (s.activity.map { ": " + $0 } ?? "")
        case .done: return "Done, " + tools
        case .failed: return "Failed, " + tools
        }
    }
}

struct ReaderImageStrip: View {
    let turn: ReadableTurn
    let images: [ReadableImage]
    let actions: ReaderActions

    var body: some View {
        ReaderHorizontalScroller {
            HStack(spacing: 8) {
                ForEach(images) { img in ReaderThumb(turn: turn, image: img, actions: actions) }
            }
        }
        .frame(height: ReaderThumb.height)
    }
}

/// One picture. Reserves its space from the known size before the bytes arrive, so the row never
/// changes height when it loads.
struct ReaderThumb: View {
    static let height: CGFloat = 140
    let turn: ReadableTurn
    let image: ReadableImage
    let actions: ReaderActions
    @State private var loaded: NSImage?
    @State private var failed = false

    private var width: CGFloat {
        guard let w = image.width, let h = image.height, w > 0, h > 0 else { return Self.height }
        return min(320, max(60, Self.height * CGFloat(w) / CGFloat(h)))
    }

    var body: some View {
        Group {
            if let loaded {
                Image(nsImage: loaded).resizable().aspectRatio(contentMode: .fit)
                    .onTapGesture { actions.openImage(image, in: turn) }
                    .help("Open")
            } else {
                RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.skeleton)
                    .overlay { if failed { Image(systemName: "photo").foregroundStyle(JC.secondary) } }
            }
        }
        .frame(width: width, height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
        .task(id: image.id) {
            if let hit = ReaderImageCache.shared.cached(actions.imageKey(image)) { loaded = hit; return }
            loaded = await actions.loadImage(image)
            failed = loaded == nil
        }
    }
}

struct ReaderUsageLimitCard: View {
    let turn: ReadableTurn
    let resetsAt: Date?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "hourglass").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            VStack(alignment: .leading, spacing: 2) {
                Text("Usage limit reached").font(QI.Typo.rowStrong).foregroundStyle(QI.text)
                if let resetsAt, resetsAt > .now {
                    // The system keeps the countdown current; nothing here ticks.
                    Text("Resets \(Text(resetsAt, style: .relative)) from now, at \(resetsAt.formatted(date: .omitted, time: .shortened))")
                        .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                } else {
                    Text(turn.text).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Interactive cards under the feed

/// Hands a prefilled reply to the composer (an approval that can only be answered in chat), and the
/// keyboard to the card (Tab from an empty composer).
@MainActor @Observable
final class ReaderComposerBridge {
    static let shared = ReaderComposerBridge()
    var prefill: [SessionID: String] = [:]
    /// Changes when the session's card should take the keyboard.
    var cardFocus: [SessionID: Int] = [:]

    /// Moves the keyboard to the session's card, when it has one. True when it did.
    func focusCard(_ id: SessionID, hasCard: Bool) -> Bool {
        guard hasCard else { return false }
        cardFocus[id, default: 0] &+= 1
        return true
    }
}

/// The card for what the agent is waiting on, under the feed: the shared card (`NeedCard`), with the
/// plan, the command or the question's detail as its content.
struct ReaderAttentionSlot: View {
    @Environment(AppModel.self) private var model
    let sessionID: SessionID

    var body: some View {
        let a = model.attention(for: sessionID)
        ZStack(alignment: .bottom) {
            if let a {
                AttentionCard(attention: a, waiting: model.attentionCount(for: sessionID) - 1, placement: .reader,
                              focusTick: ReaderComposerBridge.shared.cardFocus[sessionID] ?? 0)
                    .id(a.id).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Centered over the Reader's column.
        .frame(maxWidth: .infinity, alignment: .bottom)
        .animation(.smooth(duration: 0.2), value: a?.id)
    }
}

/// A plan to approve, rendered as the Reader renders a reply (including tables, code blocks, lists),
/// in a short scrolling well.
struct ReaderPlanBody: View {
    let plan: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            ReaderMarkdownBlocksView(
                blocks: CommitLatticeMarkdown.parseFull(plan),
                dark: scheme == .dark,
                scale: UIScale.shared.factor
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 280)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
    }
}
