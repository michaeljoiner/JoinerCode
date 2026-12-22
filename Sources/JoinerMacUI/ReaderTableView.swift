import AppKit
import SwiftUI
import JoinerProtocol
import JoinerCore

/// Which steps the Reader shows (the "..." menu's Steps). The raw values are saved under the defaults
/// key "readerSteps"; don't change existing ones.
enum ReaderVisibilityMode: String, CaseIterable, Sendable {
    case collapsed = "Collapsed"
    case showAll = "Show all"
    case hideSuccessful = "Hide successful"
    case zen = "Zen"
}

/// Three scroll tracking modes eliminating scroll jumps during live token streaming.
enum ReaderScrollMode: Equatable, Sendable {
    case followEnd
    case anchorNewTurn(rowID: String)
    case freeScrolling
}

/// Canonical row rendered by `ReaderTableView`. Consecutive successful tool steps collapse into `.toolGroup`.
enum ReaderRow: Identifiable, Equatable, Sendable {
    case owner(ReadableTurn)
    case agent(ReadableTurn)
    case tool(ReadableTurn)
    case toolGroup(id: String, turns: [ReadableTurn])
    case event(ReadableTurn)

    var id: String {
        switch self {
        case .owner(let t), .agent(let t), .tool(let t), .event(let t): return t.id
        case .toolGroup(let id, _): return id
        }
    }

    /// Builds folded rows from raw turns in O(n), respecting `visibility` while always preserving errors.
    static func build(from turns: [ReadableTurn], visibility: ReaderVisibilityMode) -> [ReaderRow] {
        var rows: [ReaderRow] = []
        rows.reserveCapacity(turns.count)
        var pendingTools: [ReadableTurn] = []

        func flushTools() {
            guard !pendingTools.isEmpty else { return }
            defer { pendingTools.removeAll(keepingCapacity: true) }
            switch visibility {
            case .zen:
                // Zen mode hides routine tools; errors were already emitted individually.
                return
            case .collapsed:
                let id = "grp-\(pendingTools[0].id)"
                rows.append(.toolGroup(id: id, turns: pendingTools))
            case .hideSuccessful:
                let id = "grp-\(pendingTools[0].id)"
                rows.append(.toolGroup(id: id, turns: pendingTools))
            case .showAll:
                if pendingTools.count >= 3 {
                    let id = "grp-\(pendingTools[0].id)"
                    rows.append(.toolGroup(id: id, turns: pendingTools))
                } else {
                    for t in pendingTools { rows.append(.tool(t)) }
                }
            }
        }

        for t in ReaderThinking.merged(turns) {
            switch t.kind {
            case .tool:
                let standAlone = t.streaming == true
                    || ReaderLoopMarker.isLoop(t)
                    || ReaderSubagentRow.id(t) != nil
                    || (t.call?.todos?.isEmpty == false)
                let keepErrorOut = visibility != .collapsed && t.failed
                if standAlone || keepErrorOut {
                    flushTools()
                    rows.append(.tool(t))
                } else {
                    pendingTools.append(t)
                }
            case .owner:
                flushTools()
                rows.append(.owner(t))
            case .agent:
                flushTools()
                rows.append(.agent(t))
            case .event:
                flushTools()
                if visibility != .zen { rows.append(.event(t)) }
            }
        }
        flushTools()
        return rows
    }
}

/// Thinking steps as the Reader shows them: one row for a run of thought, however many blocks the
/// model sent, named "Thinking" only while it is being written.
enum ReaderThinking {
    static func isThinking(_ t: ReadableTurn) -> Bool { t.kind == .tool && t.tool == ReadableToolName.thinking }

    /// Consecutive thinking turns folded into the first one, which keeps its id so the row stays put as
    /// more thought arrives. It streams only while the newest block does; the thoughts are joined.
    static func merged(_ turns: [ReadableTurn]) -> [ReadableTurn] {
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

    /// What the row says: "Thinking" while the thought is being written, then its label ("Thought",
    /// "Thought for 12s"). Never both.
    static func title(_ t: ReadableTurn) -> String {
        if t.streaming == true { return "Thinking" }
        let s = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Thought" : s
    }
}

extension ReaderRow {
    /// The row's words, for find: what it says, or each step's tool and text.
    var searchText: String {
        switch self {
        case .owner(let t), .agent(let t), .event(let t): return t.text
        case .tool(let t): return (t.tool ?? "") + " " + t.text
        case .toolGroup(_, let turns): return ReaderToolSummary.line(turns) + "\n" + turns.map { ($0.tool ?? "") + " " + $0.text }.joined(separator: "\n")
        }
    }
}

/// One quiet line for a run of tool steps: "Read 40 files · Ran fastlane precheck · Searched 3 times".
enum ReaderToolSummary {
    static func line(_ turns: [ReadableTurn]) -> String {
        var order: [String] = []
        var groups: [String: [ReadableTurn]] = [:]
        for t in turns {
            let k = kind(t.tool)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(t)
        }
        return order.compactMap { k in groups[k].map { phrase(k, $0) } }.joined(separator: " \u{00B7} ")
    }

