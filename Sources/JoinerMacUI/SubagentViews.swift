import AppKit
import SwiftUI
import JoinerProtocol
import JoinerCore

// Subagents the harness spawned inside a tab: a badge on the tab that drops down the list, and the
// subagent's conversation, read only, in the terminal's place until "Back".

/// "⑂ 3" on a tab: running subagents (or all of them, dimmed, when none run). Click drops down the list.
struct SubagentBadge: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let list: [Subagent]
    @State private var open = false

    var body: some View {
        let running = list.filter(\.isRunning).count
        Button { open.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.branch").font(JC.ui(JC.Size.micro, weight: .semibold))
                Text("\(running > 0 ? running : list.count)").font(JC.ui(JC.Size.footnote, weight: .semibold)).monospacedDigit()
                MenuIndicator()
            }
            .foregroundStyle(running > 0 ? JC.blueText : JC.secondary)
            .padding(.horizontal, 6).frame(height: 18)
            .background(Capsule().fill(open ? Color.white.opacity(0.14) : JC.Fill.control))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            SubagentList(session: session, list: list) { open = false }
        }
        .help(running > 0 ? "\(running) subagent\(running == 1 ? "" : "s") running. Click to see them." : "Subagents. Click to see them.")
        .accessibilityLabel(running > 0 ? "\(running) subagents running" : "\(list.count) subagents")
    }
}

/// A tab's subagents, running ones first: what each was asked to do, what it's doing now and for
/// how long. Picking one opens its conversation.
struct SubagentList: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let list: [Subagent]
    let dismiss: () -> Void

    var body: some View {
        let running = list.filter(\.isRunning).sorted { $0.startedAt < $1.startedAt }
        let finished = list.filter { !$0.isRunning }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if !running.isEmpty { section("Running", running) }
                if !finished.isEmpty {
                    if !running.isEmpty { Spacer().frame(height: 6) }
                    section("Finished", finished)
                }
            }
            .padding(8)
        }
        .scrollIndicators(.automatic)
        .frame(width: 400)
        .frame(maxHeight: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ title: String, _ agents: [Subagent]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(agents.count)").font(JC.ui(JC.Size.caption, weight: .medium)).foregroundStyle(JC.secondary)
                .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
            ForEach(agents) { a in
                SubagentListRow(agent: a, selected: model.viewingSubagent[session.id] == a.id) {
                    model.viewingSubagent[session.id] = a.id
                    dismiss()
                }
            }
        }
    }
}

private struct SubagentListRow: View {
    let agent: Subagent
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                SubagentStateDot(state: agent.state, size: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(agent.title).font(JC.ui(JC.Size.body, weight: selected ? .semibold : .medium)).lineLimit(1)
                        if let k = agent.kind, k != "general-purpose" {
                            Text(k).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(1).layoutPriority(-1)
                        }
                        Spacer(minLength: 6)
                        ElapsedText(agent: agent).font(JC.ui(JC.Size.caption)).monospacedDigit().foregroundStyle(JC.secondary)
                    }
                    Text(detail).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                }
            }
            .foregroundStyle(agent.isRunning || selected ? Color.primary : Color.primary.opacity(0.75))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
                .fill(selected ? JC.Fill.selected : (hover ? JC.Fill.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(agent.title)
    }

    private var detail: String {
        let tools = agent.toolCount == 1 ? "1 tool call" : "\(agent.toolCount) tool calls"
        switch agent.state {
        case .running: return agent.activity ?? tools
        case .done: return "Done · " + tools
        case .failed: return "Stopped · " + tools
        }
    }
}

struct SubagentStateDot: View {
    let state: Subagent.State
    var size: CGFloat = 6
    var body: some View {
        switch state {
        case .running:
            // A Core Animation pulse: the render server runs it, the app does nothing per frame.
            PulsingDot(color: NSColor(JC.blue)).frame(width: size, height: size)
        case .done: Circle().fill(JC.green.opacity(0.8)).frame(width: size, height: size)
        case .failed: Circle().fill(JC.red).frame(width: size, height: size)
        }
    }
}

