import SwiftUI
import JoinerProtocol
import JoinerCore

/// Overview: answers, in order, what needs me now, what is working, what finished, and is the
/// machine OK. The page reads the store and hands plain values to `OverviewBody`, which the snapshot
/// test renders from fixtures.
struct OverviewView: View {
    @Environment(AppModel.self) private var model

    /// The page stops widening here and centers, so rows and the rail stay together on big windows.
    @MainActor private static var maxWidth: CGFloat { JC.Width.page }

    var body: some View {
        let store = model.store
        let snapshot = OverviewSnapshot.build(
            projects: model.visibleProjects, sessions: store.sessions, attention: model.visibleAttention,
            proposals: store.proposals, accounts: store.accounts, harnesses: store.harnesses,
            title: { model.displayTitle($0) }, lastMessage: { store.live($0.id).lastMessage },
            dismissable: { a, s in AppModel.attentionDismissable(a, session: s) }, tasks: store.tasks,
            waitingDismissed: model.dismissedWaiting)
        ScrollView {
            VStack(alignment: .leading, spacing: JC.z(22)) {
                header
                OverviewBody(snapshot: snapshot, actions: actions, live: live,
                             devices: model.bootedDevices, deviceLimit: model.deviceLimit,
                             holderName: { model.store.session($0)?.title }, canSend: model.canSend,
                             showBuild: model.hasHeavyJobs) { RailBuildSection() }
            }
            .frame(maxWidth: Self.maxWidth, alignment: .leading)
            .padding(EdgeInsets(top: 26, leading: 28, bottom: 24, trailing: 28))
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: JC.z(14)) {
            Text("Overview").pageTitle().layoutPriority(1)
            Spacer(minLength: 8)
            MachineChip()
            GlassEffectContainer(spacing: JC.z(6)) {
                NewAgentButton()
            }
        }
    }

    /// Per-row live fields. Rows call this in their own body, so an agent's activity redraws its row only.
    private var live: @MainActor (SessionID) -> OverviewLive {
        { [store = model.store] id in
            let l = store.live(id)
            return OverviewLive(activity: l.activity, lastMessage: l.lastMessage, updatedAt: l.updatedAt,
                                contextPercent: l.metrics?.contextPercent)
        }
    }

    private var actions: OverviewActions {
        let model = model
        return OverviewActions(
            openSession: { model.pick($0) },
            openProject: { model.select(.project($0)) },
            newAgent: { model.openLauncher(project: $0) },
            answer: { a, o in model.answer(a, option: o) },
            reply: { a, t in model.answer(a, text: t) },
            dismiss: { model.dismiss($0) },
            dismissWaiting: { s, m in model.dismissedWaiting[s.id] = m },
            resolve: { ids, approve in model.send(sequence: ids.map { .resolveProposal(id: $0, approve: approve) }) })
    }
}

/// What a row reads live from the store.
struct OverviewLive: Equatable {
    var activity: String?
    var lastMessage: String?
    var updatedAt: Date
    var contextPercent: Double?
}

struct OverviewActions {
    var openSession: @MainActor (Session) -> Void
    var openProject: @MainActor (ProjectID) -> Void
    var newAgent: @MainActor (ProjectID?) -> Void
    var answer: @MainActor (Attention, AttentionOption) -> Void
    var reply: @MainActor (Attention, String) -> Void
    var dismiss: @MainActor (Attention) -> Void
    /// Hides a "waiting for your go-ahead" row until the agent says something new.
    var dismissWaiting: @MainActor (Session, String) -> Void = { _, _ in }
    /// Approves (true) or dismisses (false) proposals, in order.
    var resolve: @MainActor ([ProposalID], Bool) -> Void

    static let none = OverviewActions(openSession: { _ in }, openProject: { _ in }, newAgent: { _ in },
                                      answer: { _, _ in }, reply: { _, _ in }, dismiss: { _ in }, resolve: { _, _ in })
}

// MARK: Body