    private static func kind(_ tool: String?) -> String {
        let t = (tool ?? "").lowercased()
        switch t {
        case "read", "read_file", "view", "notebookread": return "read"
        case "edit", "multiedit", "write", "apply_patch", "notebookedit", "write_file", "replace", "patch": return "edit"
        case "bash", "shell", "exec", "run_shell_command", "bashoutput", "exec_command": return "run"
        case "grep", "glob", "search", "find", "list", "ls", "codebase_search", "search_file_content": return "search"
        case "websearch", "web_search", "google_web_search": return "websearch"
        case "webfetch", "web_fetch", "fetch": return "fetch"
        case "todowrite", "todoread", "update_plan", "todo": return "plan"
        case "task", "agent": return "agent"
        case "thinking": return "thinking"
        default: return "tool:" + (tool ?? "Step")
        }
    }

    private static func plural(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? "1 \(one)" : "\(n) \(many)" }

    private static func phrase(_ kind: String, _ ts: [ReadableTurn]) -> String {
        let n = ts.count
        switch kind {
        case "read": return "Read " + plural(n, "file", "files")
        case "edit": return "Edited " + plural(n, "file", "files")
        case "run":
            if n == 1, let only = ts.first {
                var c = only.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if c.lowercased().hasPrefix("ran ") { c = String(c.dropFirst(4)) }
                return "Ran " + (c.isEmpty ? "a command" : c.count > 48 ? String(c.prefix(47)) + "\u{2026}" : c)
            }
            return "Ran \(n) commands"
        case "search": return n == 1 ? "Searched once" : "Searched \(n) times"
        case "websearch": return n == 1 ? "Searched the web" : "Searched the web \(n) times"
        case "fetch": return "Fetched " + plural(n, "page", "pages")
        case "plan": return "Updated the plan"
        case "agent": return "Started " + plural(n, "subagent", "subagents")
        case "thinking": return n == 1 ? "Thought" : "Thought \(n) times"
        default:
            let name = ReaderWorkingLine.toolName(String(kind.dropFirst("tool:".count)))
            return n == 1 ? "Used \(name)" : "Used \(name) \(n) times"
        }
    }
}

/// Find in the Reader: the rows whose text contains the query, ignoring case, and which one is current.
/// Return moves to the next match, Shift-Return to the previous one; both wrap.
struct ReaderFindState: Equatable {
    var query = ""
    /// Row ids that match, in order.
    private(set) var matches: [String] = []
    /// Index into `matches`.
    private(set) var current = 0

    /// Runs the query over `rows`, keeping the current match when it still matches.
    mutating func update(rows: [ReaderRow]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let was = currentRowID
        matches = q.isEmpty ? [] : rows.filter { $0.searchText.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.map(\.id)
        if let was, let i = matches.firstIndex(of: was) { current = i }
        else { current = matches.isEmpty ? 0 : matches.count - 1 }   // the newest match first
    }

    mutating func next() { guard !matches.isEmpty else { return }; current = (current + 1) % matches.count }
    mutating func previous() { guard !matches.isEmpty else { return }; current = (current - 1 + matches.count) % matches.count }

    var currentRowID: String? { matches.indices.contains(current) ? matches[current] : nil }

    /// "3 of 12", "No matches", or nothing before anything is typed.
    var label: String {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        return matches.isEmpty ? "No matches" : "\(current + 1) of \(matches.count)"
    }
}

/// Measured row heights keyed by `(rowID, width bucket, content hash)`, so the table never jumps when
/// cells are recycled or a streaming row grows. Rows nobody has laid out yet use a cheap estimate.
@MainActor
final class ReaderHeightCache {
    private var heights: [String: (hash: Int, width: Int, height: CGFloat)] = [:]

    static func bucket(_ width: CGFloat) -> Int { Int(width / 8) }

    func measured(_ id: String, hash: Int, width: CGFloat) -> CGFloat? {
        guard let hit = heights[id], hit.hash == hash, hit.width == Self.bucket(width) else { return nil }
        return hit.height
    }

    func store(_ id: String, hash: Int, width: CGFloat, height: CGFloat) {
        heights[id] = (hash, Self.bucket(width), max(20, height))
    }

    func invalidateAll() { heights.removeAll(keepingCapacity: true) }

    func prune(keeping ids: Set<String>) {
        if heights.count > ids.count * 2 + 64 { heights = heights.filter { ids.contains($0.key) } }
    }
}

/// Native AppKit `NSTableView` + TextKit 2 Reader feed. Text rows are `NSTextView` cells painted from
/// `ReaderRenderCache`; tool rows and cards are SwiftUI in a hosting view (`ReaderCards`). Only visible
/// rows are built, heights are measured once and cached, and a streaming reply re-renders only its
/// open tail block (`CommitLatticeMarkdown`).
struct ReaderTableView: NSViewRepresentable {
    let rows: [ReaderRow]
    @Binding var scrollMode: ReaderScrollMode
    var dark: Bool = true
    var actions: ReaderActions?
    /// When the session's usage limit resets, for the limit card.
    var resetsAt: Date?
    /// A row to scroll to (find), and a count that changes each time it should.
    var reveal: (id: String, tick: Int)?
    /// The app's text size (`UIScale.factor`). The caller reads it in its `body`, so a zoom re-renders
    /// the rows at the new size at once.
    var scale: CGFloat = 1

