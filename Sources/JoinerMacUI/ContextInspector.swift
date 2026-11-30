import SwiftUI
import JoinerProtocol

/// How fast an account window is being used: used% divided by the elapsed share of the window.
/// Only known when the reset time is known.
enum UsagePace {
    static func windowSeconds(_ label: String) -> TimeInterval? {
        switch label {
        case "5h": 5 * 3600
        case "weekly", "7d": 7 * 86400
        default: nil
        }
    }

    /// Projected fraction at reset (can exceed 1), or nil when it cannot be computed.
    static func projectedFraction(_ u: UsageSnapshot, now: Date = .now) -> Double? {
        guard let f = u.fraction, let reset = u.resetsAt, let window = windowSeconds(u.windowLabel) else { return nil }
        let elapsed = window - reset.timeIntervalSince(now)
        let share = elapsed / window
        guard share > 0.02, share <= 1.0 else { return nil }
        return f / share
    }

    static func projectionText(_ u: UsageSnapshot, now: Date = .now) -> String? {
        projectedFraction(u, now: now).map { "\(min(999, Int(($0 * 100).rounded())))% by reset" }
    }

    static func color(_ f: Double) -> Color { f >= 0.8 ? JC.amber : (f >= 0.5 ? JC.blue : JC.green) }
}

func tokenText(_ n: Int) -> String {
    n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : (n >= 1000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)")
}

/// A thin horizontal bar made of colored segments (fractions of the whole).
struct SegmentBar: View {
    var segments: [(Double, Color)]
    var height: CGFloat = 6
    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(segments.indices, id: \.self) { i in
                    segments[i].1.frame(width: max(0, geo.size.width * min(1, segments[i].0)))
                }
                Spacer(minLength: 0)
            }
            .frame(width: geo.size.width, alignment: .leading)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: height / 2))
        }
        .frame(height: height)
    }
}

/// Window bar for an account: used share, plus a faded segment up to the projected share.
struct UsageWindowRow: View {
    let title: String
    let usage: UsageSnapshot
    var showProjection = true

