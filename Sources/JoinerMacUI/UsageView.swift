import SwiftUI
import Charts
import JoinerProtocol
import JoinerCore

/// Where agents' tokens went: a range picker, a headline row, units per day by model, then compact
/// tables by model, role, project and context size, the top sessions and usage-limit stops. The
/// daemon builds the report from its usage ledger; the view asks on appear and when the range changes,
/// and does nothing while closed.
struct UsageView: View {
    @Environment(AppModel.self) private var model
    @State private var range: UsageRange = .week
    @State private var report: UsageReport?
    @State private var failure: String?
    @State private var loading = false

    @MainActor private static var maxWidth: CGFloat { JC.Width.page }
    private static let gutter: CGFloat = 28

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                content
            }
            .frame(maxWidth: Self.maxWidth, alignment: .leading)
            .padding(EdgeInsets(top: 26, leading: Self.gutter, bottom: 28, trailing: Self.gutter))
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .task(id: range) { await load() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("Usage").pageTitle()
            // The first load shows the report's shape below; a reload of one already shown spins here.
            if loading, report != nil {
                JCSpinner(size: 12).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            }
            Spacer(minLength: 8)
            JCSegmented(items: UsageRange.allCases.map { JCSegment(value: $0, title: $0.label) }, selection: range) { range = $0 }
                .accessibilityLabel("Range")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let failure {
            Text(failure).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
        } else if let r = report {
            if let note = r.note { Text(note).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary) }
            if r.totals.tokens.requests == 0 && r.limitStops.isEmpty {
                Text("No agent usage recorded in this range.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
            } else {
                let sessions = model.store.sessions
                UsageReportBody(report: r, isLive: { id in sessions.contains { $0.id == id } }) { id in
                    if let s = model.store.sessions.first(where: { $0.id == id }) { model.pick(s) }
                }
            }
        } else {
            // First load: the shape of the report, not a blank page.
            VStack(alignment: .leading, spacing: JC.Space.xl) {
                HStack(spacing: JC.Space.xl) { ForEach(0..<4, id: \.self) { _ in SkeletonBar(width: 120, height: 34, radius: JC.Radius.row) } }
                SkeletonBar(height: 160, radius: JC.Radius.card)
                SkeletonRows(rows: 5)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        let req = range.request(now: Date())
        do {
            let r = try await model.store.request(.usageReport(req), as: UsageReport.self, timeout: .seconds(15))
            if Task.isCancelled { return }
            report = r; failure = nil
        } catch {
            if Task.isCancelled { return }
            report = nil
            failure = "Usage isn't available: \(error.localizedDescription)"
        }
    }
}

/// The report itself, below the header: headline, chart, tables and footnote. It takes the two
/// things it needs from the app as closures, so it renders without `AppModel`.
struct UsageReportBody: View {
    let report: UsageReport
    /// The session still exists (its row opens it).
    let isLive: (SessionID) -> Bool
    let open: (SessionID) -> Void

    var body: some View {
        let r = report
        VStack(alignment: .leading, spacing: 28) {
            UsageHeadline(report: r)
            UsageDayChart(report: r)
            UsageSection("By model") {
                UsageTable(rows: r.models, total: r.totals.units, dot: { UsageModelColor.color(for: $0.label) })
            }
            HStack(alignment: .top, spacing: 40) {
                UsageSection("By role") { UsageTable(rows: r.roles, total: r.totals.units) }
                UsageSection("Context size") { UsageBandTable(bands: r.bands, total: r.totals.units, compactions: r.compactions) }
            }
            UsageSection("By project") { UsageTable(rows: r.projects, total: r.totals.units) }
            if !r.topSessions.isEmpty {
                UsageSection("Top sessions") { UsageSessionTable(rows: r.topSessions, isLive: isLive, open: open) }
            }
            UsageSection("Limit stops") { UsageLimitList(report: r) }
            UsageFootnote(report: r)
        }
    }
}

enum UsageRange: String, CaseIterable, Identifiable {
    case today, week, month
    var id: String { rawValue }
    var label: String {
        switch self {
        case .today: "Today"
        case .week: "7 days"
        case .month: "30 days"
        }
    }

    func request(now: Date, calendar: Calendar = .current) -> UsageReportRequest {
        let back = switch self { case .today: 0; case .week: 6; case .month: 29 }
        let today = calendar.startOfDay(for: now)
        let from = calendar.date(byAdding: .day, value: -back, to: today) ?? today
        return UsageReportRequest(from: from, to: now, timeZoneID: calendar.timeZone.identifier)
    }
}

// MARK: Formatting

enum UsageFormat {
    static func tokens(_ n: Int) -> String {
        let d = Double(n)
        switch d {
        case 1e9...: return String(format: "%.2fB", d / 1e9)
        case 1e6...: return String(format: d >= 1e8 ? "%.0fM" : "%.1fM", d / 1e6)
        case 1e3...: return String(format: d >= 1e5 ? "%.0fk" : "%.1fk", d / 1e3)
        default: return "\(n)"
        }
    }

    static func units(_ u: Double) -> String {
        if u >= 1000 { return u.formatted(.number.precision(.fractionLength(0))) }
        if u >= 10 { return String(format: "%.1f", u) }
        return String(format: "%.2f", u)
    }

    static func count(_ n: Int) -> String { n.formatted(.number) }

    static func percent(_ f: Double?) -> String {
        guard let f else { return "-" }
        if f > 0 && f < 0.01 { return "<1%" }
        return String(format: "%.0f%%", f * 100)
    }

    static func duration(_ s: Double) -> String {
        let m = Int(s / 60)
        if m < 60 { return "\(m)m" }
        return "\(m / 60)h \(m % 60)m"
    }
}

/// One accent per model family, the same in the chart and every table.
enum UsageModelColor {
    static func color(for label: String) -> Color {
        let l = label.lowercased()
        if l.contains("fable") { return JC.claude }
        if l.contains("opus") { return JC.blue }
        if l.contains("sonnet") { return JC.green }
        if l.contains("haiku") { return JC.amber }
        return JC.idle
    }
}

// MARK: Pieces

private struct UsageSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title)
            content
        }
    }
}

