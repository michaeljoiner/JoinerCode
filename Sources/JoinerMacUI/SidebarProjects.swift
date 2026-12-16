import SwiftUI
import JoinerProtocol
import JoinerTerminal

// The sidebar's projects, each with its agents underneath.
// One quiet line per row: a project is its icon and name; an agent is its harness glyph, name, "+N"
// while subagents run, and exactly one status mark. Each project with ended agents ends with a History
// row. Counts, "+" and the fold chevron show on hover, so at rest the list is names and state. Drag a
// project's row to reorder projects, an agent's row to reorder agents within its project.

/// A project and, unfolded, its coordinator, agents and History row.
struct ProjectSection: View {
    @Environment(AppModel.self) private var model
    let project: Project
    /// Project reordering, owned by the sidebar; driven from the header row only.
    let onDrag: (DragGesture.Value) -> Void
    let onDragEnd: () -> Void

    @State private var hover = false
    @State private var showHistory = false
    /// Agents whose subagents are unfolded, and those showing every finished one.
    @State private var openSubagents: Set<SessionID> = []
    @State private var allSubagents: Set<SessionID> = []
    // Agent reordering, as the tabs did it: the lifted row tracks the pointer, neighbors swap past halfway.
    @State private var dragging: SessionID?
    @State private var dragY: CGFloat = 0
    @State private var dragShift: CGFloat = 0
    @State private var rowHeights: [SessionID: CGFloat] = [:]

    static let indent: CGFloat = 24
    static let rowSpacing: CGFloat = 1
    /// Finished subagents listed before "Show all".
    static let finishedShown = 5

