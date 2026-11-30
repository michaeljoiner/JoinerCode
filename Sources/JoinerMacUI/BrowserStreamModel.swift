import SwiftUI
import Observation
import JoinerProtocol

/// State behind the v2 browser pane: the daemon's headless Chrome for the selected agent. Nothing runs
/// until `start()`; `stop()` (panel hidden or covered, app inactive) cancels the frame stream and the
/// refresh loop.
///
/// While a screencast runs, the daemon pushes what changed (tabs, console, network) on the same
/// connection and the pane refetches only that. The loop then only looks for other agents' browsers
/// every 20 seconds. Before a stream is up, or with a daemon that doesn't push, it refreshes every 4.
/// While no agent has a browser it looks less and less often (up to every 30 s), and when the daemon
/// has no browser engine at all the loop ends; the next `start()` asks again.
@MainActor
@Observable
final class BrowserStreamModel {
    enum Device: String, CaseIterable, Identifiable {
        case desktop = "Desktop", iphone = "iPhone 17", pixel = "Pixel 9"
        var id: String { rawValue }
        var toolName: String { self == .desktop ? "Desktop 1440" : rawValue }
    }
    enum Tools: String, CaseIterable { case console = "Console", network = "Network" }

    struct LogRow: Identifiable, Hashable {
        enum Level { case error, warn, info }
        let id: Int
        var level: Level
        var text: String
    }
    struct Preview: Hashable { var name: String; var running: Bool; var url: String? }

    enum Availability { case unknown, available, unavailable }

    private(set) var availability: Availability = .unknown
    private(set) var contexts: [String] = []
    private(set) var tabs: [BrowserTabsReply.Tab] = []
    private(set) var frame: CGImage?
    private(set) var consoleRows: [LogRow] = []
    private(set) var networkRows: [LogRow] = []
    private(set) var previews: [Preview] = []
    private(set) var memory: String?
    private(set) var agentSteps: [String] = []
    var context: String?
    var tab: Int?
    var device: Device = .desktop
    var tools: Tools = .console
    var takeOver = false
    var paused = false
    var isDemo = false

    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    /// Identifies the running loop, so a stopped loop can't touch the next one's nap.
    @ObservationIgnored private var loopID: UUID?
    @ObservationIgnored private var napTask: (loop: UUID, task: Task<Void, Never>)?
    /// The running screencast pushes changes, so the loop can slow down.
    @ObservationIgnored private var pushing = false
    @ObservationIgnored private var streaming: (context: String, tab: Int?, width: Int)?
    @ObservationIgnored private var inbox: ScreencastInbox?
    /// The page area in pixels; the stream is requested at about this width and decoded to fit it.
    @ObservationIgnored private var viewPixels: CGSize = .zero
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    /// Refreshes in a row that found no browser for any of these agents.
    @ObservationIgnored private var idleRounds = 0
    @ObservationIgnored private var candidates: [SessionID] = []
    @ObservationIgnored var sendMessage: (SessionID, String) -> Void = { _, _ in }

    var errorCount: Int { consoleRows.filter { $0.level == .error }.count }
    var showsDaemonBrowser: Bool { availability == .available && context != nil }

    // MARK: Lifecycle