/// The Overview from plain values: a main column (needs you, working, idle, ended, projects) and a
/// quiet rail (accounts in use, devices, build) that appears only when it has something to show.
struct OverviewBody<Build: View>: View {
    let snapshot: OverviewSnapshot
    let actions: OverviewActions
    let live: @MainActor (SessionID) -> OverviewLive
    var devices: [DeviceLease] = []
    var deviceLimit: Int?
    var holderName: @MainActor (SessionID) -> String? = { _ in nil }
    var canSend = true
    var showBuild = false
    @ViewBuilder let build: () -> Build

    private static var railWidth: CGFloat { JC.Width.rail }

    var body: some View {
        let rail = !snapshot.accounts.isEmpty || !devices.isEmpty || showBuild
        if !snapshot.hasProjects {
            Text("Add a project from the sidebar to get started.")
                .font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
        } else if rail {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: JC.z(28)) {
                    main.frame(minWidth: JC.z(520), maxWidth: JC.Width.reading)
                    railView.frame(width: Self.railWidth)
                }
                VStack(alignment: .leading, spacing: JC.z(26)) {
                    main
                    railView.frame(maxWidth: JC.Width.reading)
                }
            }
        } else {
            main.frame(maxWidth: JC.Width.reading, alignment: .leading)
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: JC.z(26)) {
            needsSection
            if !snapshot.working.isEmpty {
                section("Working", count: snapshot.working.count) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(snapshot.working.enumerated()), id: \.element.id) { i, a in
                            OverviewAgentRow(agent: a, live: live, showProject: i == 0 || snapshot.working[i - 1].projectID != a.projectID,
                                             open: actions.openSession)
                        }
                    }
                }
            }
            if !snapshot.resting.isEmpty || !snapshot.ended.isEmpty {
                OverviewIdleSection(resting: snapshot.resting, ended: snapshot.ended, live: live, open: actions.openSession)
            }
            if snapshot.working.isEmpty && snapshot.resting.isEmpty {
                Text("No agents running. Start one from a project below or with + Agent.")
                    .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary).padding(.horizontal, JC.z(12))
            }
            section("Projects", count: nil) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: JC.z(6), alignment: .leading)],
                          alignment: .leading, spacing: JC.z(6)) {
                    ForEach(snapshot.projects) { OverviewProjectTile(item: $0, actions: actions) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var needsSection: some View {
        if snapshot.needs.isEmpty {
            HStack(spacing: JC.z(8)) {
                Image(systemName: "checkmark.circle").font(JC.ui(JC.Size.body)).foregroundStyle(JC.green.opacity(0.8))
                Text("Nothing needs you.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondaryStrong)
            }
            .padding(.horizontal, JC.z(12))
        } else {
            section("Needs you", count: snapshot.needs.count, color: JC.amberText) {
                VStack(alignment: .leading, spacing: JC.z(6)) {
                    ForEach(snapshot.needs) { OverviewNeedRow(need: $0, actions: actions, live: live, canSend: canSend) }
                }
            }
        }
    }

    private func section(_ title: String, count: Int?, color: Color = JC.secondary,
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            HStack(spacing: JC.z(6)) {
                SectionLabel(title, color: color)
                if let count { Text("\(count)").font(JC.ui(JC.Size.caption, weight: .semibold)).monospacedDigit().foregroundStyle(JC.secondary) }
            }
            .padding(.horizontal, JC.z(12))
            content()
        }
    }

    private var railView: some View {
        VStack(alignment: .leading, spacing: JC.z(22)) {
            if !snapshot.accounts.isEmpty { OverviewAccounts(accounts: snapshot.accounts, idle: snapshot.idleAccounts) }
            if !devices.isEmpty { devicesView }
            if showBuild { build() }
        }
        .padding(JC.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .jcCard()
    }

    private var devicesView: some View {
        let limit = deviceLimit ?? devices.count
        return VStack(alignment: .leading, spacing: JC.z(8)) {
            HStack {
                SectionLabel("Devices")
                Spacer()
                Text("\(devices.count) of \(limit)").font(JC.ui(JC.Size.label)).monospacedDigit()
                    .foregroundStyle(devices.count >= limit ? JC.amberText : JC.secondary)
            }
            ForEach(devices) { d in
                HStack(spacing: JC.z(6)) {
                    Text(d.name.components(separatedBy: " \u{00B7} ").first ?? d.name).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(d.holderSessionID.flatMap { holderName($0) } ?? "free")
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                }
            }
        }
    }
}

// MARK: Needs you

/// One thing waiting on the user: what it is, whose it is, and the action when there is one.
private struct OverviewNeedRow: View {
    let need: OverviewNeed
    let actions: OverviewActions
    let live: @MainActor (SessionID) -> OverviewLive
    let canSend: Bool
    @State private var replying = false
    @State private var reply = ""
    @State private var hover = false
    @FocusState private var focused: Bool

    var body: some View {
        // Long answer labels move the buttons under the text instead of widening the row past its column.
        TextThenButtonsLayout(spacing: JC.z(12), minText: JC.z(220), indent: JC.z(28)) {
            HStack(alignment: .center, spacing: JC.z(12)) {
                icon.frame(width: JC.z(16))
                VStack(alignment: .leading, spacing: JC.z(3)) {
                    headline.font(JC.ui(JC.Size.body)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Text(context).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: open)
            }
            buttons.disabled(!canSend)
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 10))
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(hover ? JC.Fill.hover : Color.clear))
        .jcCard(tint)
        .onHover { hover = $0 }
        .help(help)
    }

    private var tint: Color {
        switch need {
        case .attention(let a, _, _): a.kind == .error ? JC.red : JC.amber
        case .spawns, .proposal: JC.coordinatorTint
        case .waiting: JC.amber
        }
    }

    @ViewBuilder private var icon: some View {
        let size = JC.ui(JC.Size.bodyLarge)
        switch need {
        case .attention(let a, _, _):
            switch a.kind {
            case .error: Image(systemName: "xmark.octagon.fill").font(size).foregroundStyle(JC.red)
            case .idle: Image(systemName: "bell.fill").font(size).foregroundStyle(JC.amber)
            case .question: Image(systemName: "questionmark.circle.fill").font(size).foregroundStyle(JC.amber)
            default: Image(systemName: "exclamationmark.circle.fill").font(size).foregroundStyle(JC.amber)
            }
        case .spawns: Image(systemName: "person.2.fill").font(JC.ui(JC.Size.body)).foregroundStyle(JC.coordinatorTint)
        case .proposal: Image(systemName: "sparkle").font(size).foregroundStyle(JC.coordinatorTint)
        case .waiting: Image(systemName: "hand.raised.fill").font(size).foregroundStyle(JC.amber)
        }
    }

    private var headline: Text {
        switch need {
        case .attention(let a, _, _): attentionText(a)
        case .spawns(let ps, _, _, _):
            spawnHeadline(ps.flatMap(\.spawn))
        case .proposal(let p, _, _): Text(p.title)
        case .waiting(_, let message): Text(message)
        }
    }

    private func spawnHeadline(_ list: [SpawnRequest]) -> Text {
        let names = list.map(\.title)
        let shown = names.prefix(4).joined(separator: ", ") + (names.count > 4 ? " and \(names.count - 4) more" : "")
        return Text(names.count == 1 ? "Start \(Text(shown).fontWeight(.semibold))?" : "Start \(names.count) agents: \(Text(shown).fontWeight(.semibold))?")
    }

    private var context: String {
        let dot = " \u{00B7} "
        switch need {
        case .attention(let a, let agent, _):
            return [agent.projectName, agent.title, age(a.createdAt)].joined(separator: dot)
        case .spawns(let ps, _, let project, let from):
            return [project, (from?.title ?? "An agent") + " asks", age(ps.last?.createdAt)].joined(separator: dot)
        case .proposal(let p, let project, let from):
            let what = switch p.kind {
            case .ship: "ready to ship"
            case .instructionEdit: "instruction edit"
            case .notice: "notice"
            case .idea: "idea"
            }
            return ([project, from?.title, what, age(p.createdAt)] as [String?]).compactMap { $0 }.joined(separator: dot)
        case .waiting(let agent, _):
            return [agent.projectName, agent.title, "waiting for your go-ahead", age(live(agent.id).updatedAt)].joined(separator: dot)
        }
    }

    private func age(_ d: Date?) -> String {
        guard let d else { return "" }
        let a = d.compactAge
        return a == "now" ? "just now" : a + " ago"
    }

    private var help: String {
        switch need {
        case .attention(let a, _, _): [a.title, a.detail].compactMap { $0 }.joined(separator: "\n")
        case .spawns(let ps, _, _, _): ps.flatMap(\.spawn).map { "\($0.title): \($0.prompt.prefix(200))" }.joined(separator: "\n\n")
        case .proposal(let p, _, _): p.body.isEmpty ? p.title : p.title + "\n\n" + p.body.prefix(400)
        case .waiting(_, let m): m
        }
    }

    @ViewBuilder private var buttons: some View {
        WrapLayout(spacing: JC.z(6)) {
            switch need {
            case .attention(let a, _, let dismissable):
                if replying {
                    TextField("Type an answer", text: $reply)
                        .textFieldStyle(.plain).font(JC.ui(JC.Size.bodySmall))
                        .focused($focused)
                        .padding(.horizontal, JC.z(10)).frame(width: JC.z(200), height: JC.controlHeight)
                        .glassSurface(.pill, cornerRadius: JC.Radius.row)
                        .onSubmit { send(a) }
                    Button("Send") { send(a) }
                        .buttonStyle(RectButtonStyle(kind: .filled(JC.amber, JC.amberInk), height: 28))
                        .disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
                    xButton("Cancel") { replying = false }
                } else {
                    ForEach(a.options.prefix(3)) { o in
                        Button(o.label) { actions.answer(a, o) }
                            .buttonStyle(RectButtonStyle(kind: o.isPrimary ? .filled(JC.amber, JC.amberInk) : .outline, height: 28))
                            .lineLimit(1)
                    }
                    if a.acceptsText {
                        Button("Reply") { replying = true; focused = true }
                            .buttonStyle(RectButtonStyle(kind: .outline, height: 28))
                    }
                    if a.options.isEmpty && !a.acceptsText { openButton(filled: !dismissable) }
                    if dismissable { xButton("Dismiss until the agent's state changes") { actions.dismiss(a) } }
                }
            case .spawns(let ps, _, _, _):
                Button(ps.flatMap(\.spawn).count == 1 ? "Start" : "Start all") { actions.resolve(ps.map(\.id), true) }
                    .buttonStyle(RectButtonStyle(kind: .filled(JC.coordinatorTint, JC.coordinatorInk), height: 28))
                openButton(filled: false)
                xButton(ps.count == 1 ? "Decline" : "Decline all") { actions.resolve(ps.map(\.id), false) }
            case .proposal(let p, _, _):
                Button(p.kind == .notice ? "OK" : "Approve") { actions.resolve([p.id], true) }
                    .buttonStyle(RectButtonStyle(kind: .filled(JC.coordinatorTint, JC.coordinatorInk), height: 28))
                openButton(filled: false)
                xButton("Dismiss") { actions.resolve([p.id], false) }
            case .waiting(let agent, let message):
                openButton(filled: true)
                xButton("Dismiss until the agent says something new") { actions.dismissWaiting(agent.session, message) }
            }
        }
    }

    private func openButton(filled: Bool) -> some View {
        Button("Open", action: open)
            .buttonStyle(RectButtonStyle(kind: filled ? .filled(JC.amber, JC.amberInk) : .outline, height: 28))
    }

    private func xButton(_ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark").font(JC.ui(JC.Size.tiny, weight: .bold)).frame(width: JC.z(24), height: JC.controlHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(JC.secondary).help(help).accessibilityLabel(help)
    }

    private func open() {
        switch need {
        case .attention(_, let a, _): actions.openSession(a.session)
        case .waiting(let a, let message):
            // Opening the agent is how the user answers it; the row has done its job.
            actions.dismissWaiting(a.session, message)
            actions.openSession(a.session)
        case .spawns(_, _, _, let from), .proposal(_, _, let from):
            if let s = from?.session { actions.openSession(s) } else { actions.openProject(need.projectID) }
        }
    }

    private func send(_ a: Attention) {
        let t = reply.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        actions.reply(a, t)
        replying = false; reply = ""
    }
}

// MARK: Agent rows

/// One line per agent: state, harness, name, project, what it is doing, age. Click opens it.
private struct OverviewAgentRow: View {
    let agent: OverviewAgent
    let live: @MainActor (SessionID) -> OverviewLive
    var showProject = true
    var muted = false
    let open: @MainActor (Session) -> Void
    @State private var hover = false

    var body: some View {
        let s = agent.session
        let l = live(s.id)
        Button { open(s) } label: {
            HStack(spacing: JC.z(10)) {
                AgentStateBadge(state: s.state, size: 11, quietDone: true).frame(width: JC.z(12))
                if s.isCoordinator {
                    Image(systemName: "safari").font(JC.ui(JC.Size.small, weight: .semibold)).foregroundStyle(JC.coordinatorTint).frame(width: JC.z(14))
                } else {
                    HarnessLogo(harnessID: s.harnessID, glyph: agent.glyph, size: 12).frame(width: JC.z(14))
                }
                Text(agent.title).font(JC.ui(JC.Size.body, weight: .medium)).lineLimit(1)
                    .frame(width: JC.z(112), alignment: .leading)
                Text(agent.projectName).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                    .frame(width: JC.z(92), alignment: .leading)
                    .opacity(showProject ? 1 : 0)
                detail(s, l).font(JC.ui(JC.Size.small)).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let p = l.contextPercent, p >= 85, s.state != .exited {
                    Text("context \(Int(p.rounded()))%").font(JC.ui(JC.Size.label)).monospacedDigit().foregroundStyle(JC.amberText)
                        .help("The context window is nearly full")
                }
                Text(l.updatedAt.compactAge).font(JC.ui(JC.Size.label)).monospacedDigit().foregroundStyle(JC.secondary)
                    .frame(width: JC.z(44), alignment: .trailing)
            }
            .padding(.horizontal, JC.z(12)).frame(minHeight: JC.z(32))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(hover ? JC.Fill.hover : Color.clear))
        .onHover { hover = $0 }
        .opacity(muted ? 0.6 : 1)
        .help("\(agent.account) \u{00B7} \(s.stateLabelWithLimit)")
    }

    private func detail(_ s: Session, _ l: OverviewLive) -> Text {
        if let v = agent.verification {
            return Text(v).foregroundStyle(v == "Verifying" ? JC.secondaryStrong : JC.amberText)
        }
        switch s.state {
        case .rateLimited:
            return Text(s.stateLabelWithLimit).foregroundStyle(JC.orange)
        case .error:
            return Text(l.lastMessage ?? l.activity ?? "Stopped on an error").foregroundStyle(JC.redText)
        case .waitingForResources:
            return Text(l.lastMessage ?? "Waiting for a slot").foregroundStyle(JC.secondary)
        case .working, .starting, .needsInput:
            return Text(l.activity ?? l.lastMessage ?? s.state.label.capitalized).foregroundStyle(JC.secondaryStrong)
        default:
            if s.usageLimit != nil { return Text(s.stateLabelWithLimit.capitalizedFirst).foregroundStyle(JC.orange) }
            return Text(l.lastMessage ?? s.state.label.capitalized).foregroundStyle(JC.secondary)
        }
    }
}

/// Agents whose turn is over, newest first. A few show; the rest and the ended ones fold.
private struct OverviewIdleSection: View {
    let resting: [OverviewAgent]
    let ended: [OverviewAgent]
    let live: @MainActor (SessionID) -> OverviewLive
    let open: @MainActor (Session) -> Void
    @State private var showAll = false
    @State private var showEnded = false

    private static var visible: Int { 5 }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            if !resting.isEmpty {
                HStack(spacing: JC.z(6)) {
                    SectionLabel("Idle")
                    Text("\(resting.count)").font(JC.ui(JC.Size.caption, weight: .semibold)).monospacedDigit().foregroundStyle(JC.secondary)
                }
                .padding(.horizontal, JC.z(12))
            }
            VStack(alignment: .leading, spacing: 0) {
                let shown = showAll ? resting : Array(resting.prefix(Self.visible))
                ForEach(shown) { OverviewAgentRow(agent: $0, live: live, open: open) }
                HStack(spacing: JC.z(16)) {
                    if resting.count > Self.visible {
                        fold(showAll ? "Show fewer" : "\(resting.count - Self.visible) more", open: showAll) { showAll.toggle() }
                    }
                    if !ended.isEmpty {
                        fold("\(ended.count) ended", open: showEnded) { showEnded.toggle() }
                    }
                }
                if showEnded {
                    ForEach(ended.prefix(40)) { OverviewAgentRow(agent: $0, live: live, muted: true, open: open) }
                }
            }
        }
    }

    private func fold(_ title: String, open: Bool, toggle: @escaping () -> Void) -> some View {
        Button { withAnimation(.smooth(duration: 0.2)) { toggle() } } label: {
            HStack(spacing: JC.z(5)) {
                DisclosureChevron(open: open)
                Text(title).font(JC.ui(JC.Size.label))
            }
            .foregroundStyle(JC.secondary)
            .padding(.horizontal, JC.z(12)).frame(height: JC.z(26))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Projects

/// A project: icon, name, what its agents are doing. Click opens it; + starts an agent.
private struct OverviewProjectTile: View {
    let item: OverviewProject
    let actions: OverviewActions
    @State private var hover = false

    var body: some View {
        let project = item.project
        Button { actions.openProject(project.id) } label: {
            HStack(spacing: JC.z(10)) {
                ProjectTile(name: project.name, colorHex: project.colorHex, size: 24, radius: 7, rootPath: project.rootPath)
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name).font(JC.ui(JC.Size.bodySmall, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Text(item.summary).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                }
                Spacer(minLength: 30)
            }
            .padding(JC.z(7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if hover {
                Button { actions.newAgent(project.id) } label: {
                    Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(JC.secondaryStrong)
                        .frame(width: JC.z(26), height: JC.z(26)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("New agent in \(project.name)").padding(.trailing, JC.z(6))
            }
        }
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(hover ? JC.Fill.hover : Color.clear))
        .opacity(item.busy ? 1 : 0.75)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Open") { actions.openProject(project.id) }
            Button("New agent…") { actions.newAgent(project.id) }
        }
        .help("Open \(project.name)")
    }
}

// MARK: Rail

/// Accounts with usage to show: logo, name, the 5-hour and weekly bars, and the 5-hour share.
/// Accounts with no usage yet are only counted. Details (resets, pace) are in the tooltip.
private struct OverviewAccounts: View {
    let accounts: [Account]
    let idle: Int

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(10)) {
            SectionLabel("Usage")
            VStack(spacing: JC.z(9)) {
                ForEach(accounts) { row($0) }
            }
            if idle > 0 {
                Text("\(idle) more \(idle == 1 ? "account" : "accounts") unused")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        }
    }

    private func row(_ a: Account) -> some View {
        let short = a.usage?.fraction
        let week = a.weeklyUsage?.fraction
        let main = short ?? week ?? 0
        let proj = (a.usage ?? a.weeklyUsage).flatMap { UsagePace.projectedFraction($0) }
        let hot = (proj ?? main) >= 0.8
        return HStack(spacing: JC.z(8)) {
            HarnessLogo(harnessID: a.harnessID, size: 12).frame(width: JC.z(14))
            Text(a.label).font(JC.ui(JC.Size.bodySmall)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            VStack(spacing: JC.z(3)) {
                if let short { bar(short, projected: proj, height: 3) }
                if let week { bar(week, projected: short == nil ? proj : nil, height: short == nil ? 3 : 2).opacity(short == nil ? 1 : 0.7) }
            }
            .frame(width: JC.z(48))
            HStack(spacing: JC.z(3)) {
                Text(short == nil ? "wk" : "5h").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
                Text("\(Int((main * 100).rounded()))%").font(JC.ui(JC.Size.small)).monospacedDigit()
                    .foregroundStyle(hot ? JC.amberText : JC.secondaryStrong)
            }
            .lineLimit(1).fixedSize()
            .frame(minWidth: JC.z(52), alignment: .trailing)
        }
        .contentShape(Rectangle())
        .help(help(a))
        .accessibilityElement(children: .combine)
    }

    private func bar(_ f: Double, projected: Double?, height: CGFloat) -> some View {
        SegmentBar(segments: [(f, UsagePace.color(f)),
                              (max(0, min(1, projected ?? f) - f), UsagePace.color(f).opacity(0.3))], height: height)
    }

    private func help(_ a: Account) -> String {
        func line(_ name: String, _ u: UsageSnapshot?) -> String? {
            guard let u, let f = u.fraction else { return nil }
            var t = "\(name): \(Int((f * 100).rounded()))%"
            if let r = u.resetsAt { t += ", resets \(r.formatted(date: .omitted, time: .shortened))" }
            if let p = UsagePace.projectionText(u) { t += ", on pace for \(p)" }
            return t
        }
        return ([a.label] + [line("5 hours", a.usage), line("Weekly", a.weeklyUsage)].compactMap { $0 }).joined(separator: "\n")
    }
}

/// The rail's build line ("Builds: 2 running, 3 waiting"), which opens the build queue. The only part
/// of the Overview that reads the system snapshot, and only shown while there are heavy jobs, so the
/// snapshot's CPU and memory ticks redraw just this.
private struct RailBuildSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let jobs = model.store.system?.heavyJobs ?? []
        let running = jobs.filter { $0.phase == .running }.count
        BuildQueueLine(running: running, waiting: jobs.count - running) { model.select(.builds) }
    }
}

/// Small header chip: pressure dot, memory and CPU. Click for swap, disk, devices and the build queue.
private struct MachineChip: View {
    @Environment(AppModel.self) private var model
    @State private var open = false

    var body: some View {
        if let s = model.store.system {
            Button { open.toggle() } label: {
                HStack(spacing: JC.z(7)) {
                    Dot(color: pressureColor(s.memoryPressure), size: 7)
                    Text("\(gb(s.memoryUsedBytes)) of \(Int((Double(s.memoryTotalBytes) / 1e9).rounded())) GB · CPU \(Int((s.cpuUsage * 100).rounded()))%")
                        .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).monospacedDigit()
                }
                .padding(.horizontal, JC.z(12)).frame(height: JC.z(32))
                .glassSurface(.pill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("This Mac. Click for details.")
            .popover(isPresented: $open, arrowEdge: .bottom) { details(s) }
        }
    }

    private func details(_ s: SystemSnapshot) -> some View {
        let running = s.heavyJobs.filter { $0.phase == .running }
        let queued = s.heavyJobs.count - running.count
        return VStack(alignment: .leading, spacing: JC.z(8)) {
            Text("This Mac").font(JC.ui(JC.Size.body, weight: .semibold))
            row("Memory", "\(gb(s.memoryUsedBytes)) of \(Int((Double(s.memoryTotalBytes) / 1e9).rounded())) GB · \(pressureText(s.memoryPressure))")
            row("CPU", "\(Int((s.cpuUsage * 100).rounded()))%")
            row("Swap", "\(gb(s.swapUsedBytes)) GB")
            row("Disk", "\(Int(Double(s.diskFreeBytes) / 1e9)) GB free")
            row("Thermal", s.thermal.rawValue)
            row("Devices", "\(s.devices.count) of \(s.maxDevices)" + (s.devices.isEmpty ? "" : " · " + s.devices.map(\.name).joined(separator: ", ")))
            row("Build", running.first.map { j in
                j.kind.rawValue + (j.sessionID.flatMap { model.store.session($0)?.title }.map { " · \($0)" } ?? "")
                    + (queued > 0 ? ", \(queued) queued" : "")
            } ?? (queued > 0 ? "\(queued) queued" : "idle"))
        }
        .padding(JC.z(16)).frame(width: JC.z(320), alignment: .leading)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).frame(width: JC.z(64), alignment: .leading)
            Text(v).font(JC.ui(JC.Size.small)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func gb(_ b: UInt64) -> String { String(format: "%.1f", Double(b) / 1e9) }
    private func pressureColor(_ p: MemoryPressure) -> Color {
        switch p { case .normal: JC.green; case .warning: JC.amber; case .critical: JC.red }
    }
    private func pressureText(_ p: MemoryPressure) -> String {
        switch p { case .normal: "pressure normal"; case .warning: "memory tight"; case .critical: "memory critical" }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
