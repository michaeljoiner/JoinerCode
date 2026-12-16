import SwiftUI
import JoinerProtocol

/// Open proposals above the coordinator transcript. Approve and Dismiss send `resolveProposal`.
/// "Review" opens a read-only detail sheet with the same two actions; "Edit" opens `ProposalEditor`.
struct ProposalStrip: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var detail: Proposal?
    /// The proposal being edited. Held here, not on the card, so the sheet survives `ViewThatFits`
    /// swapping layouts and the card going away when the proposal resolves elsewhere.
    @State private var editing: Proposal?

    var body: some View {
        let open = Array(model.store.openProposals(in: project.id).prefix(6))
        Group {
            if !open.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) { cards(open, flexible: true) }
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 10) { cards(open, flexible: false) }
                    }
                    .scrollIndicators(.never)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.smooth(duration: 0.25), value: open.map(\.id))
        .sheet(item: $detail) { p in ProposalDetail(proposal: p) }
        .sheet(item: $editing) { p in ProposalEditor(proposal: p) }
    }

    @ViewBuilder
    private func cards(_ open: [Proposal], flexible: Bool) -> some View {
        ForEach(open) { p in
            ProposalCard(proposal: p, onReview: { detail = p }, onEdit: { editing = p })
                .frame(minWidth: flexible ? 240 : JC.Width.tile, idealWidth: JC.Width.tile, maxWidth: JC.Width.tile + 40)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }
}

extension Proposal.Kind {
    /// The fill of a proposal's approve button: every card's one filled button is `attention`.
    var accent: Color { QI.attention }
    var labelColor: Color { QI.textMuted }
    var approveLabel: String { verb }
    var dismissLabel: String { "Dismiss" }
    var approveInk: Color { QI.onAttention }
}

/// An open proposal above the coordinator's transcript, as the shared card. Approve and Dismiss send
/// `resolveProposal` and wait for the daemon, so a rejection (a failed PR, a stale proposal) shows here.
struct ProposalCard: View {
    @Environment(AppModel.self) private var model
    let proposal: Proposal
    var onReview: () -> Void
    var onEdit: () -> Void
    @State private var resolving = false
    @State private var failure: String?

    private var heading: String {
        switch proposal.kind {
        case .idea: "Idea from \(origin)"
        case .ship: "Ready to ship"
        case .instructionEdit: "Instruction edit"
        case .notice: "Notice"
        }
    }
    private var origin: String {
        guard let id = proposal.sessionID, let s = model.store.session(id) else { return "Coordinator" }
        return s.isCoordinator ? "Coordinator" : s.title
    }
    private var summary: String {
        var parts: [String] = []
        if !proposal.tasks.isEmpty { parts.append("\(proposal.tasks.count) task\(proposal.tasks.count == 1 ? "" : "s")") }
        if !proposal.spawn.isEmpty { parts.append("\(proposal.spawn.count) agent\(proposal.spawn.count == 1 ? "" : "s")") }
        if let p = proposal.path { parts.append(p) }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// The card's buttons: the shared proposal card, with Edit in "..." where the proposal can change.
    private var spec: NeedCardSpec {
        var spec = NeedCardSpec.proposal(proposal, hasAsker: false)
        if proposal.kind != .notice { spec.overflow.append(NeedCardButton("Edit", .edit)) }
        return spec
    }

    var body: some View {
        NeedCard(spec: spec, context: heading, placement: .reader, enabled: !resolving, perform: { action in
            switch action {
            case .resolve(let approve): resolve(approve: approve)
            case .details: onReview()
            case .edit: onEdit()
            default: break
            }
        }) {
            VStack(alignment: .leading, spacing: JC.z(6)) {
                if !proposal.body.isEmpty {
                    Text(proposal.body).font(QI.Typo.row).foregroundStyle(QI.textMuted)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                if !summary.isEmpty {
                    Text(summary).font(QI.Typo.code).foregroundStyle(QI.textMuted).lineLimit(1).truncationMode(.middle)
                }
                if let failure {
                    Text(failure).font(QI.Typo.secondary).foregroundStyle(QI.errorText).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Approve or dismiss, waiting for the daemon so a rejection shows here.
    private func resolve(approve: Bool) {
        guard !resolving else { return }
        resolving = true; failure = nil
        Task {
            defer { resolving = false }
            do { _ = try await model.store.request(.resolveProposal(id: proposal.id, approve: approve)) }
            catch { failure = error.localizedDescription }
        }
    }
}

/// Read-only detail with Approve and Dismiss. The card's Edit button changes a proposal first.
struct ProposalDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let proposal: Proposal
    @State private var resolving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(proposal.title).font(JC.ui(JC.Size.sheetTitle, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !proposal.body.isEmpty { Text(proposal.body).font(QI.Typo.row).foregroundStyle(QI.textMuted) }
                    if !proposal.tasks.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionLabel("Tasks to create")
                            ForEach(Array(proposal.tasks.enumerated()), id: \.offset) { _, t in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("•").foregroundStyle(JC.secondary)
                                    Text(t).font(JC.ui(JC.Size.body))
                                }
                            }
                        }
                    }
                    if !proposal.spawn.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionLabel("Agents to start")
                            ForEach(Array(proposal.spawn.enumerated()), id: \.offset) { _, r in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(r.title) · \(model.store.harness(r.harnessID)?.shortName ?? r.harnessID)"
                                         + (r.accountID.flatMap { id in model.store.accounts.first { $0.id == id }?.label }.map { " · \($0)" } ?? "")
                                         + (r.useWorktree ? " · worktree" : ""))
                                        .font(JC.ui(JC.Size.body, weight: .medium))
                                    Text(r.prompt).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).lineLimit(4)
                                }
                            }
                        }
                    }
                    if let path = proposal.path {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionLabel("File")
                            Text(path).font(JC.mono(JC.Size.small))
                        }
                    }
                    if let diff = proposal.diff, !diff.isEmpty {
                        Text(diff).font(JC.mono(JC.Size.label)).textSelection(.enabled)
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow).fill(QI.inset))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if let failure {
                    Text(failure).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText).lineLimit(2)
                }
                Spacer()
                Button("Dismiss proposal") { resolve(approve: false) }
                    .buttonStyle(NeedCardButtonStyle(filled: false))
                    .disabled(resolving)
                Button(proposal.kind.verb) { resolve(approve: true) }
                    .buttonStyle(NeedCardButtonStyle(filled: true))
                    .disabled(resolving)
                Button("Close") { dismiss() }.buttonStyle(RectButtonStyle(kind: .plain))
            }
        }
        .padding(20).frame(width: 520, height: 420)
    }

    private func resolve(approve: Bool) {
        guard !resolving else { return }
        resolving = true; failure = nil
        Task {
            defer { resolving = false }
            do {
                _ = try await model.store.request(.resolveProposal(id: proposal.id, approve: approve))
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