    func start(candidates: [SessionID], preferred: SessionID?) {
        guard !isDemo else { return }
        self.candidates = candidates
        if let preferred, candidates.contains(preferred), context == nil { context = preferred }
        guard loopTask == nil else { return }
        let id = UUID()
        loopID = id
        idleRounds = 0
        loopTask = Task { [weak self] in
            var first = true
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh(initial: first)
                first = false
                guard !Task.isCancelled, let wait = self.nextWait() else { break }
                await self.nap(wait, loop: id)
            }
            // Ended by itself (no browser engine): the next start() probes again.
            if let self, self.loopID == id { self.loopTask = nil; self.loopID = nil }
        }
    }

    func stop() {
        loopTask?.cancel(); loopTask = nil; loopID = nil
        napTask?.task.cancel(); napTask = nil
        resizeTask?.cancel(); resizeTask = nil
        frameTask?.cancel(); frameTask = nil
        streaming = nil
        inbox = nil
        pushing = false
    }

    /// The pause before the next refresh, or nil to end the loop. A live stream pushes its own
    /// changes, so only other agents' browsers are looked for, slowly.
    private func nextWait() -> Duration? {
        guard availability == .available else { return nil }
        if pushing { return .seconds(20) }
        if context != nil { idleRounds = 0; return .seconds(4) }
        idleRounds += 1
        return .seconds(min(30, 4 << min(idleRounds - 1, 3)))
    }

    /// The loop's pause between refreshes; `wakeLoop()` ends it early, and cancelling the loop ends it.
    private func nap(_ d: Duration, loop: UUID) async {
        let t = Task { _ = try? await Task.sleep(for: d) }
        napTask = (loop, t)
        await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
        if napTask?.loop == loop { napTask = nil }
    }

    private func wakeLoop() {
        guard let n = napTask, n.loop == loopID else { return }
        n.task.cancel()
    }

    func updateCandidates(_ ids: [SessionID], preferred: SessionID?) {
        if ids != candidates { idleRounds = 0 }
        candidates = ids
        if let c = context, !ids.contains(c) { context = nil; clearContext(); wakeLoop() }
        if context == nil, let preferred, contexts.contains(preferred) { context = preferred; wakeLoop() }
    }

    /// The page area's size in pixels changed. A resize settles before the stream is reopened at the new width.
    func setViewPixels(_ size: CGSize) {
        viewPixels = size
        inbox?.viewPixels = size
        guard let s = streaming, frameTask != nil else { return }
        let want = Self.streamWidth(for: size.width)
        guard want > s.width || want < s.width * 3 / 5 else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.streaming = nil
            self.restartFramesIfNeeded()
        }
    }

    /// The screencast width to ask for: the pane's pixel width, in steps of 256, 512 to 2560.
    static func streamWidth(for pixels: CGFloat) -> Int {
        guard pixels > 0 else { return 1280 }
        return min(max(Int((pixels / 256).rounded(.up)) * 256, 512), 2560)
    }

    /// The context went away: nothing of it stays on screen as if it were live.
    private func clearContext() {
        frameTask?.cancel(); frameTask = nil
        streaming = nil; inbox = nil; pushing = false
        if frame != nil { frame = nil }
        if !tabs.isEmpty { tabs = [] }
        if tab != nil { tab = nil }
        if !consoleRows.isEmpty { consoleRows = [] }
        if !networkRows.isEmpty { networkRows = [] }
        if !agentSteps.isEmpty { agentSteps = [] }
        if !previews.isEmpty { previews = [] }
        if memory != nil { memory = nil }
        if takeOver { takeOver = false }
        if paused { paused = false }
    }

    /// The user picked another agent's browser or another tab.
    func select(context new: String?, tab newTab: Int? = nil) {
        context = new; tab = newTab
        frame = nil
        consoleRows = []; networkRows = []; agentSteps = []
        Task { await refresh(initial: true) }
    }

    func selectTab(_ id: Int) {
        tab = id
        restartFramesIfNeeded()
        Task { await refreshTools() }
    }

    // MARK: Refresh

    private func refresh(initial: Bool) async {
        let probeSession = context ?? candidates.first ?? ""
        guard let reply = await BrowserDaemonLink.tabs(session: probeSession) else {
            if availability != .available { availability = .unavailable }
            return
        }
        availability = .available
        contexts = reply.contexts
        let mine = candidates.filter { reply.contexts.contains($0) }
        if context == nil || !reply.contexts.contains(context ?? "") { context = mine.first }
        guard let ctx = context else { clearContext(); return }
        // `reply.tabs` belongs to the probed session; fetch again when the chosen one differs.
        let tabsReply = ctx == probeSession ? reply : await BrowserDaemonLink.tabs(session: ctx)
        tabs = tabsReply?.tabs ?? []
        if tab == nil || !tabs.contains(where: { $0.id == tab }) { tab = tabs.first(where: \.active)?.id ?? tabs.first?.id }
        restartFramesIfNeeded()
        // While the screencast pushes changes, console and network refresh on those pushes instead.
        if initial || !pushing { await refreshTools() }
        if initial { await loadExtras(ctx) }
    }

    private func restartFramesIfNeeded() {
        guard let ctx = context, loopTask != nil else { return }
        if let s = streaming, s.context == ctx, s.tab == tab, frameTask != nil { return }
        frameTask?.cancel()
        let width = Self.streamWidth(for: viewPixels.width)
        streaming = (ctx, tab, width)
        pushing = false
        let t = tab
        let (updates, inbox) = BrowserDaemonLink.screencast(session: ctx, tab: t, maxWidth: width)
        inbox.viewPixels = viewPixels
        self.inbox = inbox
        frameTask = Task { [weak self] in
            for await _ in updates {
                guard let self, !Task.isCancelled else { return }
                let u = inbox.take()
                if let image = u.image { self.frame = image }
                if let steps = u.steps { self.agentSteps = steps }
                if let kinds = u.kinds { self.changed(kinds) }
            }
            // The daemon closed the stream (tab closed, context ended): refresh now to reopen it.
            guard let self, !Task.isCancelled else { return }
            self.streaming = nil; self.frameTask = nil
            if self.pushing { self.pushing = false; self.wakeLoop() }
        }
    }

    /// A push from the daemon. No kinds: this daemon pushes, so the loop can slow down.
    private func changed(_ kinds: Set<String>) {
        if kinds.isEmpty { pushing = true; return }
        if kinds.contains("tabs") { Task { await refreshTabs() } }
        let console = kinds.contains("console"), network = kinds.contains("network")
        if console || network { Task { await refreshTools(console: console, network: network) } }
    }

    private func refreshTabs() async {
        guard let ctx = context, !isDemo, let reply = await BrowserDaemonLink.tabs(session: ctx), ctx == context else { return }
        tabs = reply.tabs
        if tab == nil || !tabs.contains(where: { $0.id == tab }) { tab = tabs.first(where: \.active)?.id ?? tabs.first?.id }
        restartFramesIfNeeded()
    }

    private func toolArgs(_ extra: JSONDict) -> JSONDict {
        var a = extra
        if let tab { a["tabId"] = tab }
        return a
    }

    func refreshTools(console: Bool = true, network: Bool = true) async {
        guard let ctx = context, !isDemo else { return }
        let args = (console: toolArgs(["maxLines": 80]), network: toolArgs(["maxEntries": 40]))
        async let c: (ok: Bool, text: String)? = console ? BrowserDaemonLink.callTool(session: ctx, name: "browser_console", arguments: args.console) : nil
        async let n: (ok: Bool, text: String)? = network ? BrowserDaemonLink.callTool(session: ctx, name: "browser_network", arguments: args.network) : nil
        let (cr, nr) = await (c, n)
        guard ctx == context else { return }
        if let cr, cr.ok { consoleRows = Self.parseConsole(cr.text) }
        if let nr, nr.ok { networkRows = Self.parseNetwork(nr.text) }
    }

    private func loadExtras(_ ctx: String) async {
        let p = await BrowserDaemonLink.callTool(session: ctx, name: "preview_list")
        if p.ok { previews = Self.parsePreviews(p.text) }
        let m = await BrowserDaemonLink.callTool(session: ctx, name: "browser_tabs", arguments: ["action": "memory"])
        if m.ok { memory = Self.parseMemory(m.text) }
    }

    // MARK: Actions

    func setDevice(_ d: Device) {
        device = d
        guard let ctx = context, !isDemo else { return }
        Task {
            _ = await BrowserDaemonLink.callTool(session: ctx, name: "browser_emulate",
                                                 arguments: d == .desktop ? ["device": d.toolName, "reset": true] : ["device": d.toolName])
        }
    }

    func newTab() {
        guard let ctx = context, !isDemo else { return }
        Task {
            _ = await BrowserDaemonLink.callTool(session: ctx, name: "browser_tabs", arguments: ["action": "new"])
            await refresh(initial: false)
        }
    }

    func setTakeOver(_ on: Bool) {
        takeOver = on
        guard let ctx = context else { return }
        sendMessage(ctx, on
            ? "The user took over the browser. Do not use browser tools until they tell you control is back."
            : "The user handed browser control back. You can continue using the browser.")
    }

    func setPaused(_ on: Bool) {
        paused = on
        guard let ctx = context else { return }
        sendMessage(ctx, on ? "Pause browser actions until I say continue." : "Continue.")
    }

    func forward(_ event: JSONDict) {
        guard let ctx = context, !isDemo else { return }
        BrowserDaemonLink.sendInput(session: ctx, tab: tab, event: event)
    }

    // MARK: Parsing

    static func bodyLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            .filter { !$0.hasPrefix("Untrusted web page content") && !$0.hasPrefix("<untrusted-web-content") && !$0.hasPrefix("</untrusted-web-content") }
    }

    /// Console text is "[level] message (location)" per line. Errors sort first, then warnings.
    static func parseConsole(_ text: String) -> [LogRow] {
        var rows: [LogRow] = []
        for (i, line) in bodyLines(text).enumerated() where line != "No console messages." && !line.hasPrefix("(") {
            let level: LogRow.Level = line.hasPrefix("[error]") ? .error : (line.hasPrefix("[warn") ? .warn : .info)
            rows.append(LogRow(id: i, level: level, text: line))
        }
        func rank(_ l: LogRow.Level) -> Int { l == .error ? 0 : (l == .warn ? 1 : 2) }
        return rows.enumerated().sorted { (rank($0.element.level), $0.offset) < (rank($1.element.level), $1.offset) }.map(\.element)
    }

    /// Network text is "METHOD status type [N ms] [size] url" per line; 4xx, 5xx and failures are errors.
    static func parseNetwork(_ text: String) -> [LogRow] {
        var rows: [LogRow] = []
        for (i, line) in bodyLines(text).enumerated() where line != "No matching network requests." && !line.hasPrefix("body:") && !line.hasPrefix("  body:") {
            let parts = line.split(separator: " ")
            let status = parts.count > 1 ? Int(parts[1]) : nil
            let bad = (status ?? 0) >= 400 || parts.dropFirst().first == "failed" || line.hasSuffix("]")
            rows.append(LogRow(id: i, level: bad ? .error : .info, text: line))
        }
        return rows.reversed()
    }

    static func parsePreviews(_ text: String) -> [Preview] {
        bodyLines(text).compactMap { line in
            guard let colon = line.range(of: ": ") else { return nil }
            let name = String(line[..<colon.lowerBound])
            let rest = line[colon.upperBound...]
            if rest.hasPrefix("running at ") {
                let url = rest.dropFirst("running at ".count).split(separator: " ").first.map(String.init)
                return Preview(name: name, running: true, url: url)
            }
            return rest.hasPrefix("stopped") ? Preview(name: name, running: false, url: nil) : nil
        }
    }

    /// "default: <summary>" lines; shows the first line without the prefix.
    static func parseMemory(_ text: String) -> String? {
        guard let first = bodyLines(text).first, !first.hasPrefix("Chrome is not running") else { return nil }
        return first.hasPrefix("default: ") ? String(first.dropFirst(9)) : first
    }

    // MARK: Demo

    func loadDemo() {
        isDemo = true
        availability = .available
        contexts = ["contact-form"]
        context = "contact-form"
        tabs = [.init(id: 1, url: "localhost:3000/contact", title: "Contact", active: true),
                .init(id: 2, url: "checkout.stripe.com/test", title: "Stripe test checkout", active: false)]
        tab = 1
        device = .iphone
        frame = DemoBrowserFrame.render()
        consoleRows = [
            .init(id: 0, level: .error, text: "✕ POST /api/contact 422 · email: invalid format"),
            .init(id: 1, level: .info, text: "  at submit (contact/page.tsx:42)"),
            .init(id: 2, level: .info, text: "ℹ hydrated in 184 ms"),
        ]
        networkRows = [
            .init(id: 0, level: .error, text: "POST 422 fetch 96 ms /api/contact"),
            .init(id: 1, level: .info, text: "GET 200 fetch 41 ms /api/session"),
            .init(id: 2, level: .info, text: "GET 200 document 184 ms /contact"),
        ]
        previews = [Preview(name: "web", running: true, url: "http://localhost:3000")]
        memory = "Chrome 310 MB · 2 sessions"
        agentSteps = ["browser_fill e3 \"Sam\"", "browser_fill e4 \"sam@\"", "browser_click e6",
                      "browser_console → 1 error", "browser_screenshot e4 (changed)"]
    }
}

