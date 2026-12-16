import SwiftUI
import JoinerProtocol
import JoinerCore

/// Needs you: everything waiting on the owner, across every computer, in the shared order
/// (`NeedsYouOrder`): questions and permission requests, then proposals, then failures, then idle
/// prompts, oldest first in each. Grouped by computer when there are two or more, so nothing waits
/// unseen on a computer whose page isn't showing.
struct InboxView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                Text(summary)
                    .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
                let grouped = model.computers.count > 1
                ForEach(model.computers) { c in
                    if grouped {
                        if c.inboxCount > 0 {
                            Section {
                                InboxItems(computer: c)
                            } header: {
                                HStack(spacing: 6) {
                                    ComputerGlyph(kind: c.kind, size: 12)
                                    SectionLabel(c.name)
                                }
                            }
                        }
                    } else {
                        InboxItems(computer: c)
                    }
                }
                if model.inboxTotal == 0 {
                    ContentUnavailableView("Nothing needs you", systemImage: "tray",
                                           description: Text("Questions, approvals and failures show up here."))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
            .hairlineList()
            // The tab bar floats over the list: keep the last card clear of it.
            .contentMargins(.bottom, QI.Metric.buttonHeight + QI.Metric.space5, for: .scrollContent)
            // A request answered on the computer or another phone slides out instead of vanishing.
            .animation(.snappy, value: model.computers.flatMap { c in c.store.attention.map { c.id + $0.id } })
            .animation(.snappy, value: model.computers.flatMap { c in c.openProposals.map { c.id + $0.id } })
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
}

/// One computer's cards and proposals as one list in `NeedsYouOrder`, with that computer in the
/// environment for the cards.
private struct InboxItems: View {
    var computer: Computer

    var body: some View {
        let store = computer.store
        ForEach(NeedsYouOrder.merged(attention: store.attention, proposals: computer.openProposals)) { item in
            switch item {
            case .attention(let a):
                RequestCard(attention: a, session: store.session(a.sessionID), place: .inbox)
                    .hairlineRow()
                    .environment(computer)
            case .proposal(let p):
                ProposalCard(proposal: p).hairlineRow().environment(computer)
            }
        }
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
    var onResolved: () -> Void = {}
    @State private var busy = false

    var body: some View {
        let store = computer?.store
        let asker = proposal.sessionID.flatMap { store?.session($0) }
        VStack(alignment: .leading, spacing: QI.Metric.space3) {
            HStack(spacing: QI.Metric.space2) {
                if let asker {
                    HarnessLogo(harnessID: asker.harnessID, glyph: store?.harness(asker.harnessID)?.glyph ?? "terminal", size: QI.Metric.glyph)
                }
                Text(header(asker)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
                Spacer(minLength: QI.Metric.space1)
                Text(relative(proposal.createdAt)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
            Text(proposal.title).font(QI.Typo.rowStrong).foregroundStyle(QI.text).lineLimit(compact ? 2 : nil)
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
            // A notice only reports something: Dismiss is its whole answer. Approving answers a waiting
            // agent, so it carries the attention color.
            if proposal.kind != .notice {
                Button(approveLabel) { submit(approve: true) }
                    .buttonStyle(PrimaryButtonStyle(tint: QI.attention, foreground: QI.onAttention))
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
        Task {
            let ok = await computer?.resolve(proposal, approve: approve) ?? false
            busy = false
            if ok { onResolved() }
        }
    }
}
