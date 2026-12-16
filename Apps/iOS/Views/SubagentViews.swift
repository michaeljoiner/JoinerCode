import SwiftUI
import JoinerProtocol
import JoinerCore

// Subagents the harness spawned inside an agent: a compact link on the agent screen, a list, and
// a read-only reader for each one's conversation.

/// "⑂ 2 running" under the agent header. Shown only when the agent has subagents.
struct SubagentsLink: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var session: Session
    var list: [Subagent]
    @State private var demoOpen = false

    var body: some View {
        let running = list.filter(\.isRunning).count
        NavigationLink {
            SubagentListView(sessionID: session.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch").font(.footnote.weight(.semibold))
                Text(running > 0 ? "\(running) subagent\(running == 1 ? "" : "s") running"
                                 : "\(list.count) subagent\(list.count == 1 ? "" : "s")")
                    .font(.footnote.weight(.medium))
                if running > 0, let a = list.last(where: \.isRunning)?.activity {
                    Text(a).font(.footnote).foregroundStyle(JC.text2).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(JC.text2)
            }
            .foregroundStyle(running > 0 ? JC.accent : JC.text2)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(JC.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .navigationDestination(isPresented: $demoOpen) { SubagentListView(sessionID: session.id) }
        .task { if model.demoSubagent != nil { demoOpen = true } }
    }
}

struct SubagentListView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var sessionID: SessionID
    @State private var demoPick: String?

    var body: some View {
        let list = computer?.store.subagents[sessionID] ?? []
        let running = list.filter(\.isRunning)
        let finished = list.filter { !$0.isRunning }.reversed()
        List {
            if !running.isEmpty {
                Section { ForEach(running) { row($0) } } header: { SectionLabel("Running") }
            }
            if !finished.isEmpty {
                Section { ForEach(Array(finished)) { row($0) } } header: { SectionLabel("Finished") }
            }
        }
        .hairlineList()
        .overlay {
            if list.isEmpty {
                Text("No subagents right now.").font(.subheadline).foregroundStyle(JC.text2)
            }
        }
        .background(JC.bg)
        .navigationTitle("Subagents")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(item: $demoPick) { SubagentReaderView(sessionID: sessionID, subagentID: $0) }
        .task {
            if let d = model.demoSubagent, d != "list" { model.demoSubagent = nil; demoPick = d }
            else if model.demoSubagent == "list" { model.demoSubagent = nil }
        }
    }

    private func row(_ a: Subagent) -> some View {
        NavigationLink {
            SubagentReaderView(sessionID: sessionID, subagentID: a.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                SubagentDot(state: a.state).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                VStack(alignment: .leading, spacing: 3) {
                    Text(a.title).font(.body).foregroundStyle(JC.text).lineLimit(2)
                    let meta = [a.kind.flatMap { $0 == "general-purpose" ? nil : $0 },
                                a.isRunning ? a.activity : Self.outcome(a)].compactMap { $0 }
                    if !meta.isEmpty {
                        Text(meta.joined(separator: " · ")).font(.footnote).foregroundStyle(JC.text2).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                SubagentElapsed(agent: a).font(.footnote).monospacedDigit().foregroundStyle(JC.text2)
            }
        }
        .hairlineRow()
        .accessibilityElement(children: .combine)
    }

    static func outcome(_ a: Subagent) -> String {
        let tools = a.toolCount == 1 ? "1 tool call" : "\(a.toolCount) tool calls"
        return a.state == .failed ? "Stopped · \(tools)" : tools
    }
}

/// A subagent's conversation, read-only. Refetches when the Mac says its turns changed.
struct SubagentReaderView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.scenePhase) private var scenePhase
    var sessionID: SessionID
    var subagentID: String
    @State private var readable: ReadableModel
    @State private var finding = false

    init(sessionID: SessionID, subagentID: String) {
        self.sessionID = sessionID
        self.subagentID = subagentID
        _readable = State(initialValue: ReadableModel(subagentID: subagentID))
    }

    var body: some View {
        let agent = computer?.store.subagents[sessionID]?.first { $0.id == subagentID }
        VStack(alignment: .leading, spacing: 10) {
            if let agent { header(agent) }
            if readable.available == false, let why = readable.reason {
                Text(why).font(.footnote).foregroundStyle(JC.text2)
            }
            ReadableView(readable: readable, attention: nil)
                .environment(\.imageGallery, readable.gallery)
        }
        .padding(.horizontal, 20)
        .background(JC.bg)
        .navigationTitle(agent?.kind.flatMap { $0 == "general-purpose" ? nil : $0 } ?? "Subagent")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if finding {
                ToolbarItem(placement: .principal) { ReadableFindField(readable: readable) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { withAnimation(.snappy) { finding = false } }.fontWeight(.semibold)
                }
            } else if readable.available == true {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { withAnimation(.snappy) { finding = true } } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Find in conversation")
                }
            }
        }
        .task(id: computer?.store.subagentTurnsRevision[sessionID + "/" + subagentID] ?? 0) {
            if let store = computer?.store { await readable.refresh(store: store, sessionID: sessionID) }
        }
        .task {
            // Keepalive for the Mac's 10 minute watch lease while this stays open; not a content poll.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(480))
                if !Task.isCancelled, let store = computer?.store { await readable.refresh(store: store, sessionID: sessionID) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let store = computer?.store { Task { await readable.refresh(store: store, sessionID: sessionID) } }
        }
    }

    private func header(_ a: Subagent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(a.title).font(.headline).foregroundStyle(JC.text).lineLimit(2)
            HStack(spacing: 6) {
                SubagentDot(state: a.state)
                Text(stateText(a)).font(.footnote).foregroundStyle(JC.text2)
                Text("·").font(.footnote).foregroundStyle(JC.text2)
                SubagentElapsed(agent: a).font(.footnote).monospacedDigit().foregroundStyle(JC.text2)
                Spacer(minLength: 6)
                Text("Read only").font(.caption2.weight(.medium)).foregroundStyle(JC.text2)
            }
        }
        .padding(.top, 4)
    }

    private func stateText(_ a: Subagent) -> String {
        switch a.state {
        case .running: a.activity ?? "Working"
        case .done: "Done"
        case .failed: "Stopped"
        }
    }
}

struct SubagentDot: View {
    var state: Subagent.State
    @State private var dim = false
    var body: some View {
        switch state {
        case .running:
            // An implicit repeating animation, run by the render server: no per-frame view updates.
            Circle().fill(JC.accent)
                .animation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                    $0.opacity(dim ? 0.55 : 1)
                }
                .frame(width: 7, height: 7)
                .onAppear { dim = true }
                .accessibilityLabel("Running")
        case .done: Circle().fill(QI.textMuted).frame(width: 7, height: 7).accessibilityLabel("Done")
        case .failed: Circle().fill(JC.red).frame(width: 7, height: 7).accessibilityLabel("Stopped")
        }
    }
}

/// "12s", "3m", "1h 4m" once finished; a running one counts up as a clock.
struct SubagentElapsed: View {
    var agent: Subagent
    var body: some View {
        if agent.isRunning {
            RunningElapsed(since: agent.startedAt)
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

/// The running label counts up as "0:12". The system draws the clock, so the app does no work per
/// second and nothing ticks while the screen is off.
struct RunningElapsed: View {
    let since: Date
    var body: some View {
        Text(timerInterval: since...Date.distantFuture, countsDown: false)
    }
}
