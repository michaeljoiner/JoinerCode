import AppKit
import SwiftUI
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

/// Renders the shared controls to PNG for a look by eye. Writes only when JOINER_SNAPSHOT_DIR is set,
/// so a normal test run touches nothing. Views that need `AppModel` are left out: making it would
/// connect to the daemon.
@MainActor
@Suite struct StyleSnapshots {
    private func render(_ name: String, _ view: some View) throws {
        let framed = view
            .padding(16)
            .background(Color(white: 0.11))
            .environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: framed)
        r.scale = 2
        let image = try #require(r.nsImage)
        guard let dir = ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"] else { return }
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    @Test func segmented() throws {
        try render("segmented", VStack(alignment: .leading, spacing: 12) {
            JCSegmented(items: [JCSegment(value: 0, title: "Terminal"), JCSegment(value: 1, title: "Changes")],
                        selection: 1) { _ in }
            JCSegmented(items: ["iphone", "play.circle", "photo.on.rectangle", "text.alignleft"].enumerated().map {
                JCSegment(value: $0.offset, symbol: $0.element)
            }, selection: 0) { _ in }
        })
    }

    /// A table with long cells in a Reader-width column: cells wrap, nothing runs past the edge, and the
    /// header and stripes shade whole rows.
    @Test func readerTableWraps() throws {
        let raw = """
        | Ad group | Old | New |
        |---|---|---|
        | Listen | Ad-Free Audio Bible App | 8 Natural Voices With Plus |
        | Listen | Free to use with no ads and no account. Read 43 translations and listen to three. | New to Plus? Try the yearly plan free for 7 days and hear all 8 voices. |
        | Daily | Bible Reading Plans, Free | 7 Days Free on Plus Yearly |
        """
        let table = try #require(JoinerCore.MarkdownTable.parse(raw))
        try render("reader-table", ReaderMarkdownTableCard(table: table, raw: raw, dark: true, scale: 1).frame(width: 760))
    }

    @Test func emptyState() throws {
        try render("empty-state", EmptyStateView(text: "No agents in bible yet", actionTitle: "New agent") {}
            .frame(width: 420))
    }

