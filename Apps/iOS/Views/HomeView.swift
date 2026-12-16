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
                            Button { model.newAgent() } label: { Label("New agent", systemImage: "plus") }
                            Button { model.newAgent(coordinator: true) } label: { Label("New coordinator", systemImage: "safari") }
                            Button { model.addProject() } label: { Label("Add project", systemImage: "folder.badge.plus") }
                            Button { model.addComputer() } label: { Label("Add computer", systemImage: "plus.rectangle.on.rectangle") }
                        } label: { Image(systemName: "plus") } primaryAction: { model.newAgent() }
                        .accessibilityLabel(model.computers.count > 1
                                            ? "New agent on \(model.current?.name ?? "this computer"). Hold for more."
                                            : "New agent. Hold for a new coordinator or to add a project.")
                    }
                }
            }
            .searchable(text: $query, prompt: "Search agents and projects")
        }
    }

    private var onAddPage: Bool { model.computers.count > 1 && model.agentsPage == .add }
}

/// One computer's agents, by project, in the Mac sidebar's order: each project's live agents
/// (coordinator first), then its History. What needs you lives in the Inbox; here those agents stay
/// in their project and carry the needs-you dot. Reads the computer from the environment, so each page
/// of the pager shows its own.
struct AgentsList: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var query: String
    /// Projects folded to just their header. Kept across launches, one comma-separated list.
    @AppStorage("home.foldedProjects") private var foldedRaw = ""
    /// Projects whose History is open. Starts closed each launch.
    @State private var showEnded: Set<ProjectID> = []
    @State private var pagesOpen = false
    /// This iPhone holds pages of this computer, so Pages shows even before it connects.
    @State private var hasSavedPages = false

    var body: some View {
        List {
            // Only when something is wrong.
            if computer?.isReachable == false { ConnectionLine().hairlineRow() }
            if let computer {
                let store = computer.store
                let groups = groups(store)
                if !searching, showsPages(computer) { PagesRow { pagesOpen = true }.hairlineRow() }
                TournamentsSection()
                ForEach(groups) { group in
                    let folded = isFolded(group.project.id)
                    Section {
                        if !folded {
                            ForEach(group.active) { s in row(s, store) }
                            if !group.ended.isEmpty {
                                let open = searching || showEnded.contains(group.project.id)
                                HistoryRow(count: group.ended.count, open: open) { toggleEnded(group.project.id) }
                                    .hairlineRow()
                                    .disabled(searching)
                                if open {
                                    ForEach(group.ended) { s in row(s, store) }
                                }
                            }
                        }
                    } header: {
                        ProjectHeader(project: group.project, folded: folded,
                                      needsYou: group.needsYou, working: group.working) {
                            toggleFold(group.project.id)
                        }
                        .disabled(searching)
                    }
                }
                if groups.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "No agents yet" : "No matches",
                                           systemImage: query.isEmpty ? "square.stack.3d.up" : "magnifyingglass",
                                           description: Text(query.isEmpty ? "Tap + to start one." : "Try another search."))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
        }
        .hairlineList()
        .refreshable { await computer?.reconnect() }
        .sheet(isPresented: $pagesOpen) { PagesView() }
        .task(id: computer?.id) {
            guard let cache = computer?.pageCache else { return }
            hasSavedPages = await Task.detached { !cache.list().isEmpty }.value
        }
    }

    /// Hidden for a computer too old to keep pages.
    private func showsPages(_ computer: Computer) -> Bool {
        computer.store.supports(DaemonFeature.pages, evidence: hasSavedPages || computer.isDemo)
    }

    struct Group: Identifiable {
        var project: Project
        /// Agents still alive (working, waiting, done with a turn), and ended ones whose failure card
        /// is still open. The coordinator first, then the most recent.
        var active: [Session]
        /// Ended agents, newest first, behind the History row.
        var ended: [Session]
        /// Open cards for this project's agents: the header's badge.
        var needsYou: Int
        var working: Int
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
            SessionRow(session: s, title: s.displayTitle, subtitle: nil, liveSubtitle: true)
        }
        .hairlineRow()
    }

    private func matches(_ s: Session, _ store: ClientStore) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return true }
        // Only a search reads the live line (and so follows its changes).
        let hay = [s.title, s.displayTitle, store.project(s.projectID)?.name ?? "", store.live(s.id).activity ?? "", store.harness(s.harnessID)?.displayName ?? ""]
        return hay.contains { $0.lowercased().contains(q) }
    }

    private func groups(_ store: ClientStore) -> [Group] {
        Project.sidebarOrder(store.projects).compactMap { p in
            let list = store.sessions(in: p.id)
                .filter { matches($0, store) }
                .sorted { $0.updatedAt > $1.updatedAt }
            guard !list.isEmpty else { return nil }
            // An ended agent with an open failure card stays with the live ones until it's answered.
            let live = list.filter { SessionPresentation.isRunning($0) || store.failureCard(for: $0.id) != nil }
            let liveIDs = Set(live.map(\.id))
            let active = live.filter(\.isCoordinator) + live.filter { !$0.isCoordinator }
            let ended = list.filter { !liveIDs.contains($0.id) }
            let waiting = store.attention(in: p.id).count
            let working = live.filter { $0.state == .working || $0.state == .starting }.count
            return Group(project: p, active: active, ended: ended, needsYou: waiting, working: working)
        }
    }
}