private struct UsageHeadline: View {
    let report: UsageReport
    var body: some View {
        let t = report.totals
        HStack(alignment: .top, spacing: 44) {
            stat(UsageFormat.count(t.tokens.requests), "Requests", note: UsageFormat.tokens(t.tokens.total) + " tokens")
            stat(UsageFormat.units(t.units), "Units", note: "list-price equivalent, not your bill")
            stat(UsageFormat.percent(t.tokens.cacheHitRate), "Cache hit rate", note: "of context read from cache")
            stat(UsageFormat.percent(report.unitsAbove300kShare), "Above 300k context", note: "share of units")
        }
    }

    private func stat(_ value: String, _ label: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(JC.ui(JC.Size.display, weight: .semibold)).monospacedDigit()
            Text(label).font(JC.ui(JC.Size.small, weight: .medium)).foregroundStyle(JC.secondaryStrong)
            Text(note).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
        }
    }
}

private struct UsageDayChart: View {
    let report: UsageReport

    private struct Point: Identifiable {
        var id: String
        var day: Date
        var model: String
        var units: Double
    }

    var body: some View {
        let points = report.days.flatMap { d in
            d.models.map { Point(id: d.id + $0.id, day: d.start, model: $0.label, units: $0.units) }
        }
        // Domain ordered by total units so the biggest model sits at the bottom of each bar.
        let models = report.models.map(\.label)
        UsageSection("Units per day") {
            Chart(points) { p in
                BarMark(x: .value("Day", p.day, unit: .day), y: .value("Units", p.units))
                    .foregroundStyle(by: .value("Model", p.model))
            }
            .chartForegroundStyleScale(domain: models, range: models.map(UsageModelColor.color(for:)))
            .chartLegend(position: .top, alignment: .leading, spacing: 10)
            .chartXScale(domain: (report.days.first?.start ?? report.from)...(report.days.last.map { $0.start.addingTimeInterval(86_400) } ?? report.to))
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: report.days.count > 10 ? 5 : 1)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(JC.Fill.hairline)
                    AxisValueLabel()
                }
            }
            .font(JC.ui(JC.Size.caption))
            .frame(height: 180)
        }
    }
}