    private var selected: Bool { model.selection == .project(project.id) }
    /// Built once per change to this project's agents (`AppModel+Rows`), not filtered per body.
    private var agents: ProjectAgents { model.agents(in: project.id) }
    private var coordinator: Session? { agents.coordinator }
    private var workers: [Session] { agents.workers }
    private var live: [Session] { (coordinator.map { [$0] } ?? []) + workers }
    private var ended: [Session] { agents.ended }
    private var collapsed: Bool { model.collapsedProjects.contains(project.id) }
    private var hasChildren: Bool { !live.isEmpty || !ended.isEmpty }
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
                                RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel)
                                    .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                                        .strokeBorder(QI.separator, lineWidth: 1))
                            }
                        }
                        .offset(y: lifted ? dragY : 0)
                        .zIndex(lifted ? 1 : 0)
                        .transaction { if dragging == s.id { $0.animation = nil } }
                        .simultaneousGesture(agentReorder(s))
                }
                if !ended.isEmpty { historyRows }
            }
        }
        .padding(.bottom, !collapsed && hasChildren ? 6 : 0)
    }

    // MARK: Project row

    private var header: some View {
        let onProject = selected && current == nil
        return HStack(spacing: JC.z(8)) {
            ProjectTile(name: project.name, colorHex: project.colorHex, size: JC.z(QI.Metric.tile), radius: JC.z(QI.Metric.radiusTile),
                        rootPath: project.rootPath)
            Text(project.name).font(QI.Typo.rowStrong)
                .foregroundStyle(QI.text)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if hover {
                if hasChildren {
                    DisclosureChevron(open: !collapsed)
                        .frame(width: JC.z(18), height: JC.z(22)).contentShape(Rectangle())
                        .onTapGesture { toggleFold() }
                        .help(collapsed ? "Show agents" : "Hide agents")
                }
                Button { model.openLauncher(project: project.id) } label: {
                    Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(QI.textMuted)
                        .frame(width: JC.z(22), height: JC.z(22)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("New agent in \(project.name)")
            } else {
                summary
            }
        }
        .padding(.leading, JC.z(6)).padding(.trailing, JC.z(4)).frame(height: JC.z(QI.Metric.rowHeight))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
            .fill(onProject ? QI.selection : (hover ? QI.hover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture { open() }
        .onHover { hover = $0 }
        .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global).onChanged(onDrag).onEnded { _ in onDragEnd() })
        .contextMenu {
            Button("New agent…") { model.openLauncher(project: project.id) }
            Button(collapsed ? "Show agents" : "Hide agents") { toggleFold() }
            ProjectLaunchDefaultsMenu(project: project)
            ProjectBuildRoutingMenu(project: project)
            Divider()
            ForEach([HeaderTool.board, .instructions, .history, .store]) { t in
                if t != .store || HeaderTool.showsStore(project.kind) { HeaderToolMenuItem(tool: t, project: project.id) }
            }
            Divider()
            Button("Remove project", role: .destructive) { model.send(.removeProject(id: project.id)) }
                .disabled(!model.isDemo && !model.connection.isConnected)
        }
        .help(project.rootPath)
    }

    /// The needs-you badge when an agent needs you; folded, the number of working agents; else nothing.
    @ViewBuilder
    private var summary: some View {
        switch Self.trailing(needYou: agents.needYou, working: agents.working, folded: collapsed) {
        case .needsYou(let n): NeedsYouBadge(count: n)
        case .working(let n):
            Text("\(n)").font(QI.Typo.secondary).monospacedDigit().foregroundStyle(QI.textMuted)
                .help("\(n) working")
        case .none: EmptyView()
        }
    }

    /// What a project row shows at its trailing edge.
    enum Trailing: Equatable { case needsYou(Int), working(Int), none }

    static func trailing(needYou: Int, working: Int, folded: Bool) -> Trailing {
        if needYou > 0 { return .needsYou(needYou) }
        if folded, working > 0 { return .working(working) }
        return .none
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

    /// The agent and, when its "+N" is open, its subagents: running ones first, then up to five finished
    /// ones (faded), then "Show all".
    private func agentRow(_ s: Session) -> some View {
        let all = model.store.live(s.id).subagents
        let viewing = model.viewingSubagent[s.id]
        let running = all.filter { $0.isRunning }.sorted { $0.startedAt < $1.startedAt }
        let finished = all.filter { !$0.isRunning }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
        let unfolded = openSubagents.contains(s.id)
        let showAll = allSubagents.contains(s.id)
        // A finished subagent being viewed stays in sight with the list folded.
        let shownFinished = unfolded ? Array(finished.prefix(showAll ? 30 : Self.finishedShown)) : finished.filter { $0.id == viewing }
        let shownRunning = unfolded ? running : running.filter { $0.id == viewing }
        return VStack(alignment: .leading, spacing: Self.rowSpacing) {
            SidebarAgentRow(session: s, project: project, selected: current?.id == s.id && viewing == nil,
                            subagentsRunning: running.count, subagentsOpen: unfolded) {
                withAnimation(.snappy(duration: 0.2)) {
                    if unfolded { openSubagents.remove(s.id); allSubagents.remove(s.id) } else { openSubagents.insert(s.id) }
                }
            }
            ForEach(shownRunning + shownFinished) { a in
                SidebarSubagentRow(agent: a, selected: current?.id == s.id && viewing == a.id) {
                    model.pick(s, subagent: a.id)
                }
                .opacity(a.isRunning ? 1 : QI.Metric.doneOpacity)
            }
            if unfolded, !showAll, finished.count > Self.finishedShown {
                Button { withAnimation(.snappy(duration: 0.2)) { _ = allSubagents.insert(s.id) } } label: {
                    Text("Show all").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                        .padding(.leading, Self.indent + 8).frame(height: JC.z(22))
                        .frame(maxWidth: .infinity, alignment: .leading)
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

    // MARK: History

    /// "History 23": the ended agents, folded. Open, they list newest first at 62% and end with
    /// "All past conversations".
    private var historyRows: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            Button { withAnimation(.snappy(duration: 0.2)) { showHistory.toggle() } } label: {
                HStack(spacing: JC.z(6)) {
                    DisclosureChevron(open: showHistory).frame(width: JC.z(QI.Metric.glyph))
                    Text("History").font(QI.Typo.row)
                    Spacer(minLength: 0)
                    Text("\(ended.count)").font(QI.Typo.secondary).monospacedDigit()
                }
                .foregroundStyle(QI.textMuted)
                .padding(.leading, Self.indent).padding(.trailing, JC.z(6)).frame(height: JC.z(QI.Metric.rowHeight))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Agents that have ended")
            if showHistory {
                ForEach(ended.sorted { $0.updatedAt > $1.updatedAt }) { s in
                    SidebarAgentRow(session: s, project: project, selected: current?.id == s.id)
                        .opacity(QI.Metric.doneOpacity)
                }
                Button {
                    model.pages[project.id] = .history
                    model.select(.project(project.id))
                } label: {
                    Label("All past conversations", systemImage: HeaderTool.history.symbol)
                        .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                        .padding(.leading, Self.indent).frame(height: JC.z(24))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// One agent: harness glyph (the coordinator's compass), name, "+N" while subagents run, and its one
/// status mark. Double-click or "Rename…" edits the name in place; right-click is the agent's "..." menu.
struct SidebarAgentRow: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let project: Project
    let selected: Bool
    /// Subagents running now: "+N" after the name, which folds their rows in or out.
    var subagentsRunning = 0
    var subagentsOpen = false
    var toggleSubagents: () -> Void = {}
    @State private var hover = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        let editing = model.renamingSession == session.id
        let mark = model.statusMark(for: session)
        let failed = mark == .failed
        HStack(spacing: JC.z(8)) {
            Group {
                if session.isCoordinator {
                    Image(systemName: "safari").font(JC.ui(QI.Metric.glyph - 2, weight: .semibold)).foregroundStyle(QI.coordinator)
                } else {
                    HarnessLogo(harnessID: session.harnessID, glyph: model.store.harness(session.harnessID)?.glyph ?? "terminal",
                                size: QI.Metric.glyph - 2)
                }
            }
            .frame(width: JC.z(QI.Metric.glyph))
            if editing {
                TextField("Name", text: $draft)
                    .textFieldStyle(.plain).font(QI.Typo.row)
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { model.renamingSession = nil }
                    .onChange(of: focused) { _, f in if !f { commit() } }
                    .onAppear { draft = model.displayTitle(session); focused = true }
            } else {
                Text(session.isCoordinator ? "Coordinator" : model.displayTitle(session))
                    .font(QI.Typo.row)
                    .foregroundStyle(QI.text)
                    .lineLimit(1).truncationMode(.tail)
            }
            if subagentsRunning > 0 {
                Button(action: toggleSubagents) {
                    Text("+\(subagentsRunning)").font(QI.Typo.secondary).monospacedDigit().foregroundStyle(QI.textMuted)
                        .padding(.horizontal, JC.z(3)).frame(height: JC.z(18))
                        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                            .fill(subagentsOpen ? QI.hover : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(subagentsRunning) subagent\(subagentsRunning == 1 ? "" : "s") running. Click to \(subagentsOpen ? "hide" : "show") them.")
                .accessibilityLabel("\(subagentsRunning) subagents running")
            }
            Spacer(minLength: 4)
            StatusMarkView(mark: mark, label: failed ? "Failed" : session.stateLabelWithLimit)
        }
        .padding(.leading, ProjectSection.indent).padding(.trailing, JC.z(6)).frame(height: JC.z(QI.Metric.rowHeight))
        .opacity(StatusMark.rowFades(session.state, failureCard: failed) ? QI.Metric.doneOpacity : 1)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
            .fill(selected ? QI.selection : (hover ? QI.hover : Color.clear)))
        .contentShape(Rectangle())
        // The single click selects at once; the double click runs alongside it instead of making the
        // single click wait out the double-click interval.
        .onTapGesture { model.pick(session) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { if !session.isCoordinator { model.renamingSession = session.id } })
        .onHover { hover = $0 }
        .contextMenu { AgentActionsMenu(session: session, placement: .contextMenu) }
        .help(model.accountText(for: session) + " · " + (failed ? "failed" : session.stateLabelWithLimit)
              + (session.titleSource == .auto && !session.isCoordinator ? " · Named automatically" : "")
              + (session.updateWaiting == true ? " · Update ready: \"...\" > Restart to update" : ""))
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
            Image(systemName: "arrow.turn.down.right").font(JC.ui(JC.Size.micro, weight: .medium)).foregroundStyle(QI.textMuted)
            Text(agent.title).font(QI.Typo.secondary)
                .foregroundStyle(QI.text)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if agent.isRunning { StatusMarkView(mark: .spinner, label: "Running", size: 9) }
            else if agent.state == .failed { StatusMarkView(mark: .failed, label: "Failed") }
        }
        .padding(.leading, ProjectSection.indent + 8).padding(.trailing, JC.z(6)).frame(height: JC.z(24))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
            .fill(selected ? QI.selection : (hover ? QI.hover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hover = $0 }
        .help((agent.kind.map { $0 + ": " } ?? "") + agent.title)
    }
}