/// A static stand-in for a page frame in `--demo`: the contact form from the mockup.
@MainActor
enum DemoBrowserFrame {
    static func render() -> CGImage? {
        let r = ImageRenderer(content: DemoContactForm().frame(width: 360, height: 640))
        r.scale = 2
        return r.cgImage
    }
}

private struct DemoContactForm: View {
    private let ink = Color(red: 0.08, green: 0.08, blue: 0.075)

    private func field(_ text: String, _ ref: String, color: Color = .black, border: Color = Color(white: 0.8), width: CGFloat = 1, height: CGFloat = 40) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(color)
            .padding(.horizontal, 12).padding(.top, height > 50 ? 10 : 0)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: height > 50 ? .topLeading : .leading)
            .overlay(RoundedRectangle(cornerRadius: JC.Radius.row).strokeBorder(border, lineWidth: width))
            .overlay(alignment: .topTrailing) { refBadge(ref).offset(x: 8, y: -9) }
    }

    private func refBadge(_ t: String) -> some View {
        Text(t).font(.system(size: 10, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: JC.Radius.chip).fill(JC.blue))
            .foregroundStyle(Color(red: 0, green: 0.1, blue: 0.15))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Talk to the studio").font(.system(size: 22, weight: .bold)).foregroundStyle(ink)
            Text("We reply within a day.").font(.system(size: 13)).foregroundStyle(Color(white: 0.33))
            field("Sam", "e3").foregroundStyle(ink)
            field("Email", "e4", color: Color(white: 0.6), border: Color(red: 0.9, green: 0.33, blue: 0.24), width: 2)
            Text("Enter a valid email").font(.system(size: 11.5)).foregroundStyle(Color(red: 0.76, green: 0.25, blue: 0.18))
            field("Message", "e5", color: Color(white: 0.6), height: 90)
            Text("Send").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                .background(RoundedRectangle(cornerRadius: JC.Radius.card).fill(ink))
                .overlay(RoundedRectangle(cornerRadius: JC.Radius.card).strokeBorder(JC.blue.opacity(0.7), lineWidth: 3).padding(-3))
                .overlay(alignment: .topTrailing) { refBadge("e6").offset(x: 8, y: -9) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22).padding(.vertical, 30)
        .frame(width: 360, height: 640, alignment: .topLeading)
        .background(Color(red: 0.98, green: 0.98, blue: 0.97))
    }
}
