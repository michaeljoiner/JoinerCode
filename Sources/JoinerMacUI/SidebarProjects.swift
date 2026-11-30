import SwiftUI
import JoinerProtocol
import JoinerTerminal

// The sidebar's projects, each with its agents underneath (they used to be tabs over the terminal).
// One quiet line per row: a project is its icon and name; an agent is its harness logo, name and a
// state mark; running subagents hang under their agent. Counts, "+" and the fold chevron show on
// hover, so at rest the list is names and state. Drag a project's row to reorder projects, an
// agent's row to reorder agents within its project.

/// A project and, unfolded, its coordinator, agents, running subagents and (when selected) ended agents.
struct ProjectSection: View {
    @Environment(AppModel.self) private var model
    let project: Project
    /// Project reordering, owned by the sidebar; driven from the header row only.
    let onDrag: (DragGesture.Value) -> Void
    let onDragEnd: () -> Void

    @State private var hover = false
    @State private var showEnded = false
    /// Agents whose finished subagents are unfolded.
    @State private var openSubagents: Set<SessionID> = []
    // Agent reordering, as the tabs did it: the lifted row tracks the pointer, neighbors swap past halfway.
    @State private var dragging: SessionID?
    @State private var dragY: CGFloat = 0
    @State private var dragShift: CGFloat = 0
    @State private var rowHeights: [SessionID: CGFloat] = [:]

    static let indent: CGFloat = 24
    static let rowSpacing: CGFloat = 1