    @Test func marks() throws {
        try render("marks", VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                AgentStateBadge(state: .done, size: 11, quietDone: true)
                AgentStateBadge(state: .needsInput, size: 11)
                AgentStateBadge(state: .error, size: 11)
                AgentStateBadge(state: .done, size: 11)
                DisclosureChevron(open: false)
                DisclosureChevron(open: true)
            }
            Text("Needs you").pageTitle()
            Button("Continue") {}.buttonStyle(RectButtonStyle(kind: .primary))
        }
        .frame(width: 360))
    }

    @Test func usage() throws {
        let day: TimeInterval = 86_400
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_794_000_000))
        func t(_ r: Int, _ k: Int) -> UsageTokens { UsageTokens(requests: r, input: k * 50, cacheWrite5m: k * 80, cacheRead: k * 800, output: k * 20) }
        let opus = UsageRow(id: "opus", label: "Opus 5.5", tokens: t(900, 40_000), units: 182.4)
        let sonnet = UsageRow(id: "sonnet", label: "Sonnet 5.5", tokens: t(400, 12_000), units: 31.7)
        let haiku = UsageRow(id: "haiku", label: "Haiku 5.5", tokens: t(120, 3_000), units: 0.84)
        var days: [UsageDay] = []
        for i in 0..<7 {
            let o = UsageRow(id: "opus", label: "Opus 5.5", tokens: t(100, 5_000), units: Double(10 + i * 4))
            let so = UsageRow(id: "sonnet", label: "Sonnet 5.5", tokens: t(50, 1_000), units: Double(3 + i % 3))
            let stops = i == 4 ? 2 : 0
            let stalled: Double = i == 4 ? 2_700 : 0
            let d0: Date = start.addingTimeInterval(Double(i) * day)
            days.append(UsageDay(id: "d\(i)", start: d0, models: [o, so], limitStops: stops, stalledSeconds: stalled))
        }
        var bands: [UsageBand] = []
        for (i, b) in UsageBand.bounds.enumerated() {
            let n = i + 1
            let units: Double = 120 / Double(n)
            bands.append(UsageBand(id: b.id, label: b.label, lower: b.lower, upper: b.upper, tokens: t(300 / n, 8_000 / n), units: units))
        }
        let total = UsageRow(id: "total", label: "Total", tokens: t(1_420, 55_000), units: 214.94)
        let report = UsageReport(
            from: start, to: start.addingTimeInterval(7 * day), generatedAt: start.addingTimeInterval(7 * day), totals: total,
            days: days, models: [opus, sonnet, haiku],
            roles: [UsageRow(id: "worker", label: "Workers", tokens: t(1_100, 45_000), units: 170.2),
                    UsageRow(id: "coordinator", label: "Coordinator", tokens: t(320, 10_000), units: 44.7)],
            projects: [UsageRow(id: "p1", label: "bible", tokens: t(800, 30_000), units: 120.5),
                       UsageRow(id: "p2", label: "tennis", tokens: t(620, 25_000), units: 94.4)],
            bands: bands,
            topSessions: [UsageSessionRow(id: "s1", name: "reader", projectID: nil, projectName: "bible", role: "worker",
                                          model: "Opus 5.5", tokens: t(300, 9_000), units: 41.2, peakContext: 212_000)],
            limitStops: [UsageLimitStop(sessionID: "s1", name: "reader", at: start.addingTimeInterval(4 * day + 3_600),
                                        endedAt: start.addingTimeInterval(4 * day + 6_300))],
            compactions: 3, coverage: "Claude Code agents only.")
        try render("usage", UsageReportBody(report: report, isLive: { _ in true }, open: { _ in }).frame(width: 900))
    }

    /// Claude Code beside Codex and Antigravity: GPT and Gemini tokens counted with no units, a "By agent" table.
    @Test func usageAcrossAgents() throws {
        let day: TimeInterval = 86_400
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_794_000_000))
        func t(_ r: Int, _ k: Int) -> UsageTokens { UsageTokens(requests: r, input: k * 50, cacheWrite5m: k * 80, cacheRead: k * 800, output: k * 20) }
        let opus = UsageRow(id: "claude-opus-5-5", label: "Opus 5.5", tokens: t(900, 40_000), units: 182.4)
        let gpt = UsageRow(id: "gpt-6-luna", label: "gpt-6-luna", tokens: t(500, 30_000), units: 0, unpriced: true)
        let gemini = UsageRow(id: "gemini-4-neon-high", label: "gemini-4-neon-high", tokens: t(80, 6_000), units: 0, unpriced: true)
        let days = (0..<7).map { i in
            UsageDay(id: "d\(i)", start: start.addingTimeInterval(Double(i) * day),
                     models: [UsageRow(id: opus.id, label: opus.label, tokens: t(100, 5_000), units: Double(10 + i * 4)),
                              UsageRow(id: gpt.id, label: gpt.label, tokens: t(60, 4_000 + i * 300), units: 0, unpriced: true),
                              UsageRow(id: gemini.id, label: gemini.label, tokens: t(10, 800), units: 0, unpriced: true)])
        }
        let bands = UsageBand.bounds.map { UsageBand(id: $0.id, label: $0.label, lower: $0.lower, upper: $0.upper, tokens: t(100, 4_000), units: 30) }
        let report = UsageReport(
            from: start, to: start.addingTimeInterval(7 * day), generatedAt: start.addingTimeInterval(7 * day),
            totals: UsageRow(id: "total", label: "Total", tokens: t(1_480, 76_000), units: 182.4, unpriced: true),
            days: days, models: [opus, gpt, gemini],
            roles: [UsageRow(id: "worker", label: "Workers", tokens: t(1_480, 76_000), units: 182.4, unpriced: true)],
            projects: [UsageRow(id: "p1", label: "bible", tokens: t(1_480, 76_000), units: 182.4, unpriced: true)],
            bands: bands,
            topSessions: [UsageSessionRow(id: "s1", name: "reader", projectID: nil, projectName: "bible", role: "worker",
                                          model: "Opus 5.5", tokens: t(300, 9_000), units: 41.2, peakContext: 212_000, agent: "Claude Code"),
                          UsageSessionRow(id: "s2", name: "parser", projectID: nil, projectName: "bible", role: "worker",
                                          model: "gpt-6-luna", tokens: t(500, 30_000), units: 0, peakContext: 98_000, agent: "Codex")],
            limitStops: [], compactions: 0, coverage: "Agents launched by JoinerCode.",
            agents: [UsageRow(id: "claude", label: "Claude Code", tokens: t(900, 40_000), units: 182.4),
                     UsageRow(id: "codex", label: "Codex", tokens: t(500, 30_000), units: 0, unpriced: true),
                     UsageRow(id: "agy", label: "Antigravity", tokens: t(80, 6_000), units: 0, unpriced: true)])
        #expect(report.hasUnpriced)
        try render("usage-agents", UsageReportBody(report: report, isLive: { _ in true }, open: { _ in }).frame(width: 900))
    }

    @Test func usageColorsAreSteadyAndKeepClaudesAccents() {
        #expect(UsageModelColor.color(for: "Opus 5.5") == JC.blue)
        #expect(UsageModelColor.color(for: "gpt-6-luna") == UsageModelColor.color(for: "gpt-5.5-codex"))
        #expect(UsageModelColor.color(for: "gpt-6-luna") != JC.idle)
        #expect(UsageModelColor.color(for: "kimi-k3") == UsageModelColor.color(for: "kimi-k3"))
        #expect(UsageModelColor.stableIndex("kimi-k3", count: 6) == UsageModelColor.stableIndex("kimi-k3", count: 6))
        #expect(UsageModelColor.color(for: "Unknown model") == JC.idle)
        #expect(UsageAgentColor.color(for: "claude") == JC.claude)
        #expect(UsageAgentColor.color(for: "codex") != UsageAgentColor.color(for: "agy"))
    }

    private func inbox(_ snapshot: OverviewSnapshot, working: Int = 3, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Needs you").pageTitle()
            OverviewBody(snapshot: snapshot, working: working, actions: .none, live: OverviewFixtures.live(OverviewFixtures.sessions))
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        .frame(width: width, alignment: .topLeading)
    }

    @Test func inboxBusy() throws {
        try render("inbox-busy", inbox(OverviewFixtures.snapshot(), width: 760))
    }

    /// The slim sidebar: icons only, one project needing you, one selected.
    @Test func sidebarRail() throws {
        let projects = [
            RailProject(id: "p1", name: "bible", colorHex: "#5B8DEF", needsYou: 2),
            RailProject(id: "p2", name: "jobs", colorHex: "#E5A23B", selected: true),
            RailProject(id: "p3", name: "JoinerCode", colorHex: "#3FB68B"),
        ]
        try render("sidebar-rail", SidebarRail(attentionCount: { 2 }, projects: projects, openMenu: .constant(nil), scrolls: false) { _ in EmptyView() }
            .frame(height: 520)
            .background(JC.Fill.card))
    }

    @Test func inboxEmpty() throws {
        try render("inbox-empty", inbox(OverviewFixtures.snapshot(sessions: [], attention: [], proposals: []), working: 0, width: 760))
    }
}