/// Label, requests, tokens, units and share of units, numbers right-aligned.
private struct UsageTable: View {
    let rows: [UsageRow]
    let total: Double
    var dot: ((UsageRow) -> Color)? = nil

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 6) {
            GridRow {
                Text("")
                head("Requests"); head("Tokens"); head("Units"); head("Share")
            }
            ForEach(rows) { r in
                GridRow {
                    HStack(spacing: 7) {
                        if let dot { Circle().fill(dot(r)).frame(width: 7, height: 7) }
                        Text(r.label + (r.estimated == true ? " *" : "")).lineLimit(1)
                            .help(r.estimated == true ? "Not in the price table: priced as Opus." : "")
                    }
                    .font(JC.ui(JC.Size.bodySmall))
                    num(UsageFormat.count(r.tokens.requests))
                    num(UsageFormat.tokens(r.tokens.total))
                    num(UsageFormat.units(r.units))
                    num(UsageFormat.percent(total > 0 ? r.units / total : nil), secondary: true)
                }
            }
        }
    }
}

private struct UsageBandTable: View {
    let bands: [UsageBand]
    let total: Double
    let compactions: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 6) {
                GridRow {
                    Text("")
                    head("Requests"); head("Tokens"); head("Units"); head("Share")
                }
                ForEach(bands) { b in
                    GridRow {
                        Text(b.label).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
                        num(UsageFormat.count(b.tokens.requests))
                        num(UsageFormat.tokens(b.tokens.total))
                        num(UsageFormat.units(b.units))
                        num(UsageFormat.percent(total > 0 ? b.units / total : nil), secondary: true)
                    }
                }
            }
            Text(compactions == 1 ? "1 compaction" : "\(compactions) compactions")
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
        }
    }
}

private struct UsageSessionTable: View {
    let rows: [UsageSessionRow]
    let isLive: (SessionID) -> Bool
    let open: (SessionID) -> Void

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 6) {
            GridRow {
                Text(""); Text("")
                head("Requests"); head("Tokens"); head("Units"); head("Peak context")
            }
            ForEach(rows) { r in
                let live = isLive(r.id)
                GridRow {
                    Button { open(r.id) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.name).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
                                .foregroundStyle(live ? Color.primary : JC.secondaryStrong)
                            Text(([r.projectName, r.role == UsageRole.coordinator ? "coordinator" : nil].compactMap { $0 })
                                .joined(separator: " \u{00B7} "))
                                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!live)
                    .help(live ? "Open this agent" : "This agent was removed.")
                    HStack(spacing: 6) {
                        Circle().fill(UsageModelColor.color(for: r.model)).frame(width: 7, height: 7)
                        Text(r.model).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).lineLimit(1)
                    }
                    num(UsageFormat.count(r.tokens.requests))
                    num(UsageFormat.tokens(r.tokens.total))
                    num(UsageFormat.units(r.units))
                    num(UsageFormat.tokens(r.peakContext), secondary: true)
                }
            }
        }
    }
}

private struct UsageLimitList: View {
    let report: UsageReport

    var body: some View {
        let days = report.days.filter { $0.limitStops > 0 }
        if report.limitStops.isEmpty {
            Text("No agent stopped on a usage limit.").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 6) {
                    GridRow { Text(""); head("Stops"); head("Stalled") }
                    ForEach(days) { d in
                        GridRow {
                            Text(d.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())).font(JC.ui(JC.Size.bodySmall))
                            num(UsageFormat.count(d.limitStops))
                            num(UsageFormat.duration(d.stalledSeconds))
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(report.limitStops.prefix(8)) { s in
                        HStack(spacing: 8) {
                            Text(s.name).font(JC.ui(JC.Size.small)).lineLimit(1)
                            Text(s.at.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).monospacedDigit()
                            Text(s.endedAt.map { "stopped " + UsageFormat.duration($0.timeIntervalSince(s.at)) } ?? "still stopped")
                                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).monospacedDigit()
                        }
                    }
                }
            }
        }
    }
}

private struct UsageFootnote: View {
    let report: UsageReport
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let c = report.coverage { Text(c) }
            Text("Units are tokens at list price per million (prices of \(UsagePricing.pricesDate)). Cache writes count at 1.25x input for 5 minutes and 2x for 1 hour."
                 + (report.models.contains { $0.estimated == true } ? " Models marked * are priced as Opus." : ""))
        }
        .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor private func head(_ s: String) -> some View {
    Text(s).font(JC.ui(JC.Size.caption, weight: .medium)).foregroundStyle(JC.secondary).gridColumnAlignment(.trailing)
}

@MainActor private func num(_ s: String, secondary: Bool = false) -> some View {
    Text(s).font(JC.ui(JC.Size.bodySmall)).monospacedDigit().foregroundStyle(secondary ? JC.secondary : Color.primary)
}