    private var selected: Bool { model.selection == .project(project.id) }
    /// Built once per change to this project's agents (`AppModel+Rows`), not filtered per body.
    private var agents: ProjectAgents { model.agents(in: project.id) }
    private var coordinator: Session? { agents.coordinator }
    private var workers: [Session] { agents.workers }
    private var live: [Session] { (coordinator.map { [$0] } ?? []) + workers }
    private var ended: [Session] { agents.ended }
    private var collapsed: Bool { model.collapsedProjects.contains(project.id) }
    private var hasChildren: Bool { !live.isEmpty || (selected && !ended.isEmpty) }
    private var current: Session? { selected && (model.pages[project.id] ?? .agents) == .agents ? model.currentSession(in: project.id) : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            header
            if !collapsed {
                if let c = coordinator { agentRow(c) }
                ForEach(workers) { s in
                    let lifted = dragging == s.id
                    agentRow(s)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeights[s.id] = $0 }
                        .background {
                            if lifted {
                                RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control)
                                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                            }
                        }
                        .offset(y: lifted ? dragY : 0)
                        .zIndex(lifted ? 1 : 0)
                        .transaction { if dragging == s.id { $0.animation = nil } }
                        .simultaneousGesture(agentReorder(s))
                }
                if selected && !ended.isEmpty { endedRows }
            }
        }
        .padding(.bottom, !collapsed && hasChildren ? 6 : 0)
    }

    // MARK: Project row

    private var header: some View {
        let badge = model.badge(for: project)
        let onProject = selected && current == nil
        return HStack(spacing: JC.z(9)) {
            ProjectTile(name: project.name, colorHex: project.colorHex, size: 20, radius: 6, rootPath: project.rootPath)
            Text(project.name).font(JC.ui(JC.Size.bodyLarge, weight: .medium))
                .foregroundStyle(Color.primary.opacity(selected || !live.isEmpty ? 0.95 : 0.6))
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if hover {
                if hasChildren || !live.isEmpty {
                    DisclosureChevron(open: !collapsed)
                        .frame(width: JC.z(18), height: JC.z(22)).contentShape(Rectangle())
                        .onTapGesture { toggleFold() }
                        .help(collapsed ? "Show agents" : "Hide agents")
                }
                Button { model.openLauncher(project: project.id) } label: {
                    Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(JC.secondaryStrong)
                        .frame(width: JC.z(22), height: JC.z(22)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("New agent in \(project.name)")
            } else if collapsed || live.isEmpty {
                // Folded, the row speaks for its agents; unfolded, each agent shows its own state.
                summary(badge)
            }
        }
        .padding(.leading, JC.z(6)).padding(.trailing, JC.z(4)).frame(height: JC.z(32))
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
            .fill(onProject ? JC.Fill.selected : (hover ? JC.Fill.hover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture { open() }
        .onHover { hover = $0 }
        .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global).onChanged(onDrag).onEnded { _ in onDragEnd() })
        .contextMenu {
            Button("New Agent…") { model.openLauncher(project: project.id) }
            Button(collapsed ? "Show Agents" : "Hide Agents") { toggleFold() }
            ProjectLaunchDefaultsMenu(project: project)
            ProjectBuildRoutingMenu(project: project)
            Divider()
            ForEach([HeaderTool.instructions, .history, .store]) { t in
                if t != .store || HeaderTool.showsStore(project.kind) { HeaderToolMenuItem(tool: t, project: project.id) }
            }
            Divider()
            Button("Remove Project", role: .destructive) { model.send(.removeProject(id: project.id)) }
                .disabled(!model.isDemo && !model.connection.isConnected)
        }
        .help(project.rootPath)
    }

    @ViewBuilder
    private func summary(_ b: ProjectBadge) -> some View {
        switch b {
        case .needsYou(let n):
            Text("\(n)").font(JC.ui(JC.Size.footnote, weight: .bold)).foregroundStyle(JC.amberInk)
                .frame(minWidth: JC.z(17), minHeight: JC.z(17)).background(Capsule().fill(JC.amber))
        case .working: AgentStateBadge(state: .working, size: 12)
        case .allDone: AgentStateBadge(state: .done, size: 12, quietDone: true)
        case .idle: EmptyView()
        }
    }

    /// Selects the project; a second click on the selected project folds or unfolds it.
    private func open() {
        if selected, model.pages[project.id] == nil, model.currentSession(in: project.id)?.state != .exited, !live.isEmpty {
            toggleFold()
            return
        }
        if collapsed { model.setCollapsed(project.id, false) }
        model.pages[project.id] = nil
        model.select(.project(project.id))
    }

    private func toggleFold() {
        withAnimation(.snappy(duration: 0.2)) { model.setCollapsed(project.id, !collapsed) }
    }

    // MARK: Agents

    /// The agent, its running subagents, and the finished ones behind one "N subagents" line.
    private func agentRow(_ s: Session) -> some View {
        let all = model.store.live(s.id).subagents
        let viewing = model.viewingSubagent[s.id]
        let running = all.filter { $0.isRunning }.sorted { $0.startedAt < $1.startedAt }
        let finished = all.filter { !$0.isRunning }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
        let unfolded = openSubagents.contains(s.id)
        // A finished subagent being viewed stays in sight with the list folded.
        let shownFinished = unfolded ? Array(finished.prefix(30)) : finished.filter { $0.id == viewing }
        return VStack(alignment: .leading, spacing: Self.rowSpacing) {
            SidebarAgentRow(session: s, project: project, selected: current?.id == s.id && viewing == nil)
            ForEach(running + shownFinished) { a in
                SidebarSubagentRow(agent: a, selected: current?.id == s.id && viewing == a.id) {
                    model.pick(s, subagent: a.id)
                }
            }
            if !finished.isEmpty {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if unfolded { openSubagents.remove(s.id) } else { openSubagents.insert(s.id) }
                    }
                } label: {
                    HStack(spacing: JC.z(6)) {
                        Image(systemName: "arrow.triangle.branch").font(JC.ui(JC.Size.micro, weight: .medium))
                        Text(unfolded ? "Hide finished" : "\(finished.count) finished")
                            .font(JC.ui(JC.Size.label))
                        DisclosureChevron(open: unfolded)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(JC.secondary)
                    .padding(.leading, Self.indent + 8).frame(height: JC.z(22))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(finished.count) finished subagent\(finished.count == 1 ? "" : "s")")
            }
        }
    }

    private func agentReorder(_ s: Session) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .onChanged { v in
                if dragging != s.id {
                    withAnimation(.snappy(duration: 0.15)) { dragging = s.id }
                    dragShift = 0
                }
                var order = workers.map(\.id)
                guard let i = order.firstIndex(of: s.id) else { return }
                let y = v.translation.height + dragShift
                let gap = Self.rowSpacing
                if y > 0, i + 1 < order.count, let h = rowHeights[order[i + 1]], y > h / 2 {
                    order.swapAt(i, i + 1); dragShift -= h + gap
                    withAnimation(.snappy(duration: 0.2)) { model.tabOrder[project.id] = order }
                } else if y < 0, i > 0, let h = rowHeights[order[i - 1]], -y > h / 2 {
                    order.swapAt(i, i - 1); dragShift += h + gap
                    withAnimation(.snappy(duration: 0.2)) { model.tabOrder[project.id] = order }
                }
                dragY = v.translation.height + dragShift
            }
            .onEnded { _ in
                withAnimation(.snappy(duration: 0.22)) { dragging = nil; dragY = 0 }
                dragShift = 0
                model.saveTabOrder()
            }
    }

    // MARK: Ended

    private var endedRows: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            Button { withAnimation(.snappy(duration: 0.2)) { showEnded.toggle() } } label: {
                HStack(spacing: JC.z(6)) {
                    Text("\(ended.count) ended").font(JC.ui(JC.Size.small))
                    DisclosureChevron(open: showEnded)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(JC.secondary)
                .padding(.leading, Self.indent).frame(height: JC.z(24))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showEnded {
                ForEach(ended.sorted { $0.updatedAt > $1.updatedAt }) { s in
                    SidebarAgentRow(session: s, project: project, selected: current?.id == s.id)
                }
            }
        }
    }
}