    func makeCoordinator() -> ReaderTableController { ReaderTableController(scrollMode: $scrollMode) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeScrollView() }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.apply(rows: rows, dark: dark, scrollMode: scrollMode, actions: actions, resetsAt: resetsAt,
                                  scale: scale)
        if let reveal { context.coordinator.reveal(reveal.id, tick: reveal.tick) }
    }
}

@MainActor
final class ReaderTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    @Binding var scrollMode: ReaderScrollMode
    weak var tableView: NSTableView?
    weak var scrollView: NSScrollView?
    private(set) var rows: [ReaderRow] = []
    private var indexByID: [String: Int] = [:]
    private var dark = true
    /// Text size the rows are rendered at (`UIScale.factor`).
    private(set) var scale: CGFloat = 1
    private var actions: ReaderActions?
    private var resetsAt: Date?
    private let heightCache = ReaderHeightCache()
    private var versions: [String: Int] = [:]
    private var reported: [String: CGFloat] = [:]
    private var pendingHeights: Set<String> = []
    private var flushScheduled = false
    private var flushNeedsReload = false
    /// Streaming replies only: their lattice and what is already rendered.
    private var streams: [String: StreamState] = [:]
    /// Settled replies' parsed blocks, bounded.
    private let parsed = NSCache<NSString, BlocksBox>()
    private var scrollObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var contentObserver: NSObjectProtocol?
    /// Set while the controller itself scrolls, so its own scrolls never read as the person scrolling up.
    private var scrollingProgrammatically = false
    private var lastWidthBucket = -1
    private lazy var measurer = NSHostingController(rootView: AnyView(EmptyView()))
    private var lastAppliedScrollMode: ReaderScrollMode = .followEnd
    /// Rows built since the table was made (tests read it).
    private(set) var cellsBuilt = 0

    final class BlocksBox { let blocks: [JoinerCore.MarkdownBlock]; init(_ b: [JoinerCore.MarkdownBlock]) { blocks = b } }

    struct StreamState {
        var lattice = CommitLatticeMarkdown()
        var committedCount = 0
        var reparses = 0
        var prefix = NSMutableAttributedString()
    }

    init(scrollMode: Binding<ReaderScrollMode>) {
        _scrollMode = scrollMode
        super.init()
        parsed.countLimit = 160
    }

    isolated deinit {
        if let obs = scrollObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = resizeObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = contentObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func makeScrollView() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        let table = NSTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.allowsColumnSelection = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.delegate = self
        table.dataSource = self

        scroll.documentView = table
        // Room under the last row, so the newest message or running step never sits flush against the
        // composer. `scrollToEnd` scrolls into it.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: JC.z(Self.bottomInset), right: 0)
        tableView = table
        scrollView = scroll
        observeScroll(scroll)
        return scroll
    }

