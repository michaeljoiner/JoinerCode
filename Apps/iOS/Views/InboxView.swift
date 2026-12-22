import SwiftUI
import JoinerProtocol
import JoinerCore

/// Needs you: everything waiting on the owner, across every computer, as a queue. First the agents that
/// are stopped until an answer, then what can wait, each in the shared order (`NeedsYouOrder`). One item
/// is open; the rest are one line each. An answered one shrinks to a grey line and the next opens.
struct InboxView: View {
    @Environment(AppModel.self) private var model
    @State private var queue = InboxQueue()

    var body: some View {
        let entries = InboxEntry.all(model.computers)
        let ids = entries.map(\.id)
        NavigationStack {
            List {
                Text(summary)
                    .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
                section("Stopped until you answer", stopped: true, entries)
                section("When you have a minute", stopped: false, entries)
                if entries.isEmpty {
                    ContentUnavailableView("Nothing needs you", systemImage: "tray",
                                           description: Text("Questions, approvals and failures show up here."))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
            .hairlineList()
            .environment(\.defaultMinListRowHeight, 1)
            // The tab bar floats over the list: keep the last card clear of it.
            .contentMargins(.bottom, QI.Metric.buttonHeight + QI.Metric.space5, for: .scrollContent)
            .animation(.snappy, value: ids)
            .animation(.snappy, value: queue.openID(in: entries))
            .onChange(of: ids, initial: true) { _, new in queue.listChanged(to: new) }
            .onDisappear { queue.forgetAnswers() }
            .screenTitle("Needs you")
            .refreshable {
                await withTaskGroup(of: Void.self) { group in
                    for c in model.computers { group.addTask { await c.reconnect() } }
                }
            }
        }
    }

    /// "2 waiting, 3 working".
    private var summary: String {
        let waiting = model.inboxTotal
        let working = model.computers.reduce(0) { n, c in
            n + c.store.sessions.filter { $0.state == .working || $0.state == .starting }.count
        }
        return "\(waiting) waiting, \(working) working"
    }

    @ViewBuilder private func section(_ title: String, stopped: Bool, _ entries: [InboxEntry]) -> some View {
        let rows = queue.rows(entries, stopped: stopped)
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    switch row {
                    case .answer(let a): InboxAnswerRow(answer: a).hairlineRow()
                    case .entry(let e): entry(e, entries).hairlineRow().environment(e.computer)
                        // Under the titles on every row, whatever is inside an open one.
                        .alignmentGuide(.listRowSeparatorLeading) { _ in QI.Metric.space4 + 4 }
                    }
                }
            } header: { SectionLabel(title) }
        }
    }

    @ViewBuilder private func entry(_ e: InboxEntry, _ entries: [InboxEntry]) -> some View {
        let open = queue.openID(in: entries) == e.id
        let title = title(e, open: open)
        VStack(alignment: .leading, spacing: QI.Metric.space3) {
            InboxRowHeader(entry: e, title: title, who: who(e), open: open) { queue.toggle(e.id, in: entries) }
            if open {
                Group {
                    switch e.item {
                    case .attention(let a): RequestCard(attention: a, session: e.computer.store.session(a.sessionID), place: .inbox)
                    case .proposal(let p): ProposalCard(proposal: p, inQueue: true)
                    }
                }
                .padding(.leading, QI.Metric.space4 + 4)
                .disabled(queue.settling)
                .environment(\.answerSink, queue.sink(for: e, title: title, in: entries))
            }
        }
    }

    private func title(_ e: InboxEntry, open: Bool) -> String {
        switch e.item {
        case .attention(let a):
            if a.failure != nil { return a.title }
            let s = RequestSummary(a)
            return open ? s.headline : s.rowTitle
        case .proposal(let p): return p.title
        }
    }

    /// "Sync fix · 4m", with the computer first when there are several.
    private func who(_ e: InboxEntry) -> String {
        let sid: SessionID? = switch e.item { case .attention(let a): a.sessionID; case .proposal(let p): p.sessionID }
        let agent = sid.flatMap { e.computer.store.session($0)?.displayTitle }
        return [model.computers.count > 1 ? e.computer.name : nil, agent, e.item.createdAt.compactAge]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// A proposal from a coordinator or an agent: agents to start, new work, a PR to ship or an
/// instruction file edit. Nothing in it happens until the owner approves.
struct ProposalCard: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var proposal: Proposal
    /// In a list: the first lines and a Details link. On its sheet: everything.
    var compact = true
    /// In the Inbox's queue, whose row above already says who asks and what.
    var inQueue = false
    var onResolved: () -> Void = {}
    @Environment(\.answerSink) private var sink
    @State private var busy = false

    var body: some View {
        let store = computer?.store
        let asker = proposal.sessionID.flatMap { store?.session($0) }
        VStack(alignment: .leading, spacing: QI.Metric.space3) {
            if !inQueue { HStack(spacing: QI.Metric.space2) {
                if let asker {
                    HarnessLogo(harnessID: asker.harnessID, glyph: store?.harness(asker.harnessID)?.glyph ?? "terminal", size: QI.Metric.glyph)
                }
                Text(header(asker)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
                Spacer(minLength: QI.Metric.space1)
                Text(relative(proposal.createdAt)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
            Text(proposal.title).font(QI.Typo.rowStrong).foregroundStyle(QI.text).lineLimit(compact ? 2 : nil) }
            ForEach(Array(proposal.spawn.prefix(compact ? 3 : proposal.spawn.count).enumerated()), id: \.offset) { _, spawn in
                HStack(spacing: QI.Metric.space2) {
                    HarnessLogo(harnessID: spawn.harnessID, glyph: store?.harness(spawn.harnessID)?.glyph ?? "terminal", size: QI.Metric.glyph)
                    Text(spawnLine(spawn)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            if compact, proposal.spawn.count > 3 {
                Text("and \(proposal.spawn.count - 3) more").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
            if !proposal.tasks.isEmpty {
                Text(proposal.tasks.count == 1 ? "Task: \(proposal.tasks[0])" : "\(proposal.tasks.count) tasks: \(proposal.tasks.joined(separator: ", "))")
                    .font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(compact ? 2 : nil)
            }
            if let diff = proposal.diff, !diff.isEmpty {
                Text(diff).font(QI.Typo.code).foregroundStyle(QI.text)
                    .lineLimit(compact ? 4 : nil)
                    .padding(QI.Metric.space3).frame(maxWidth: .infinity, alignment: .leading)
                    .background(QI.inset, in: RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
            }
            if !proposal.body.isEmpty {
                Text(proposal.body).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(compact ? 2 : nil)
            }
            controls
        }
        .padding(.vertical, QI.Metric.space1)
        .contentShape(Rectangle())
        .onTapGesture { if compact { model.openProposal(proposal.id, on: computer?.id) } }
        .disabled(busy)
    }

    @ViewBuilder private var controls: some View {
        let oneTap = AppModel.approvesWithOneTap(proposal)
        HStack(spacing: QI.Metric.space2) {
            // A notice only reports something: Dismiss is its whole answer.
            if proposal.kind != .notice {
                Button(approveLabel) { submit(approve: true) }
                    .buttonStyle(PrimaryButtonStyle.answer)
            }
            Button("Dismiss") { submit(approve: false) }.buttonStyle(NeutralButtonStyle())
            if compact || proposal.sessionID != nil {
                Menu {
                    if compact {
                        Button { model.openProposal(proposal.id, on: computer?.id) } label: { Label("Details", systemImage: "doc.text") }
                    }
                    if let sid = proposal.sessionID {
                        Button { model.openAgent(sid, on: computer?.id) } label: { Label("Open agent", systemImage: "arrow.up.forward") }
                    }
                } label: { MoreButtonLabel() }
                .accessibilityLabel("More")
            }
        }
        if !oneTap {
            Label("Face ID required to approve.", systemImage: "faceid")
                .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
        }
    }

    private var approveLabel: String {
        switch proposal.kind {
        case .idea:
            let n = proposal.spawn.count
            return n == 0 ? "Approve" : n == 1 ? "Start" : "Start \(n)"
        case .ship: return "Ship"
        case .instructionEdit: return "Apply"
        case .notice: return "OK"
        }
    }

    private var outcome: String {
        switch proposal.kind {
        case .idea:
            let n = proposal.spawn.count
            return n == 0 ? "Approved" : n == 1 ? "Started" : "Started \(n) agents"
        case .ship: return "Approved to ship"
        case .instructionEdit: return "Applied"
        case .notice: return "OK"
        }
    }

    private func header(_ asker: Session?) -> String {
        let project = computer?.store.project(proposal.projectID)?.name ?? ""
        return [project, asker?.displayTitle ?? "Proposal"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func spawnLine(_ s: SpawnRequest) -> String {
        let harness = computer?.store.harness(s.harnessID)?.displayName ?? s.harnessID
        return [s.title, harness, s.model].compactMap { $0 }.joined(separator: " · ")
    }

    private func submit(approve: Bool) {
        busy = true
        let sink = sink
        sink?.begin(approve ? outcome : "Dismissed")
        Task {
            let ok = await computer?.resolve(proposal, approve: approve) ?? false
            sink?.end(ok)
            busy = false
            if ok { onResolved() }
        }
    }
}