/// One agent: harness logo (the coordinator's compass), name, and what it's doing. Double-click or
/// "Rename…" edits the name in place; right-click has everything the tab menu had.
struct SidebarAgentRow: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let project: Project
    let selected: Bool
    @State private var hover = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        let editing = model.renamingSession == session.id
        let ended = session.state == .exited
        HStack(spacing: JC.z(8)) {
            Group {
                if session.isCoordinator {
                    Image(systemName: "safari").font(JC.ui(JC.Size.small, weight: .semibold)).foregroundStyle(JC.coordinatorTint)
                } else {
                    HarnessLogo(harnessID: session.harnessID, glyph: model.store.harness(session.harnessID)?.glyph ?? "terminal", size: 12)
                }
            }
            .frame(width: JC.z(14))
            .opacity(ended ? 0.5 : 1)
            if editing {
                TextField("Name", text: $draft)
                    .textFieldStyle(.plain).font(JC.ui(JC.Size.body))
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { model.renamingSession = nil }
                    .onChange(of: focused) { _, f in if !f { commit() } }
                    .onAppear { draft = model.displayTitle(session); focused = true }
            } else {
                Text(session.isCoordinator ? "Coordinator" : model.displayTitle(session))
                    .font(JC.ui(JC.Size.body, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(selected ? 1 : ended ? 0.45 : 0.78))
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if session.updateWaiting == true {
                Image(systemName: session.restartPending == true ? "clock.arrow.circlepath" : "arrow.up.circle.fill")
                    .font(JC.ui(JC.Size.tiny, weight: .semibold)).foregroundStyle(JC.green)
                    .help("A newer version is installed. Right-click › Restart to Update.")
            }
            // What the agent's terminal reports as progress (OSC 9;4); nothing when it reports none.
            TerminalProgressRing(sessionID: session.id, size: 12, tint: JC.blue)
            stateMark
        }
        .padding(.leading, ProjectSection.indent).padding(.trailing, JC.z(6)).frame(height: JC.z(28))
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
            .fill(selected ? JC.Fill.selected : (hover ? JC.Fill.hover : Color.clear)))
        .contentShape(Rectangle())
        // The single click selects at once; the double click runs alongside it instead of making the
        // single click wait out the double-click interval.
        .onTapGesture { model.pick(session) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.renamingSession = session.id })
        .onHover { hover = $0 }
        .contextMenu { AgentMenu(session: session, project: project) }
        .help(model.accountText(for: session) + " · " + session.stateLabelWithLimit
              + (session.titleSource == .auto && !session.isCoordinator ? " · Named automatically" : ""))
    }

    /// Only states worth a glance: running, waiting on you, finished, failed, held. Ready and ended say
    /// nothing (an ended agent is already dimmed).
    @ViewBuilder private var stateMark: some View {
        switch session.state {
        case .ready, .exited: EmptyView()
        default: AgentStateBadge(state: session.state, size: 11, quietDone: true)
        }
    }

    private func commit() {
        guard model.renamingSession == session.id else { return }
        model.renamingSession = nil
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != model.displayTitle(session) else { return }
        model.send(.renameSession(id: session.id, title: t))
    }
}

