import SwiftUI
import JoinerProtocol
import JoinerCore

/// The Agents tab. One computer: its list, as it always was. Two or more: one page per computer,
/// swiped left and right, then a last page that pairs another. The pager is the stack's root, so an
/// agent screen pushed on top keeps the swipe-back gesture and the terminal's own gestures.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.homePath) {
            Group {
                if model.computers.count > 1 {
                    ComputerPager(includeAdd: true) { _ in AgentsList(query: query) }
                        .computerScreenTitle()
                } else {
                    AgentsList(query: query)
                        .environment(model.current)
                        .screenTitle("Agents")
                }
            }
            .navigationDestination(for: AgentRoute.self) { route in
                AgentDetailView(sessionID: route.sessionID).environment(model.computer(route.computerID))
            }
            .toolbar {
                if !onAddPage {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { model.newAgent() } label: { Label("New Agent", systemImage: "sparkles") }
                            Button { model.newAgent(coordinator: true) } label: { Label("New Coordinator", systemImage: "safari") }
                            Button { model.addProject() } label: { Label("Add Project", systemImage: "folder.badge.plus") }
                            Button { model.addComputer() } label: { Label("Add Computer", systemImage: "plus.rectangle.on.rectangle") }
                        } label: { Image(systemName: "plus") } primaryAction: { model.newAgent() }
                        .accessibilityLabel(model.computers.count > 1
                                            ? "New agent on \(model.current?.name ?? "this computer"). Hold for more."
                                            : "New agent. Hold for New Coordinator or Add Project.")
                    }
                }
            }
            .searchable(text: $query, prompt: "Search agents and projects")
        }
    }

    private var onAddPage: Bool { model.computers.count > 1 && model.agentsPage == .add }
}

/// One computer's agents: what needs you first, then each project's agents. Reads the computer from
/// the environment, so each page of the pager shows its own.
struct AgentsList: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var query: String
    /// Projects folded to just their header. Kept across launches, one comma-separated list.
    @AppStorage("home.foldedProjects") private var foldedRaw = ""
    /// Projects whose ended agents are showing. Starts closed each launch.
    @State private var showEnded: Set<ProjectID> = []

    var body: some View {
        List {
            // Only when something is wrong: the computer tab shows the link when it's fine.
            if computer?.isReachable == false { ConnectionLine().hairlineRow() }
            if let computer {
                let store = computer.store
                let needs = filteredNeeds
                let proposals = filteredProposals
                if !needs.isEmpty || !proposals.isEmpty {
                    Section {
                        // Owner approvals (agents a coordinator wants to start, and the like) come
                        // first: nothing they ask for starts until someone answers.
                        ForEach(proposals) { p in
                            ProposalCard(proposal: p).hairlineRow()
                        }
                        ForEach(needs) { item in
                            Button { model.presentApproval(item.attention.id, on: computer.id) } label: {
                                SessionRow(session: item.session,
                                           title: "\(store.project(item.session.projectID)?.name ?? "") · \(item.session.title)",
                                           subtitle: item.attention.title, attention: item.attention)
                            }
                            .buttonStyle(.plain)
                            .hairlineRow()
                        }
                    } header: { SectionLabel("Needs you", color: JC.amber) }
                }
                ForEach(groups(store)) { group in
                    let folded = isFolded(group.project.id)
                    Section {
                        if !folded {
                            ForEach(group.active) { s in row(s, store) }
                            if !group.ended.isEmpty {
                                let open = searching || showEnded.contains(group.project.id)
                                EndedToggle(count: group.ended.count, open: open) { toggleEnded(group.project.id) }
                                    .hairlineRow()
                                    .disabled(searching)
                                if open {
                                    ForEach(group.ended) { s in row(s, store) }
                                }
                            }
                        }
                    } header: {
                        ProjectHeader(name: group.project.name, folded: folded,
                                      running: group.active.count, ended: group.ended.count) {
                            toggleFold(group.project.id)
                        }
                        .disabled(searching)
                    }
                }
                if needs.isEmpty, proposals.isEmpty, groups(store).isEmpty {
                    ContentUnavailableView(query.isEmpty ? "No agents yet" : "No matches",
                                           systemImage: query.isEmpty ? "square.stack.3d.up" : "magnifyingglass",
                                           description: Text(query.isEmpty ? "Tap + to start one." : "Try another search."))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
        }
        .hairlineList()
        .refreshable { await computer?.reconnect() }
    }

    struct Group: Identifiable {
        var project: Project
        /// Agents still alive (working, waiting, done with a turn), running ones first.
        var active: [Session]
        /// Stopped or exited agents, newest first, behind the "N ended" row.
        var ended: [Session]
        var id: ProjectID { project.id }
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var folded: Set<ProjectID> {
        Set(foldedRaw.split(separator: ",").map(String.init))
    }

    /// A search shows every match, so nothing stays folded while one is typed.
    private func isFolded(_ id: ProjectID) -> Bool { !searching && folded.contains(id) }

    private func toggleFold(_ id: ProjectID) {
        var f = folded
        if f.contains(id) { f.remove(id) } else { f.insert(id) }
        withAnimation(.snappy(duration: 0.2)) { foldedRaw = f.sorted().joined(separator: ",") }
    }

    private func toggleEnded(_ id: ProjectID) {
        withAnimation(.snappy(duration: 0.2)) {
            if showEnded.contains(id) { showEnded.remove(id) } else { showEnded.insert(id) }
        }
    }

    private func row(_ s: Session, _ store: ClientStore) -> some View {
        NavigationLink(value: AgentRoute(computerID: computer?.id ?? "", sessionID: s.id)) {
            SessionRow(session: s, title: s.title, subtitle: nil, liveSubtitle: true,
                       attention: store.attention(for: s.id))
        }
        .hairlineRow()
    }

    private func matches(_ s: Session, _ store: ClientStore) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return true }
        // Only a search reads the live line (and so follows its changes).
        let hay = [s.title, store.project(s.projectID)?.name ?? "", store.live(s.id).activity ?? "", store.harness(s.harnessID)?.displayName ?? ""]
        return hay.contains { $0.lowercased().contains(q) }
    }

    private var filteredNeeds: [Computer.NeedsYou] {
        guard let computer else { return [] }
        return computer.needsYou.filter { matches($0.session, computer.store) }
    }

    private var filteredProposals: [Proposal] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = computer?.pendingProposals ?? []
        guard !q.isEmpty, let store = computer?.store else { return all }
        return all.filter { p in
            let hay = [p.title, store.project(p.projectID)?.name ?? ""] + p.spawn.map(\.title)
            return hay.contains { $0.lowercased().contains(q) }
        }
    }

    private func groups(_ store: ClientStore) -> [Group] {
        let needing = Set((computer?.needsYou ?? []).map(\.session.id))
        return Project.sidebarOrder(store.projects).compactMap { p in
            let list = store.sessions(in: p.id)
                .filter { !needing.contains($0.id) && matches($0, store) }
                .sorted { $0.updatedAt > $1.updatedAt }
            guard !list.isEmpty else { return nil }
            let active = list.filter(SessionPresentation.isRunning)
            let ended = list.filter { !SessionPresentation.isRunning($0) }
            return Group(project: p, active: active, ended: ended)
        }
    }
}