    var body: some View {
        let f = usage.fraction
        VStack(alignment: .leading, spacing: JC.z(6)) {
            HStack {
                Text(title).font(JC.ui(JC.Size.bodySmall))
                Spacer()
                if let f {
                    Text("\(Int((f * 100).rounded()))%" + (usage.resetsAt.map { " · resets \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
                        .font(JC.ui(JC.Size.bodySmall))
                } else {
                    Text("unknown").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                }
            }
            if let f {
                let proj = showProjection ? UsagePace.projectedFraction(usage) : nil
                SegmentBar(segments: [(f, UsagePace.color(f)),
                                      (max(0, min(1, proj ?? f) - f), UsagePace.color(f).opacity(0.3))])
                if let proj, let text = UsagePace.projectionText(usage) {
                    Text("At this pace: \(text).").font(JC.ui(JC.Size.label))
                        .foregroundStyle(proj >= 1 ? JC.amberText : JC.secondary)
                }
            }
        }
    }
}

/// Context, cache and account numbers for one session (SidePanel.context).
struct ContextInspector: View {
    let session: Session
    @Environment(AppModel.self) private var model
    @State private var stack: InstructionStack?
    @State private var actionNote: String?
    @State private var confirmClear = false

    var body: some View {
        let m = model.store.live(session.id).metrics
        ScrollView {
            VStack(alignment: .leading, spacing: JC.z(18)) {
                header(m)
                if let p = m?.contextPercent, p >= 85 { warning(p) }
                ring(m)
                composition(m)
                compactions(m)
                modelSection
                account
                actions
            }
            .padding(JC.z(18))
            // Content takes the panel's width, never its own: wider content would center and spill
            // past both edges of the card.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.white.opacity(0.025))
        .task(id: session.id) { await loadStack() }
        .confirmationDialog("Clear \(model.displayTitle(session))?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear conversation", role: .destructive) { run(.clear) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The agent forgets this conversation. Files stay as they are.")
        }
    }

    // MARK: Sections

    private func header(_ m: SessionMetrics?) -> some View {
        HStack {
            Text("Context").font(JC.ui(JC.Size.heading, weight: .semibold))
            Spacer()
            Text([model.displayTitle(session), m?.model].compactMap { $0 }.joined(separator: " · "))
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).lineLimit(1)
            Button {
                withAnimation(.smooth(duration: 0.25)) { model.panels[session.projectID] = nil }
            } label: {
                Image(systemName: "xmark").font(JC.ui(JC.Size.tiny, weight: .bold)).foregroundStyle(JC.secondary)
                    .frame(width: JC.z(22), height: JC.z(22)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Close").accessibilityLabel("Close context panel")
            .keyboardShortcut(.cancelAction)
        }
    }

    private func warning(_ p: Double) -> some View {
        HStack(spacing: JC.z(10)) {
            Text("Context at \(Int(p.rounded()))%. Compacting now keeps the next turns fast and cached.")
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.amberCode).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Compact now") { run(.compact) }
                .buttonStyle(RectButtonStyle(kind: .primary, height: 28, radius: JC.Radius.row))
        }
        .padding(JC.z(10))
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.amber.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(JC.amber.opacity(0.28), lineWidth: 1))
    }

    private func ring(_ m: SessionMetrics?) -> some View {
        HStack(spacing: JC.z(18)) {
            let pct = m?.contextPercent
            ZStack {
                Circle().stroke(Color.white.opacity(0.10), lineWidth: 9)
                Circle().trim(from: 0, to: min(1, (pct ?? 0) / 100))
                    .stroke((pct ?? 0) >= 85 ? JC.amber : JC.blue, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 1) {
                    Text(pct.map { "\(Int($0.rounded()))%" } ?? "n/a").font(JC.ui(JC.Size.numeral, weight: .bold))
                    if let t = m?.contextTokens, let w = m?.contextWindow {
                        Text("\(tokenText(t)) of \(tokenText(w))").font(JC.ui(JC.Size.micro)).foregroundStyle(JC.secondary)
                    }
                }
            }
            .frame(width: JC.z(112), height: JC.z(112))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(pct.map { "\(Int($0.rounded())) percent of context used" } ?? "Context use unknown")

            VStack(spacing: JC.z(8)) {
                statRow("Cache hit", m?.cacheHitPercent.map { "\(Int($0.rounded()))%" } ?? "n/a",
                        color: (m?.cacheHitPercent ?? 0) >= 80 ? JC.greenText : nil, bold: true)
                HStack {
                    Text("Cache warm for").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                    Spacer()
                    CacheCountdown(lastRequestAt: m?.lastRequestAt, ttl: m?.cacheTTLSeconds)
                }
                statRow("Session cost", m?.costUSD.map { String(format: "$%.2f", $0) } ?? "n/a")
                statRow("Effort", m?.effort ?? "n/a")
            }
        }
    }

    private func statRow(_ label: String, _ value: String, color: Color? = nil, bold: Bool = false) -> some View {
        HStack {
            Text(label).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
            Spacer()
            Text(value).font(JC.ui(JC.Size.bodySmall, weight: bold ? .semibold : .regular)).foregroundStyle(color ?? Color.primary)
        }
    }

    @ViewBuilder
    private func composition(_ m: SessionMetrics?) -> some View {
        if let total = m?.contextTokens, total > 0 {
            let instr = min(total, stack?.launchTokens ?? 0)
            let convo = max(0, total - instr)
            VStack(alignment: .leading, spacing: JC.z(8)) {
                HStack {
                    SectionLabel("What fills it")
                    Spacer()
                    Text("estimate").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
                SegmentBar(segments: [(Double(instr) / Double(total), JC.blue), (Double(convo) / Double(total), JC.amber)])
                if instr > 0 { legend("Instructions", JC.blue, tokenText(instr)) }
                legend("Conversation and the rest", JC.amber, tokenText(convo))
            }
        }
    }

    private func legend(_ name: String, _ color: Color, _ value: String) -> some View {
        HStack {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(name).font(JC.ui(JC.Size.bodySmall))
            Spacer()
            Text(value).font(JC.mono(JC.Size.small))
        }
    }

    @ViewBuilder
    private func compactions(_ m: SessionMetrics?) -> some View {
        let list = m?.compactions ?? []
        VStack(alignment: .leading, spacing: JC.z(8)) {
            SectionLabel("Compactions")
            if list.isEmpty {
                Text("None yet.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            } else {
                CompactionSparkline(events: list, current: m?.contextPercent)
                    .frame(height: JC.z(54))
                ForEach(Array(list.suffix(4).reversed().enumerated()), id: \.offset) { _, e in
                    HStack {
                        Text("\(e.trigger.rawValue) \(e.at.formatted(date: .omitted, time: .shortened))")
                            .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                        Spacer()
                        if let b = e.beforePercent, let a = e.afterPercent {
                            Text("\(Int(b.rounded()))% \u{2192} \(Int(a.rounded()))%").font(JC.mono(JC.Size.small))
                        }
                    }
                }
            }
        }
    }

    /// Model and effort for this agent. A change restarts it once it's idle.
    @ViewBuilder private var modelSection: some View {
        let h = model.harness(session.harnessID)
        if !(h?.models ?? []).isEmpty || !(h?.effortLevels ?? []).isEmpty {
            VStack(alignment: .leading, spacing: JC.z(10)) {
                SectionLabel("Model")
                let pickers = ModelEffortPickers(
                    harness: h,
                    model: Binding(get: { session.model }, set: { model.setModel(of: session, model: $0, effort: session.effort) }),
                    effort: Binding(get: { session.effort }, set: { model.setModel(of: session, model: session.model, effort: $0) }))
                // Side by side when they fit, stacked in a narrow panel: the pickers never shrink, so
                // a row too wide for the panel would push the panel's content past its edges.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: JC.z(12)) { pickers; Spacer(minLength: 0) }
                    VStack(alignment: .leading, spacing: JC.z(8)) { pickers }
                }
                .font(JC.ui(JC.Size.bodySmall))
                if session.restartPending == true {
                    Text("Restarts with the new choice once it's idle.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var account: some View {
        if let a = model.store.account(session.accountID), a.usage != nil || a.weeklyUsage != nil {
            VStack(alignment: .leading, spacing: JC.z(10)) {
                SectionLabel("Account · \(a.label)")
                if let u = a.usage { UsageWindowRow(title: u.windowLabel == "5h" ? "5 hour window" : u.windowLabel, usage: u) }
                if let w = a.weeklyUsage { UsageWindowRow(title: "Weekly", usage: w) }
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            if let actionNote { Text(actionNote).font(JC.ui(JC.Size.label)).foregroundStyle(JC.amberText) }
            // One row, or two when the panel is too narrow for four: a label never wraps inside its button.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: JC.z(6)) { compactAndFork; handOffAndClear }
                VStack(alignment: .leading, spacing: JC.z(6)) {
                    HStack(spacing: JC.z(6)) { compactAndFork }
                    HStack(spacing: JC.z(6)) { handOffAndClear }
                }
            }
            .buttonStyle(RectButtonStyle(kind: .plain, height: 30, radius: JC.Radius.row))
        }
    }

    @ViewBuilder private var compactAndFork: some View {
        Button("Compact") { run(.compact) }.fixedSize()
        Button("Fork") { run(.fork) }.fixedSize()
    }

    @ViewBuilder private var handOffAndClear: some View {
        Button("Hand off") { run(.handOff) }.fixedSize()
        Button("Clear") { confirmClear = true }.fixedSize()
    }

    // MARK: Work

    private func run(_ action: SessionAction) {
        actionNote = nil
        Task {
            do { _ = try await model.store.request(.sessionAction(sessionID: session.id, action: action)) }
            catch { actionNote = error.localizedDescription }
        }
    }

    private func loadStack() async {
        stack = nil
        let s = session
        stack = try? await model.store.request(.instructionStack(projectID: s.projectID, harnessID: s.harnessID,
                                                                 accountID: s.accountID), as: InstructionStack.self)
    }
}

/// "41:12" until the prompt cache expires, then "cold". The system draws the countdown (no timer
/// in the app); one sleep until the expiry switches it to "cold".
struct CacheCountdown: View {
    let lastRequestAt: Date?
    let ttl: Int?
    @State private var expired: Date?

    var body: some View {
        if let last = lastRequestAt, let ttl {
            let expires = last.addingTimeInterval(TimeInterval(ttl))
            Group {
                if expires <= .now || expired == expires {
                    Text("cold").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                } else {
                    Text(timerInterval: min(Date.now, expires)...expires, countsDown: true).font(JC.mono(JC.Size.bodySmall))
                }
            }
            .task(id: expires) {
                let left = expires.timeIntervalSinceNow
                if left > 0 { try? await Task.sleep(for: .seconds(left)) }
                if !Task.isCancelled { expired = expires }
            }
        } else {
            Text("n/a").font(JC.ui(JC.Size.bodySmall))
        }
    }
}

/// Context use across compactions: climbs to the before value, drops to the after value.
struct CompactionSparkline: View {
    let events: [CompactionEvent]
    let current: Double?

    var body: some View {
        Canvas { ctx, size in
            var pts: [Double] = []
            var marks: [Int] = []
            for e in events {
                if let b = e.beforePercent { pts.append(b) }
                marks.append(pts.count)
                if let a = e.afterPercent { pts.append(a) }
            }
            if let current { pts.append(current) }
            guard pts.count > 1 else { return }
            let step = size.width / CGFloat(pts.count - 1)
            func y(_ v: Double) -> CGFloat { size.height - 4 - CGFloat(min(100, max(0, v)) / 100) * (size.height - 8) }
            var path = Path()
            for (i, v) in pts.enumerated() {
                let p = CGPoint(x: CGFloat(i) * step, y: y(v))
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            ctx.stroke(path, with: .color(JC.blue), lineWidth: 2)
            for i in marks where i < pts.count {
                var l = Path()
                l.move(to: CGPoint(x: CGFloat(i) * step, y: 2)); l.addLine(to: CGPoint(x: CGFloat(i) * step, y: size.height - 2))
                ctx.stroke(l, with: .color(.white.opacity(0.25)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .accessibilityLabel("Context use across \(events.count) compactions")
    }
}