/// The whole window hosted for real with the Overview fixtures, at a wide (1800 pt) and a narrow (1100 pt)
/// size: Inbox, an agent's terminal with its attention card, the build queue, side panels and Usage.
/// Writes only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct WindowSnapshots {
    typealias F = OverviewFixtures

    static let sizes: [(String, CGFloat, CGFloat)] = [("wide", 1800, 1000), ("narrow", 1100, 760)]

    static var dir: String? { ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"] }

    static func host(_ selection: Selection, width: CGFloat, height: CGFloat, agent: SessionID? = nil,
                     attention extra: [Attention] = [], quiet: Bool = false,
                     system: SystemSnapshot? = nil, setup: (AppModel) -> Void = { _ in }) async -> AppAtRestPerfTests.Hosted {
        let model = AppModel(offline: ())
        // Quiet: no go-ahead messages either, so the Inbox is truly empty.
        let list = quiet ? AppAtRestPerfTests.sessions.map { var s = $0; s.lastMessage = nil; return s } : AppAtRestPerfTests.sessions
        model.store.apply(.snapshot(FullState(projects: [F.bible, F.tennis, F.mow, F.walkie, F.jobs], accounts: F.accounts,
                                              sessions: list, attention: quiet ? [] : F.attention + extra, system: system ?? AppAtRestPerfTests.system(0.2),
                                              policy: .recommended,
                                              tasks: [], proposals: quiet ? [] : F.proposals)))
        model.rebuildRows()
        if let agent, let s = list.first(where: { $0.id == agent }) { model.selectedSession[s.projectID] = s.id }
        model.selection = selection
        setup(model)
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: RootView().environment(model).frame(width: width, height: height)
            .background(Color(white: 0.11)))
        window.orderFrontRegardless()
        await UIPump.pump(2.5)
        return AppAtRestPerfTests.Hosted(model: model, window: window)
    }

    static func shoot(_ h: AppAtRestPerfTests.Hosted, _ name: String) async throws {
        defer { h.window.contentView = nil; h.window.orderOut(nil) }
        guard let dir, let view = h.window.contentView else { return }
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("win-" + name + ".png"))
        await UIPump.pump(0.2)
    }

    static let question = Attention(id: "att-q", sessionID: "b-reader", kind: .question,
                                    title: "Run the slow UI tests too, or only the smoke test?",
                                    options: [AttentionOption(id: "1", label: "Run all UI tests", keystrokes: "1", isPrimary: true),
                                              AttentionOption(id: "2", label: "Only the smoke test", keystrokes: "2")],
                                    acceptsText: true, createdAt: F.ago(2))

    @Test func inbox() async throws {
        for (n, w, h) in Self.sizes {
            try await Self.shoot(await Self.host(.overview, width: w, height: h, attention: [Self.question]), "inbox-\(n)")
            try await Self.shoot(await Self.host(.overview, width: w, height: h, quiet: true), "inbox-empty-\(n)")
        }
    }

    @Test func terminalBanner() async throws {
        for (n, w, h) in Self.sizes {
            try await Self.shoot(await Self.host(.project(F.walkie.id), width: w, height: h), "terminal-banner-\(n)")
        }
    }

    /// A busy afternoon: two jobs running (one riding along), three waiting for different reasons,
    /// three booted simulators (slim and stock) and some finished jobs.
    static func busyQueue() -> SystemSnapshot {
        var s = AppAtRestPerfTests.system(0.4)
        s.memoryUsedBytes = 17 << 30
        let now = Date()
        let gib: UInt64 = 1 << 30
        s.heavyJobs = [
            HeavyJob(id: "r1", kind: .xcodebuild, command: "xcodebuild test -scheme Bible -only-testing:BibleReaderTests",
                     sessionID: "b-reader", phase: .running, startedAt: now.addingTimeInterval(-250), weight: .standard,
                     reservedBytes: 4 * gib, typicalSeconds: 420),
            HeavyJob(id: "r2", kind: .swiftBuild, command: "swift build --target TennisCore", sessionID: "t-gameplay", phase: .running,
                     startedAt: now.addingTimeInterval(-12), weight: .light, reservedBytes: 2 * gib, typicalSeconds: 25, rodeAlong: true),
            HeavyJob(id: "q1", kind: .archive, command: "xcodebuild archive -scheme Mow", sessionID: "extra2", phase: .queued,
                     startedAt: now.addingTimeInterval(-540), weight: .exclusive, reservedBytes: 8 * gib, typicalSeconds: 900,
                     estimatedStartAt: now.addingTimeInterval(180), estimateUnknownJobs: 0,
                     waitReason: "Runs alone: waiting for 2 running jobs to end"),
            HeavyJob(id: "q2", kind: .xcodebuild, command: "xcodebuild build -scheme Relay", sessionID: "w-ring", phase: .queued,
                     startedAt: now.addingTimeInterval(-200), weight: .standard, reservedBytes: 4 * gib,
                     estimatedStartAt: now.addingTimeInterval(1080), estimateUnknownJobs: 1,
                     waitReason: "Waiting for memory: needs about 4 GB"),
            HeavyJob(id: "q3", kind: .other, command: "jobboard: npm run build", sessionID: "extra3", phase: .queued,
                     startedAt: now.addingTimeInterval(-30), weight: .standard, reservedBytes: 4 * gib,
                     estimatedStartAt: now.addingTimeInterval(1200), estimateUnknownJobs: 1,
                     waitReason: "In line behind 2; the pool is full (2 of 2 running)"),
        ]
        s.devices = [
            DeviceLease(id: "U1", platform: .ios, name: "iPhone 17 Pro", holderSessionID: "b-reader", simMode: "slim", memoryBytes: 820 << 20),
            DeviceLease(id: "U2", platform: .ios, name: "iPad mini", holderSessionID: "t-gameplay", simMode: "slim", memoryBytes: 790 << 20),
            DeviceLease(id: "U3", platform: .ios, name: "iPhone Duo", holderSessionID: "extra1", simMode: "stock", memoryBytes: 2700 << 20),
        ]
        s.maxDevices = 5
        s.recentHeavyJobs = [
            FinishedHeavyJob(id: "f1", kind: .swiftBuild, command: "swift test --filter SweepTests", sessionID: "t-gameplay",
                             startedAt: now.addingTimeInterval(-400), endedAt: now.addingTimeInterval(-380), waitedSeconds: 2, weight: .light),
            FinishedHeavyJob(id: "f2", kind: .xcodebuild, command: "xcodebuild build -scheme Bible", sessionID: "b-reader",
                             startedAt: now.addingTimeInterval(-1300), endedAt: now.addingTimeInterval(-900), waitedSeconds: 640, weight: .standard),
            FinishedHeavyJob(id: "f3", kind: .swiftBuild, command: "swiftc -typecheck Sources/Map/*.swift", sessionID: "extra2",
                             startedAt: now.addingTimeInterval(-1500), endedAt: now.addingTimeInterval(-1495), weight: .light),
        ]
        return s
    }

    @Test func buildQueue() async throws {
        for (n, w, h) in Self.sizes {
            try await Self.shoot(await Self.host(.builds, width: w, height: h, system: Self.busyQueue()), "build-queue-\(n)")
        }
        try await Self.shoot(await Self.host(.overview, width: 1800, height: 1000, system: Self.busyQueue()), "overview-builds-wide")
    }

    @Test func buildQueueIdle() async throws {
        try await Self.shoot(await Self.host(.builds, width: 1100, height: 760), "build-queue-idle")
    }

    /// One slim simulator using 1.0 GB of an 8.4 GB budget, simslim installed: the Devices header's
    /// longest state.
    static func oneDevice() -> SystemSnapshot {
        var s = AppAtRestPerfTests.system(0.2)
        s.devices = [DeviceLease(id: "U1", platform: .ios, name: "shop-iPhone", holderSessionID: "b-reader",
                                 simMode: "slim", memoryBytes: 1_073_741_824)]
        s.maxDevices = 5
        s.simslimInstalled = true
        s.devicesMemoryBytes = 1_073_741_824
        s.deviceMemoryBudgetBytes = 9_019_431_321
        return s
    }

    /// An agent's terminal with the Devices panel open, at a narrow, a medium and a wide window. Then
    /// every panel and Devices tab at its minimum width (zoomed to 175% like the owner's) and at its
    /// default width.
    @Test func terminalWithPanel() async throws {
        let defaults = UserDefaults.standard
        defaults.set(1.75, forKey: "deviceZoom")
        defer { defaults.removeObject(forKey: "deviceZoom"); defaults.removeObject(forKey: "panelWidths") }
        func shoot(_ name: String, width: CGFloat, height: CGFloat, panel: SidePanel, tab: DevicesTab = .live) async throws {
            let h = await Self.host(.project(F.bible.id), width: width, height: height, agent: "b-reader",
                                    system: Self.oneDevice()) { m in
                m.panels[F.bible.id] = panel
                m.deviceTabs[F.bible.id] = tab
            }
            try await Self.shoot(h, name)
        }
        for (n, w, h) in [("narrow", 1100.0, 760.0), ("medium", 1440, 900), ("wide", 1800, 1000)] {
            try await shoot("panel-terminal-\(n)", width: w, height: h, panel: .devices)
        }
        // Every panel and tab dragged to its narrowest, then at its default width.
        for (label, stored) in [("min", ["devices": 0.0, "board": 0, "context": 0, "browser": 0]), ("default", [:])] {
            defaults.set(stored, forKey: "panelWidths")
            for tab in DevicesTab.allCases {
                try await shoot("panel-devices-\(tab.rawValue)-\(label)", width: 1440, height: 900, panel: .devices, tab: tab)
            }
            for panel in [SidePanel.board, .context, .browser] {
                try await shoot("panel-\(panel.rawValue)-\(label)", width: 1440, height: 900, panel: panel)
            }
        }
    }

    @Test func usageLoading() async throws {
        try await Self.shoot(await Self.host(.usage, width: 1800, height: 1000), "usage-loading-wide")
    }

    /// The whole window one black at Solid and at 0.7: Overview, an agent's terminal and an agent in
    /// the Reader. The host's gray stands in for the desktop, so at 0.7 every region shows it evenly.
    @Test func pureBlack() async throws {
        guard Self.dir != nil else { return }
        let d = UserDefaults.standard
        let saved = d.object(forKey: GlassSettings.key)
        defer { if let saved { d.set(saved, forKey: GlassSettings.key) } else { d.removeObject(forKey: GlassSettings.key) } }
        for t in [0.0, 0.7] {
            d.set(t, forKey: GlassSettings.key)
            let label = "black-\(Int(t * 100))"
            try await Self.shoot(await Self.host(.overview, width: 1440, height: 900), label + "-overview")
            try await Self.shoot(await Self.host(.project(F.bible.id), width: 1440, height: 900, agent: "b-reader"),
                                 label + "-terminal")
            try await Self.shoot(await Self.host(.project(F.bible.id), width: 1440, height: 900, agent: "b-reader") { m in
                if var s = m.store.session("b-reader") { s.chatMode = true; m.store.apply(.sessionUpserted(s)) }
            }, label + "-reader")
        }
    }
}

@MainActor
@Suite struct LookLogicTests {
    @Test func panelHeaderWrapsWhenTabsAndToolsDontFit() {
        #expect(TabsAndTools.fitsOnOneRow([200, 180], spacing: 8, in: 400))
        #expect(!TabsAndTools.fitsOnOneRow([200, 180], spacing: 8, in: 380))
        #expect(TabsAndTools.fitsOnOneRow([200, 180], spacing: 8, in: nil))
    }

    @Test func zoomNeverMakesATileWiderThanThePanel() {
        #expect(DevicesPanel.zoomed(1.75, tileWidth: 186, area: 290) < 1.75)
        #expect(DevicesPanel.zoomed(1.75, tileWidth: 186, area: 290) * 186 <= 290 - 8)
        #expect(DevicesPanel.zoomed(1, tileWidth: 186, area: 600) == 1)
        #expect(DevicesPanel.zoomed(1.5, tileWidth: 186, area: 0) == 1.5)
    }
}