/// A project's section header. Tapping it folds the project's agents away or brings them back.
private struct ProjectHeader: View {
    var name: String
    var folded: Bool
    var running: Int
    var ended: Int
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(folded ? 0 : 90))
                SectionLabel(name)
                Spacer(minLength: 8)
                if folded, let summary {
                    Text(summary).font(.footnote).monospacedDigit()
                }
            }
            .foregroundStyle(JC.text2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(folded ? "Collapsed\(summary.map { ", \($0)" } ?? "")" : "Expanded")
        .accessibilityHint(folded ? "Shows this project's agents." : "Hides this project's agents.")
    }

    private var summary: String? {
        if running > 0 { return "\(running) active" }
        if ended > 0 { return "\(ended) ended" }
        return nil
    }
}

/// The row that opens and closes a project's ended agents.
private struct EndedToggle: View {
    var count: Int
    var open: Bool
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                Text("\(count) ended")
                Spacer()
            }
            .font(.footnote)
            .foregroundStyle(JC.text2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(count) ended agents")
        .accessibilityValue(open ? "Showing" : "Hidden")
    }
}

struct ConnectionLine: View {
    @Environment(Computer.self) private var computer: Computer?

    var body: some View {
        let name = computer?.name ?? "Computer"
        if computer?.isReachable == true {
            HStack(spacing: 6) {
                Circle().fill(JC.green).frame(width: 8, height: 8)
                Text("\(name) connected, via Tailscale\(computer?.link.roundTripMS.map { ", \($0) ms" } ?? "")")
            }
            .font(.subheadline).foregroundStyle(JC.text2)
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle().fill(JC.red).frame(width: 8, height: 8)
                    Text("\(name) unreachable").font(.subheadline.weight(.semibold)).foregroundStyle(JC.text)
                }
                Text(computer?.lastSeen.map { "Last seen \($0.timeText). Showing saved data, read only. Check that it's on and Tailscale is running on it." }
                     ?? "Connecting to \(name).")
                    .font(.footnote).foregroundStyle(JC.text2)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