/// "12s", "3m", "1h 4m". Ticks once a second only while the subagent runs.
struct ElapsedText: View {
    let agent: Subagent
    var body: some View {
        if agent.isRunning {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in Text(Self.format(ctx.date.timeIntervalSince(agent.startedAt))) }
        } else {
            Text(Self.format((agent.endedAt ?? agent.startedAt).timeIntervalSince(agent.startedAt)))
        }
    }

    static func format(_ s: TimeInterval) -> String {
        let n = max(0, Int(s))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return "\(n / 60)m" }
        return "\(n / 3600)h \(n % 3600 / 60)m"
    }
}

// MARK: Conversation

/// A subagent's conversation in place of the tab's terminal (`TranscriptView`). Read only.
struct SubagentTranscript: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let agent: Subagent
    @State private var feed: TranscriptFeed
    @State private var switching = false

    private var siblings: [Subagent] { model.store.live(session.id).subagents }

    init(session: Session, agent: Subagent) {
        self.session = session; self.agent = agent
        _feed = State(initialValue: TranscriptFeed(.subagent(session.id, agent.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            TranscriptView(feed: feed)
                .overlay {
                    if !agent.hasTranscript {
                        VStack(spacing: 6) {
                            Text(agent.activity ?? (agent.isRunning ? "Working" : "Finished"))
                                .font(JC.ui(JC.Size.body, weight: .medium))
                            Text("\(model.store.harness(session.harnessID)?.displayName ?? "This agent") doesn't share its subagents' conversations, only their status.")
                                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: 360)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.18))
                    }
                }
        }
        .id(agent.id)
        .task(id: "\(agent.id)#\(model.store.live(session.id).subagentTurnsRevision[agent.id] ?? 0)") {
            guard agent.hasTranscript else { return }
            await feed.refresh(store: model.store)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { model.viewingSubagent[session.id] = nil } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left").font(JC.ui(JC.Size.caption, weight: .semibold))
                    Text(model.displayTitle(session)).font(JC.ui(JC.Size.bodySmall))
                }
                .foregroundStyle(JC.secondaryStrong)
                .padding(.horizontal, 10).frame(height: 26)
                .background(Capsule().fill(JC.Fill.control))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .help("Back to the agent (Esc)")
            Button { switching.toggle() } label: {
                HStack(spacing: 7) {
                    SubagentStateDot(state: agent.state, size: 7)
                    Text(agent.title).font(JC.ui(JC.Size.body, weight: .semibold)).lineLimit(1)
                    if let k = agent.kind { Text(k).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1) }
                    if siblings.count > 1 {
                        MenuIndicator().foregroundStyle(JC.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(siblings.count < 2)
            .popover(isPresented: $switching, arrowEdge: .bottom) {
                SubagentList(session: session, list: siblings) { switching = false }
            }
            .help(siblings.count > 1 ? "Switch to another subagent" : agent.title)
            Spacer(minLength: 8)
            Text(stateText).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).monospacedDigit()
            Text("Read only").font(JC.ui(JC.Size.footnote, weight: .medium)).foregroundStyle(JC.secondary)
                .padding(.horizontal, 7).frame(height: 18)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        }
        .padding(.horizontal, 14).frame(height: 44)
        .background(Color.white.opacity(0.03))
    }

    private var stateText: String {
        let tools = agent.toolCount == 1 ? "1 tool call" : "\(agent.toolCount) tool calls"
        switch agent.state {
        case .running: return tools
        case .done: return "Done · " + tools
        case .failed: return "Stopped · " + tools
        }
    }
}

/// A dot whose opacity breathes, animated by Core Animation rather than redrawn by SwiftUI.
private struct PulsingDot: NSViewRepresentable {
    let color: NSColor

    func makeNSView(context: Context) -> DotView { DotView() }
    func updateNSView(_ v: DotView, context: Context) { v.dot.backgroundColor = color.cgColor }

    final class DotView: VisibleAnimationView {
        let dot = CALayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(dot)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            dot.frame = bounds
            dot.cornerRadius = min(bounds.width, bounds.height) / 2
            CATransaction.commit()
            updateAnimating()
        }
        override func stopAnimating() { dot.removeAnimation(forKey: "pulse") }
        override func startAnimating() {
            guard dot.animation(forKey: "pulse") == nil else { return }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1.0; a.toValue = 0.55
            a.duration = 1.0; a.autoreverses = true
            a.repeatCount = .infinity; a.isRemovedOnCompletion = false
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(a, forKey: "pulse")
        }
    }
}