/// A subagent under its agent: what it was asked to do, turning while it runs. Opens its conversation.
struct SidebarSubagentRow: View {
    let agent: Subagent
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: JC.z(7)) {
            Image(systemName: "arrow.turn.down.right").font(JC.ui(JC.Size.micro, weight: .medium)).foregroundStyle(JC.secondary)
            Text(agent.title).font(JC.ui(JC.Size.small))
                .foregroundStyle(Color.primary.opacity(selected ? 0.95 : agent.isRunning ? 0.7 : 0.45))
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if agent.isRunning { SpinningRing(color: JC.blue, size: 9) }
            else if agent.state == .failed {
                Image(systemName: "xmark.circle.fill").font(JC.ui(JC.Size.micro)).foregroundStyle(JC.red)
            }
        }
        .padding(.leading, ProjectSection.indent + 8).padding(.trailing, JC.z(7)).frame(height: JC.z(24))
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
            .fill(selected ? JC.Fill.selected : (hover ? JC.Fill.hover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hover = $0 }
        .help((agent.kind.map { $0 + ": " } ?? "") + agent.title)
    }
}

/// An agent's right-click menu: side by side, rename, model, restart, fork, hand off, compact, stop.
struct AgentMenu: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let project: Project

    var body: some View {
        let s = session
        // Commands to the daemon are greyed out while it's unreachable (the banner says why).
        let offline = !model.isDemo && !model.connection.isConnected
        if model.splits[project.id]?.contains(s.id) == true {
            Button("Remove from Side by Side") { model.removeFromSplit(s.id, in: project.id) }
        } else if s.state != .exited {
            Button("Show Side by Side") { model.addToSplit(s.id, in: project.id, current: model.currentSession(in: project.id)?.id) }
        }
        Button("Rename…") { model.renamingSession = s.id }
        if !s.isCoordinator {
            // A name the owner gave is pinned; this hands naming back to JoinerCode.
            if s.titleSource == .owner {
                Button("Auto-name") { model.send(.setSessionAutoTitle(id: s.id, enabled: true)) }.disabled(offline)
            } else if s.titleSource == .auto {
                Text("Named automatically")
            }
        }
        if s.isCoordinator { budgetMenu.disabled(offline) }
        ModelMenus(session: s).disabled(offline)
        Group {
            if s.state != .exited {
                if s.updateWaiting == true {
                    Button(s.state == .ready || s.state == .done ? "Restart to Update" : "Restart to Update When Idle") {
                        model.send(.restartSession(id: s.id, whenIdle: true))
                    }
                }
                Button("Restart") { model.send(.restartSession(id: s.id, whenIdle: false)) }
            }
            Divider()
            Button("Fork") { model.send(.sessionAction(sessionID: s.id, action: .fork)) }
            Button("Hand Off") { model.send(.sessionAction(sessionID: s.id, action: .handOff)) }
            Button("Compact") { model.send(.sessionAction(sessionID: s.id, action: .compact)) }
            Divider()
            if s.state != .exited { Button("Stop Agent") { model.send(.stopSession(id: s.id)) } }
            Button("Remove", role: .destructive) { model.send(.removeSession(id: s.id)) }
        }
        .disabled(offline)
    }

    /// The Coordinator's token allowance per day; past it, digests stop waking it until tomorrow.
    @ViewBuilder private var budgetMenu: some View {
        let current = project.coordinatorDailyTokens ?? ProjectPRSettings.defaultCoordinatorDailyTokens
        Menu("Daily Token Budget") {
            ForEach([1_000_000, 2_000_000, ProjectPRSettings.defaultCoordinatorDailyTokens, 8_000_000, 0], id: \.self) { n in
                Button {
                    var p = project
                    p.coordinatorDailyTokens = n
                    model.send(.upsertProject(p))
                } label: {
                    Text((n == 0 ? "No limit" : "\(n / 1_000_000)M tokens") + (n == current ? "  \u{2713}" : ""))
                }
            }
        }
    }
}
