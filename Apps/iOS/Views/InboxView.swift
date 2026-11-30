import SwiftUI
import JoinerProtocol

/// Everything waiting on the owner, across every computer. Grouped by computer when there are two
/// or more, so nothing waits unseen on a computer whose page isn't showing.
struct InboxView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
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
                    ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle",
                                           description: Text("Agents that need an answer show up here."))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
            .hairlineList()
            // A request answered on the computer or another phone slides out instead of vanishing.
            .animation(.snappy, value: model.computers.flatMap { c in c.store.attention.map { c.id + $0.id } })
            .animation(.snappy, value: model.computers.flatMap { c in c.openProposals.map { c.id + $0.id } })
            .screenTitle("Inbox")
            .refreshable {
                await withTaskGroup(of: Void.self) { group in
                    for c in model.computers { group.addTask { await c.reconnect() } }
                }
            }
        }
    }
}

/// One computer's proposals and requests, with that computer in the environment for the cards.
private struct InboxItems: View {
    var computer: Computer

    var body: some View {
        let store = computer.store
        let items = store.attention.sorted { $0.createdAt > $1.createdAt }
        // Proposals first: nothing they ask for starts until someone answers.
        ForEach(computer.openProposals) { p in
            ProposalCard(proposal: p).hairlineRow().environment(computer)
        }
        ForEach(items) { a in
            RequestCard(attention: a, session: store.session(a.sessionID), place: .inbox)
                .hairlineRow()
                .environment(computer)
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let asker {
                    HarnessLogo(harnessID: asker.harnessID, glyph: store?.harness(asker.harnessID)?.glyph ?? "terminal", size: 22)
                }
                Text(header(asker)).font(.subheadline.weight(.semibold)).foregroundStyle(JC.text).lineLimit(1)
                Spacer(minLength: 4)
                Text(relative(proposal.createdAt)).font(.footnote).foregroundStyle(JC.text2)
            }
            Text(proposal.title).font(.body).foregroundStyle(JC.text)
            ForEach(Array(proposal.spawn.enumerated()), id: \.offset) { _, spawn in
                HStack(spacing: 8) {
                    HarnessLogo(harnessID: spawn.harnessID, glyph: store?.harness(spawn.harnessID)?.glyph ?? "terminal", size: 18)
                    Text(spawnLine(spawn)).font(.subheadline).foregroundStyle(JC.text2).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            if !proposal.tasks.isEmpty {
                Text(proposal.tasks.count == 1 ? "Task: \(proposal.tasks[0])" : "\(proposal.tasks.count) tasks: \(proposal.tasks.joined(separator: ", "))")
                    .font(.subheadline).foregroundStyle(JC.text2).lineLimit(compact ? 2 : nil)
            }
            if let diff = proposal.diff, !diff.isEmpty {
                Text(diff).font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    .lineLimit(compact ? 8 : nil)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if !proposal.body.isEmpty {
                Text(proposal.body).font(.subheadline).foregroundStyle(JC.text2).lineLimit(compact ? 3 : nil)
            }
            controls
            if compact {
                Button("Details") { model.openProposal(proposal.id, on: computer?.id) }
                    .font(.subheadline).foregroundStyle(JC.accent)
            }
        }
        .padding(.vertical, 4)
        .disabled(busy)
    }

    @ViewBuilder private var controls: some View {
        let oneTap = AppModel.approvesWithOneTap(proposal)
        HStack(spacing: 10) {
            Button("Dismiss") { submit(approve: false) }.buttonStyle(NeutralButtonStyle())
            // A notice only reports something: Dismiss is its whole answer.
            if proposal.kind != .notice {
                Button(approveLabel) { submit(approve: true) }
                    .buttonStyle(PrimaryButtonStyle(tint: JC.amber, foreground: JC.amberInk))
            }
        }
        if !oneTap {
            Label("Face ID required to approve.", systemImage: "faceid")
                .font(.footnote).foregroundStyle(JC.text2)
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
        return [project, asker?.title ?? "Proposal"].filter { !$0.isEmpty }.joined(separator: " · ")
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