    private func observeScroll(_ scroll: NSScrollView) {
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleUserScroll() }
        }
        scroll.postsFrameChangedNotifications = true
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: scroll, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleResize() }
        }
        // Rows grow after they are measured (a streaming reply, a card that loads): while following the
        // end, stay pinned to it.
        if let doc = scroll.documentView {
            doc.postsFrameChangedNotifications = true
            contentObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: doc, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.scrollMode == .followEnd else { return }
                    self.scrollToEnd()
                }
            }
        }
    }

    /// Space kept under the last row when following the end, before zoom.
    static let bottomInset: CGFloat = 16

    /// Scrolls to the very bottom of the conversation: the end of the last row plus `bottomInset`, not
    /// its top, so the newest words of a long reply and the whole of a running step are on screen.
    func scrollToEnd() {
        guard let scroll = scrollView, let doc = scroll.documentView else { return }
        let clip = scroll.contentView
        // The rows' end, not the table's frame: a short conversation's table fills the clip view.
        let rowsEnd: CGFloat
        if let table = doc as? NSTableView, table.numberOfRows > 0 {
            rowsEnd = table.rect(ofRow: table.numberOfRows - 1).maxY
        } else {
            rowsEnd = doc.frame.height
        }
        let y = max(0, min(rowsEnd + scroll.contentInsets.bottom, doc.frame.height + scroll.contentInsets.bottom) - clip.bounds.height)
        guard abs(clip.bounds.origin.y - y) > 0.5 else { return }
        scrollingProgrammatically = true
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
        scrollingProgrammatically = false
    }

    private func handleResize() {
        guard let table = tableView, !rows.isEmpty else { return }
        let bucket = ReaderHeightCache.bucket(columnWidth)
        guard bucket != lastWidthBucket else { return }
        lastWidthBucket = bucket
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        let width = columnWidth
        let idx = IndexSet(integersIn: visible.location..<(visible.location + visible.length))
        for i in idx where i < rows.count {
            let item = rows[i]
            if let view = hostedView(for: item) {
                let h = measureHosted(view, width: width)
                if h.isFinite, h > 0 {
                    heightCache.store(item.id, hash: hash(of: item), width: width, height: h)
                    reported[item.id] = h
                }
            }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            table.noteHeightOfRows(withIndexesChanged: idx)
        }
    }

    private func handleUserScroll() {
        guard !scrollingProgrammatically, let scroll = scrollView, let doc = scroll.documentView else { return }
        let distanceFromEnd = doc.bounds.maxY - scroll.contentView.bounds.maxY
        if distanceFromEnd > 8 {
            if scrollMode != .freeScrolling { scrollMode = .freeScrolling }
        } else if scrollMode == .freeScrolling {
            scrollMode = .followEnd
        }
    }

    private var columnWidth: CGFloat {
        let w = tableView?.tableColumns.first?.width ?? tableView?.bounds.width ?? 600
        return max(240, w)
    }

    /// Comfortable content measure of the Reader column before text zoom.
    static let readerColumnWidth: CGFloat = 840
    /// Horizontal outer gutter matching `ReaderComposer`'s `.padding(.horizontal, JC.z(22))`.
    static let columnPaddingX: CGFloat = 22

    /// The Reader's column: at most `readerColumnWidth` of content, centered, with the outer gutter.
    static var maxColumn: CGFloat { JC.z(readerColumnWidth) + 2 * JC.z(columnPaddingX) }
    /// How far the conversation sits inside the message box's edges on each side: the chat is never
    /// wider than the box, a little narrower.
    static let contentInsetX: CGFloat = 10
    /// Side margin of the conversation at `width`, matching the box's (`columnPaddingX` gutter, at most
    /// `readerColumnWidth` wide, centered) plus `contentInsetX`.
    static func contentSide(for width: CGFloat) -> CGFloat {
        let box = min(JC.z(readerColumnWidth), max(0, width - 2 * JC.z(columnPaddingX)))
        return (width - box) / 2 + JC.z(contentInsetX)
    }

    private var lastReveal = -1

    /// Scrolls to a row (find), once per `tick`, and stops following the end so it stays there.
    func reveal(_ id: String, tick: Int) {
        guard tick != lastReveal else { return }
        lastReveal = tick
        // After this view update: the scroll mode is SwiftUI state.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let table = self.tableView,
                      let idx = self.indexByID[id] ?? self.rows.firstIndex(where: { $0.id == id }) else { return }
                if self.scrollMode != .freeScrolling { self.scrollMode = .freeScrolling }
                self.scrollingProgrammatically = true
                table.scrollRowToVisible(idx)
                self.scrollingProgrammatically = false
            }
        }
    }

    // MARK: Updates

    /// How the last `apply` reached the table (tests read it): rows updated in their cells, rows inserted
    /// or removed around the ones that stay, or a full reload (first paint, theme or text size change).
    enum ApplyPath: Equatable { case none, inPlace, insertRemove, reload }
    private(set) var lastApplyPath: ApplyPath = .none

    /// Lays `newRows` over what the table shows. A row keeps its cell while its id stays: a streaming
    /// reply is updated in the cell it already has and measured there, and rows that come or go are
    /// inserted or removed without animation. A full reload would rebuild every visible cell and fall
    /// back to estimated heights for a frame, which shows as text blinking while a reply streams.
    func apply(rows newRows: [ReaderRow], dark: Bool, scrollMode: ReaderScrollMode, actions: ReaderActions?, resetsAt: Date?,
               scale: CGFloat = 1) {
        let oldRows = rows
        let themeChanged = self.dark != dark
        let scaleChanged = self.scale != scale
        self.dark = dark
        self.scale = scale
        self.resetsAt = resetsAt
        if self.actions !== actions {
            self.actions = actions
            actions?.rowChanged = { [weak self] id in self?.rowChanged(id) }
        }
        actions?.dark = dark
        rows = newRows
        indexByID = Dictionary(newRows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        guard let table = tableView else { return }
        if themeChanged || scaleChanged { heightCache.invalidateAll(); streams.removeAll(); parsed.removeAllObjects() }
        if scaleChanged, let scroll = scrollView {
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: JC.z(Self.bottomInset), right: 0)
        }

        let oldIDs = oldRows.map(\.id), newIDs = newRows.map(\.id)
        let unique = indexByID.count == newRows.count && Set(oldIDs).count == oldIDs.count
        var rowsMutated = false
        if themeChanged || scaleChanged || oldRows.isEmpty || !unique {
            prune(keeping: Set(newIDs))
            table.reloadData()
            lastApplyPath = .reload
            rowsMutated = !newRows.isEmpty
        } else {
            var path = ApplyPath.inPlace
            if oldIDs != newIDs {
                let diff = newIDs.difference(from: oldIDs)
                var removed = IndexSet(), inserted = IndexSet()
                for change in diff {
                    switch change {
                    case .remove(let offset, _, _): removed.insert(offset)
                    case .insert(let offset, _, _): inserted.insert(offset)
                    }
                }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    table.beginUpdates()
                    if !removed.isEmpty { table.removeRows(at: removed, withAnimation: []) }
                    if !inserted.isEmpty { table.insertRows(at: inserted, withAnimation: []) }
                    table.endUpdates()
                }
                prune(keeping: Set(newIDs))
                path = .insertRemove
                rowsMutated = true
            }
            // Rows that stayed but changed: updated in their own cells.
            let old = Dictionary(oldRows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            var changed = IndexSet()
            for (i, r) in newRows.enumerated() { if let was = old[r.id], was != r { changed.insert(i) } }
            if !changed.isEmpty { updateInPlace(changed); rowsMutated = true }
            lastApplyPath = path
        }
        // A message you just sent: always brought into view, and the Reader follows the end again.
        var mode = scrollMode
        if Self.ownerMessageArrived(old: oldRows, new: newRows), mode != .followEnd {
            mode = .followEnd
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { if let self, self.scrollMode != .followEnd { self.scrollMode = .followEnd } }
            }
        }
        let modeChangedToFollow = mode != lastAppliedScrollMode && mode != .freeScrolling
        lastAppliedScrollMode = mode
        if rowsMutated || modeChangedToFollow {
            scrollToTail(mode: mode)
        }
    }

    /// A message of yours appeared that wasn't there before (not the first load of the conversation).
    nonisolated static func ownerMessageArrived(old: [ReaderRow], new: [ReaderRow]) -> Bool {
        guard !old.isEmpty else { return false }
        let had = Set(old.map(\.id))
        return new.contains { if case .owner = $0 { return !had.contains($0.id) } else { return false } }
    }

    private func prune(keeping live: Set<String>) {
        streams = streams.filter { live.contains($0.key) }
        versions = versions.filter { live.contains($0.key) }
        reported = reported.filter { live.contains($0.key) }
        heightCache.prune(keeping: live)
        actions?.state.prune(keeping: live)
    }

    /// Reconfigures the cells on screen for these rows and measures them there, so the new height is
    /// known before the table asks for it (no estimate in between). Rows off screen only note that
    /// their height changed. Height changes never animate.
    private func updateInPlace(_ indexes: IndexSet) {
        guard let table = tableView else { return }
        let width = columnWidth
        var rebuild = IndexSet()
        for i in indexes where i < rows.count {
            let item = rows[i]
            switch table.view(atColumn: 0, row: i, makeIfNecessary: false) {
            case let cell as ReaderTextCellView where hostedContent(for: item) == nil:
                configureText(cell, row: item, width: width)
                heightCache.store(item.id, hash: hash(of: item), width: width, height: cell.measure(width: width))
            case let cell as ReaderHostCellView:
                if let view = hostedView(for: item) {
                    cell.configure(view)
                    let h = measureHosted(view, width: width)
                    if h.isFinite, h > 0 { heightCache.store(item.id, hash: hash(of: item), width: width, height: h) }
                } else { rebuild.insert(i) }
            case nil:
                break
            default:
                rebuild.insert(i)   // the row became another kind of cell
            }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            table.noteHeightOfRows(withIndexesChanged: indexes)
        }
        if !rebuild.isEmpty { table.reloadData(forRowIndexes: rebuild, columnIndexes: IndexSet(integer: 0)) }
    }

    private func scrollToTail(mode: ReaderScrollMode) {
        guard let table = tableView else { return }
        switch mode {
        case .followEnd where !rows.isEmpty:
            // Rows at the end that were never on screen still have estimated heights (a tool card is
            // guessed at one line). Measure them first, then take the new heights, so the end is the
            // real end and a card that just arrived isn't cut off under the composer.
            measureTail()
            table.layoutSubtreeIfNeeded()
            scrollToEnd()
        case .anchorNewTurn(let rowID):
            if let idx = indexByID[rowID] ?? rows.firstIndex(where: { $0.id == rowID }) {
                scrollingProgrammatically = true
                table.scrollRowToVisible(idx)
                scrollingProgrammatically = false
            }
        case .freeScrolling, .followEnd: break
        }
    }

    /// Measures the rows at the end that have no measured height yet, back to a screenful, and tells
    /// the table their real heights.
    private func measureTail() {
        guard let table = tableView, let clip = scrollView?.contentView else { return }
        let width = columnWidth
        var changed = IndexSet()
        var covered: CGFloat = 0
        var i = rows.count - 1
        while i >= 0, covered < clip.bounds.height + JC.z(Self.bottomInset) {
            let item = rows[i]
            let key = hash(of: item)
            if let h = heightCache.measured(item.id, hash: key, width: width) {
                covered += h
            } else {
                let h: CGFloat
                if let view = hostedView(for: item) {
                    h = measureHosted(view, width: width)
                } else {
                    let cell = scratchTextCell
                    configureText(cell, row: item, width: width)
                    h = cell.measure(width: width)
                }
                if h.isFinite, h > 0 {
                    heightCache.store(item.id, hash: key, width: width, height: h)
                    if abs((reported[item.id] ?? -1) - h) > 0.5 { changed.insert(i) }
                    reported[item.id] = h
                    covered += h
                }
            }
            i -= 1
        }
        guard !changed.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            table.noteHeightOfRows(withIndexesChanged: changed)
        }
    }

    private lazy var scratchTextCell = ReaderTextCellView(identifier: NSUserInterfaceItemIdentifier("ReaderMeasureCell"))

    /// A card opened, closed or loaded more: its row is rebuilt and measured again.
    func rowChanged(_ id: String) {
        versions[id, default: 0] += 1
        pendingHeights.insert(id)
        scheduleFlush(reload: true)
    }

    private func scheduleFlush(reload: Bool) {
        if reload { flushNeedsReload = true }
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    private func flush() {
        flushScheduled = false
        let reload = flushNeedsReload
        flushNeedsReload = false
        guard let table = tableView else { return }
        let ids = pendingHeights
        pendingHeights.removeAll()
        let idx = IndexSet(ids.compactMap { indexByID[$0] })
        guard !idx.isEmpty else { return }
        let width = columnWidth
        if reload {
            // Re-measure updated rows BEFORE notifying AppKit of height changes so `heightOfRow`
            // gets the exact new height immediately instead of falling back to a 28pt estimate.
            for i in idx where i < rows.count {
                let item = rows[i]
                if let view = hostedView(for: item) {
                    let h = measureHosted(view, width: width)
                    if h.isFinite, h > 0 {
                        heightCache.store(item.id, hash: hash(of: item), width: width, height: h)
                        reported[item.id] = h
                    }
                    if let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? ReaderHostCellView {
                        cell.configure(view)
                    }
                }
            }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            table.noteHeightOfRows(withIndexesChanged: idx)
        }
        // A row that settled taller after it was first shown (a card measured once its cell existed):
        // while following, stay at the true end.
        if scrollMode == .followEnd {
            table.layoutSubtreeIfNeeded()
            scrollToEnd()
        }
        if reload {
            for i in idx where i < rows.count {
                let item = rows[i]
                if table.view(atColumn: 0, row: i, makeIfNecessary: false) == nil, hostedView(for: item) != nil {
                    table.reloadData(forRowIndexes: IndexSet(integer: i), columnIndexes: IndexSet(integer: 0))
                }
            }
        }
    }

    /// Measures a hosted SwiftUI row accurately at `width` without capping vertical height.
    private func measureHosted(_ view: AnyView, width: CGFloat) -> CGFloat {
        measurer.rootView = view
        let size = measurer.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return ceil(size.height) + 1
    }

    // MARK: Data source and delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return 32 }
        let item = rows[row]
        let width = columnWidth
        let h = heightCache.measured(item.id, hash: hash(of: item), width: width)
            ?? Self.estimateHeight(for: item, width: width, scale: scale)
        reported[item.id] = h
        return h
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let item = rows[row]
        let width = columnWidth
        cellsBuilt += 1
        if let view = hostedView(for: item) {
            let id = NSUserInterfaceItemIdentifier("ReaderHostCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? ReaderHostCellView) ?? ReaderHostCellView(identifier: id)
            cell.configure(view)
            let h = measureHosted(view, width: width)
            record(item, width: width, height: h)
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("ReaderTextCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? ReaderTextCellView) ?? ReaderTextCellView(identifier: id)
        configureText(cell, row: item, width: width)
        record(item, width: width, height: cell.measure(width: width))
        return cell
    }

    private func record(_ item: ReaderRow, width: CGFloat, height: CGFloat) {
        guard height.isFinite, height > 0 else { return }
        heightCache.store(item.id, hash: hash(of: item), width: width, height: height)
        if let was = reported[item.id], abs(was - height) > 0.5 {
            reported[item.id] = height
            pendingHeights.insert(item.id)
            scheduleFlush(reload: false)
        }
    }

    // MARK: Content

    /// A SwiftUI row as its cell shows it, aligned pixel-for-pixel with the composer box at every width.
    private func hostedView(for row: ReaderRow) -> AnyView? {
        guard let content = hostedContent(for: row), let actions else { return nil }
        return AnyView(
            content
                .padding(.horizontal, JC.z(Self.columnPaddingX + Self.contentInsetX))
                .frame(maxWidth: Self.maxColumn)
                .frame(maxWidth: .infinity)
                .environment(actions.model)
        )
    }

    private func hostedContent(for row: ReaderRow) -> AnyView? {
        guard let actions else { return nil }
        switch row {
        case .owner(let t): return AnyView(ReaderOwnerTurnView(turn: t, actions: actions))
        case .agent(let t): return AnyView(ReaderAgentTurnView(turn: t, blocks: agentBlocks(t), dark: dark, scale: scale, actions: actions))
        case .tool(let t): return AnyView(ReaderToolStepCard(rowID: t.id, turn: t, actions: actions))
        case .toolGroup(let id, let turns): return AnyView(ReaderToolGroupCard(rowID: id, turns: turns, actions: actions))
        case .event(let t): return AnyView(ReaderEventRowView(turn: t, resetsAt: resetsAt, actions: actions))
        }
    }

    /// Parsed Markdown blocks for an agent turn, using the incremental `CommitLatticeMarkdown` lattice
    /// while streaming (O(delta), zero full reparses) and the bounded `parsed` cache once settled.
    func agentBlocks(_ t: ReadableTurn) -> [JoinerCore.MarkdownBlock] {
        guard t.streaming == true else {
            streams[t.id] = nil
            let key = "\(t.id)|\(t.text.utf8.count)" as NSString
            if let hit = parsed.object(forKey: key) { return hit.blocks }
            let blocks = CommitLatticeMarkdown.parseFull(t.text)
            parsed.setObject(BlocksBox(blocks), forKey: key)
            return blocks
        }
        var st = streams[t.id] ?? StreamState()
        st.lattice.update(t.text)
        streams[t.id] = st
        return st.lattice.blocks
    }

    private func configureText(_ cell: ReaderTextCellView, row: ReaderRow, width: CGFloat) {
        let fg = ReaderRenderer.ink(QI.Hex.text, dark: dark)
        let mute = ReaderRenderer.ink(QI.Hex.textMuted, dark: dark)
        let code = NSFont.monospacedSystemFont(ofSize: QI.Typo.Size.code * scale, weight: .regular)
        cell.maxColumn = Self.maxColumn
        cell.openLink = { [weak self] link in
            guard let actions = self?.actions else { return }
            actions.model.followLink(link, in: actions.sessionID)
        }
        switch row {
        case .owner(let t):
            cell.show(id: t.id, prefix: NSAttributedString(string: t.text, attributes: [
                .font: NSFont.systemFont(ofSize: QI.Typo.Size.readerBody * scale, weight: .semibold), .foregroundColor: fg,
                .paragraphStyle: ReaderRenderer.bodyParagraph(scale: scale)]), tail: nil)
        case .tool(let t):
            let line = ReaderThinking.isThinking(t) ? ReaderThinking.title(t) : "\(t.tool ?? "Step"): \(t.text)"
            cell.show(id: t.id, prefix: NSAttributedString(string: line, attributes: [
                .font: code, .foregroundColor: mute]), tail: nil)
        case .toolGroup(let id, let list):
            cell.show(id: id, prefix: NSAttributedString(string: ReaderToolSummary.line(list), attributes: [
                .font: code, .foregroundColor: mute]), tail: nil)
        case .event(let t):
            cell.show(id: t.id, prefix: NSAttributedString(string: t.text, attributes: [
                .font: NSFont.systemFont(ofSize: QI.Typo.Size.secondary * scale, weight: .regular), .foregroundColor: mute]), tail: nil)
        case .agent(let t):
            let r = agentRender(t)
            cell.show(id: t.id, prefix: r.prefix, tail: r.tail)
        }
    }

    /// The reply as rendered text: everything sealed (`prefix`) and the open block (`tail`). A streaming
    /// reply keeps its lattice, so each chunk parses and renders only the tail; sealed blocks come from
    /// the render cache and are never parsed again.
    func agentRender(_ t: ReadableTurn) -> (prefix: NSAttributedString, tail: NSAttributedString?) {
        let cache = ReaderRenderCache.shared
        guard t.streaming == true else {
            streams[t.id] = nil
            let key = "\(t.id)|\(t.text.utf8.count)" as NSString
            let blocks: [JoinerCore.MarkdownBlock]
            if let hit = parsed.object(forKey: key) { blocks = hit.blocks } else {
                blocks = CommitLatticeMarkdown.parseFull(t.text)
                parsed.setObject(BlocksBox(blocks), forKey: key)
            }
            let out = NSMutableAttributedString()
            for (i, b) in blocks.enumerated() {
                if i > 0 { out.append(NSAttributedString(string: "\n\n")) }
                out.append(cache.render(block: b, dark: dark, scale: scale).attributed)
            }
            return (out, nil)
        }
        var st = streams[t.id] ?? StreamState()
        st.lattice.update(t.text)
        if st.lattice.fullReparses != st.reparses || st.lattice.committed.count < st.committedCount {
            st.prefix = NSMutableAttributedString(); st.committedCount = 0; st.reparses = st.lattice.fullReparses
        }
        let sealed = st.lattice.committed
        while st.committedCount < sealed.count {
            if st.prefix.length > 0 { st.prefix.append(NSAttributedString(string: "\n\n")) }
            st.prefix.append(cache.render(block: sealed[st.committedCount], dark: dark, scale: scale).attributed)
            st.committedCount += 1
        }
        var tail: NSAttributedString?
        if let open = st.lattice.tail {
            let rendered = NSMutableAttributedString()
            if st.prefix.length > 0 { rendered.append(NSAttributedString(string: "\n\n")) }
            rendered.append(cache.render(block: open, dark: dark, scale: scale).attributed)
            tail = rendered
        }
        streams[t.id] = st
        return (st.prefix, tail)
    }

    var streamReparses: Int { streams.values.reduce(0) { $0 + $1.lattice.fullReparses } }

    private func hash(of row: ReaderRow) -> Int {
        var h = Hasher()
        h.combine(versions[row.id, default: 0])
        switch row {
        case .owner(let t), .agent(let t), .event(let t):
            h.combine(t.text.utf8.count); h.combine(t.streaming == true); h.combine(t.images?.count ?? 0)
            h.combine(t.event?.body?.utf8.count ?? 0)
        case .tool(let t):
            h.combine(t.text.utf8.count); h.combine(t.failed); h.combine(t.streaming == true)
            h.combine(t.call?.output?.utf8.count ?? 0)
            h.combine(t.call?.input?.utf8.count ?? 0)
            h.combine(t.call?.patch?.count ?? 0)
            h.combine(t.call?.path?.utf8.count ?? 0)
            h.combine(t.detail?.utf8.count ?? 0)
            h.combine(t.call?.todos?.count ?? 0)
            h.combine(t.images?.count ?? 0)
        case .toolGroup(_, let list):
            h.combine(list.count); h.combine(list.last?.id)
        }
        return h.finalize()
    }

    /// Cheap guess for a row nobody has laid out yet: no text layout, no rendering.
    static func estimateHeight(for row: ReaderRow, width: CGFloat, scale: CGFloat = 1) -> CGFloat {
        let charsPerLine = max(28, Int(min(width, readerColumnWidth * scale + 2 * ReaderTextCellView.insetX) / (8 * scale)))
        func lines(_ s: String) -> Int {
            // utf8.count is O(1) on native strings; split only short text.
            if s.utf8.count > 4000 { return s.utf8.count / charsPerLine + 12 }
            return max(1, s.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + max(1, ($1.count + charsPerLine - 1) / charsPerLine) })
        }
        switch row {
        case .owner(let t): return CGFloat(lines(t.text)) * 23.5 * scale + 14
        case .agent(let t): return CGFloat(lines(t.text)) * 23.5 * scale + 14
        case .tool(let t): return (t.failed ? 40 : 28) * scale
        case .toolGroup: return 28 * scale
        case .event: return 26 * scale
        }
    }
}

/// A text row: one TextKit 2 `NSTextView`, not editable, selectable. `show` keeps the sealed part of a
/// streaming reply in place and replaces only the open tail, so a chunk costs the tail, not the reply.
final class ReaderTextCellView: NSTableCellView, NSTextViewDelegate {
    static let insetX: CGFloat = 12
    static let insetY: CGFloat = 4
    private let tv: NSTextView
    private var shownID: String?
    private var prefixLength = -1
    /// The widest the text runs, insets included; the rest of the row is margin on both sides.
    var maxColumn: CGFloat = .greatestFiniteMagnitude

    /// The side inset at `width`: just inside the message box's edges (`ReaderTableController.contentSide`),
    /// or the cell's own inset when no column is set.
    func sideInset(for width: CGFloat) -> CGFloat {
        guard maxColumn < .greatestFiniteMagnitude else { return Self.insetX }
        return max(Self.insetX, ReaderTableController.contentSide(for: width))
    }

    init(identifier: NSUserInterfaceItemIdentifier) {
        let textView = NSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: Self.insetX, height: Self.insetY)
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.size = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        tv = textView
        super.init(frame: .zero)
        self.identifier = identifier
        textView.delegate = self
        addSubview(textView)
        textView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let side = sideInset(for: bounds.width)
        if tv.textContainerInset.width != side { tv.textContainerInset = NSSize(width: side, height: Self.insetY) }
        let w = bounds.width - 2 * side
        if w > 0, tv.textContainer?.size.width != w { tv.textContainer?.size.width = w }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        prefixLength = -1
    }

    func show(id: String, prefix: NSAttributedString, tail: NSAttributedString?) {
        guard let storage = tv.textStorage else { return }
        if shownID == id, prefixLength == prefix.length, tail != nil {
            // Same reply, same sealed part: swap just the open tail.
            let r = NSRange(location: prefixLength, length: storage.length - prefixLength)
            storage.replaceCharacters(in: r, with: tail ?? NSAttributedString())
        } else {
            let full = NSMutableAttributedString(attributedString: prefix)
            if let tail { full.append(tail) }
            storage.setAttributedString(full)
        }
        shownID = id
        prefixLength = prefix.length
    }

    /// Height of the shown text at `width`, from TextKit 2's own (incremental) layout.
    func measure(width: CGFloat) -> CGFloat {
        guard let lm = tv.textLayoutManager, let container = tv.textContainer else { return 28 }
        let side = sideInset(for: width)
        tv.textContainerInset = NSSize(width: side, height: Self.insetY)
        container.size = NSSize(width: width - 2 * side, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: lm.documentRange)
        return ceil(lm.usageBoundsForTextContainer.height) + 2 * Self.insetY
    }

    /// Opens what a clicked link points at.
    var openLink: ((String) -> Void)?

    /// Web and mail addresses, and files and folders. Other apps' addresses never open (audit R9).
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let address = (link as? URL)?.absoluteString ?? (link as? String) { openLink?(address) }
        return true
    }
}

/// A row of SwiftUI: tool steps and cards. The hosting view fills the cell; its content takes the width.
final class ReaderHostCellView: NSTableCellView {
    private let host = NSHostingView(rootView: AnyView(EmptyView()))

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        host.sizingOptions = []
        addSubview(host)
        host.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(_ view: AnyView) { host.rootView = view }
}