/// A project's section header: its tile, its name, then the needs-you badge or how many agents work.
/// Tapping it folds the project's agents away or brings them back.
private struct ProjectHeader: View {
    var project: Project
    var folded: Bool
    var needsYou: Int
    var working: Int
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: QI.Metric.space2) {
                ProjectTile(project: project)
                Text(project.name).font(QI.Typo.rowStrong).foregroundStyle(QI.text).lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(QI.textMuted)
                    .rotationEffect(.degrees(folded ? 0 : 90))
                Spacer(minLength: QI.Metric.space2)
                if needsYou > 0 {
                    NeedsYouBadge(count: needsYou)
                } else if working > 0 {
                    Text("\(working) working").font(QI.Typo.secondary).foregroundStyle(QI.textMuted).monospacedDigit()
                }
            }
            .textCase(nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(project.name)
        .accessibilityValue([folded ? "Collapsed" : "Expanded",
                             needsYou > 0 ? "\(needsYou) need you" : nil,
                             working > 0 ? "\(working) working" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(folded ? "Shows this project's agents." : "Hides this project's agents.")
    }
}

/// The project's icon: a tile in the project's own color with its first letter. Identity, so glyph
/// size only.
struct ProjectTile: View {
    var project: Project

    var body: some View {
        Text(project.name.first.map { String($0).uppercased() } ?? "")
            .font(.system(size: QI.Metric.tile * 0.55, weight: .semibold))
            .foregroundStyle(QI.onAccent)
            .frame(width: QI.Metric.tile, height: QI.Metric.tile)
            .background(Color(hex: project.colorHex), in: RoundedRectangle(cornerRadius: QI.Metric.radiusTile, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The count of what needs you, on an attention fill.
struct NeedsYouBadge: View {
    var count: Int

    var body: some View {
        Text("\(count)")
            .font(QI.Typo.badge).monospacedDigit()
            .foregroundStyle(QI.onAttention)
            .padding(.horizontal, 6)
            .frame(minWidth: 18, minHeight: 18)
            .background(QI.attention, in: Capsule())
    }
}

/// The last row of a project with ended agents: "History" and the count. Opens them in place.
private struct HistoryRow: View {
    var count: Int
    var open: Bool
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: QI.Metric.space2) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                Text("History").foregroundStyle(QI.text)
                Spacer()
                Text("\(count)").monospacedDigit()
            }
            .font(QI.Typo.secondary)
            .foregroundStyle(QI.textMuted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("History, \(count) ended agents")
        .accessibilityValue(open ? "Showing" : "Hidden")
    }
}

struct ConnectionLine: View {
    @Environment(Computer.self) private var computer: Computer?

    var body: some View {
        let name = computer?.name ?? "Computer"
        if computer?.isReachable == true {
            HStack(spacing: 6) {
                Text("\(name) connected, via Tailscale\(computer?.link.roundTripMS.map { ", \($0) ms" } ?? "")")
            }
            .font(.subheadline).foregroundStyle(JC.text2)
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle().fill(QI.error).frame(width: QI.Metric.markDot, height: QI.Metric.markDot)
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
