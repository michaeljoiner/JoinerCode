import SwiftUI
import JoinerProtocol
import JoinerCore

// The Inbox's cards and the Details sheet they open. Both read one `InboxItem`, so the sheet offers
// what the card offers and only shows more of it.

/// One thing waiting on the user, as the card and the sheet show it.
@MainActor
struct InboxItem {
    let need: OverviewNeed
    let project: Project?
    let actions: OverviewActions
    let live: @MainActor (SessionID) -> OverviewLive

    var spec: NeedCardSpec {
        switch need {
        case .attention(let a, let agent, let dismissable):
            let models = a.failure?.kind == ChatFailure.model ? actions.models(agent.session) : []
            return NeedCardSpec.attention(a, dismissable: dismissable, placement: .overview, models: models)
        case .spawns(let ps, _, _, let from): return NeedCardSpec.spawns(ps, hasAsker: from != nil)
        case .proposal(let p, _, let from): return NeedCardSpec.proposal(p, hasAsker: from != nil)
        case .waiting(_, let message): return NeedCardSpec.waiting(message: message)
        }
    }

    var header: NeedCardHeader {
        func header(_ name: String, _ who: String?, _ tag: String, _ tone: NeedCardHeader.Tone = .plain, _ at: Date?) -> NeedCardHeader {
            NeedCardHeader(project: name, colorHex: project?.colorHex ?? "#8E8E93", rootPath: project?.rootPath, who: who,
                           tag: tag, tone: tone, age: Self.age(at))
        }
        switch need {
        case .attention(let a, let agent, _):
            let (tag, tone): (String, NeedCardHeader.Tone) = switch spec.kind {
            case .permission: ("Permission", .attention)
            case .plan: ("Plan", .attention)
            case .question: ("Question", .attention)
            case .failure: ("Failed", .error)
            case .terminalOnly: ("Terminal prompt", .attention)
            case .notice: ("Notice", .plain)
            case .idle, .proposal: ("Waiting", .plain)
            }
            return header(agent.projectName, agent.title, tag, tone, a.createdAt)
        case .spawns(let ps, _, let name, let from):
            let n = ps.reduce(0) { $0 + $1.spawn.count }
            return header(name, from?.title, n == 1 ? "New agent" : "\(n) new agents", .accent, ps.last?.createdAt)
        case .proposal(let p, let name, let from):
            let tag = switch p.kind {
            case .ship: "Ready to ship"
            case .instructionEdit: "Instruction edit"
            case .notice: "Notice"
            case .idea: "Idea"
            }
            return header(name, from?.title, tag, p.kind == .notice ? .plain : .accent, p.createdAt)
        case .waiting(let agent, _):
            return header(agent.projectName, agent.title, "Go-ahead", .attention, live(agent.id).updatedAt)
        }
    }

    func perform(_ action: NeedCardAction) {
        if action == .details { actions.details(need); return }
        switch need {
        case .attention(let a, _, _): actions.attention(action, a)
        case .spawns(let ps, _, _, _): resolve(action, ps.map(\.id))
        case .proposal(let p, _, _): resolve(action, [p.id])
        case .waiting(let agent, let message):
            switch action {
            case .openAgent:
                // Opening the agent is how the user answers it; the card has done its job.
                actions.dismissWaiting(agent.session, message)
                actions.openSession(agent.session)
            case .dismiss: actions.dismissWaiting(agent.session, message)
            default: break
            }
        }
    }

    private func resolve(_ action: NeedCardAction, _ ids: [ProposalID]) {
        switch action {
        case .resolve(let approve): actions.resolve(ids, approve)
        case .openCoordinator, .openAgent:
            switch need {
            case .spawns(_, _, _, let from), .proposal(_, _, let from):
                if let s = from?.session { actions.openSession(s) } else { actions.openProject(need.projectID) }
            default: break
            }
        default: break
        }
    }

    private static func age(_ d: Date?) -> String {
        guard let d else { return "" }
        let a = d.compactAge
        return a == "now" ? "just now" : a + " ago"
    }
}

/// One Inbox card: whose it is, what it asks, and the start of what it's about.
struct InboxCard: View {
    let item: InboxItem
    let canSend: Bool
    let focus: NeedCardFocus

    var body: some View {
        // A go-ahead is answered in the agent, so it works while the daemon is away.
        let enabled = if case .waiting = item.need { true } else { canSend }
        NeedCard(spec: item.spec, header: item.header, enabled: enabled, focus: focus, perform: { item.perform($0) }) {
            switch item.need {
            case .attention(let a, _, _): NeedCardAttentionBody(attention: a, compact: true)
            case .spawns(let ps, _, _, _):
                let all = ps.flatMap(\.spawn)
                VStack(alignment: .leading, spacing: JC.z(8)) {
                    ForEach(Array(all.prefix(Self.shownAgents).enumerated()), id: \.offset) { _, r in
                        InboxSpawn(request: r, named: all.count > 1, meta: item.actions.spawnMeta(r), full: false)
                    }
                    if all.count > Self.shownAgents {
                        Text("and \(all.count - Self.shownAgents) more").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                    }
                }
                .inboxInset()
            case .proposal(let p, _, _):
                if !p.body.isEmpty { muted(p.body, lines: 3) }
            case .waiting(_, let message):
                let rest = NeedCardSpec.split(message).rest
                if !rest.isEmpty { muted(rest.oneLine, lines: 2) }
            }
        }
    }

    private static let shownAgents = 4

    private func muted(_ s: String, lines: Int) -> some View {
        Text(s).font(QI.Typo.row).foregroundStyle(QI.textMuted).lineLimit(lines).fixedSize(horizontal: false, vertical: true)
    }
}

/// An agent somebody asked to start: its harness, name and settings, and its instructions (the start of
/// them on a card, all of them in Details).
struct InboxSpawn: View {
    let request: SpawnRequest
    /// Shows the agent's name; off when the card's title already says it.
    let named: Bool
    let meta: String
    let full: Bool

    var body: some View {
        let row = VStack(alignment: .leading, spacing: JC.z(full ? 8 : 3)) {
            HStack(spacing: JC.z(7)) {
                HarnessLogo(harnessID: request.harnessID, size: QI.Metric.glyph)
                if named { Text(request.title).font(QI.Typo.rowStrong).foregroundStyle(QI.text).lineLimit(1) }
                Text(meta).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
            }
            if full {
                MarkdownView(source: request.prompt)
            } else {
                Text(request.prompt.oneLine).font(QI.Typo.row).foregroundStyle(QI.textMuted)
                    .lineLimit(named ? 1 : 2).fixedSize(horizontal: false, vertical: true)
            }
        }
        // On a card the agents share one box; in Details each has its own.
        if full { row.inboxInset() } else { row }
    }
}

private extension View {
    func inboxInset() -> some View {
        padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
    }
}

// MARK: Details

/// Everything about one Inbox card, with nothing cut off, and the card's own answers under it.
struct InboxDetail: View {
    @Environment(\.dismiss) private var dismiss
    let item: InboxItem
    let canSend: Bool
    @State private var resolving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: JC.z(10)) {
                NeedCardHeaderRow(header: item.header)
                Text(item.spec.title).font(QI.Typo.title).foregroundStyle(QI.text)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .padding(JC.z(20))
            Divider().overlay(QI.separator)
            ScrollView {
                VStack(alignment: .leading, spacing: JC.z(16)) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(JC.z(20))
            }
            Divider().overlay(QI.separator)
            footer.padding(.horizontal, JC.z(20)).padding(.vertical, JC.z(14))
        }
        .frame(width: JC.z(640), height: JC.z(520))
        .background(QI.panel)
    }

    @ViewBuilder private var content: some View {
        switch item.need {
        case .attention(let a, _, _): attention(a)
        case .spawns(let ps, _, _, _):
            let all = ps.flatMap(\.spawn)
            ForEach(ps.filter { !$0.body.isEmpty }) { p in MarkdownView(source: p.body) }
            ForEach(Array(all.enumerated()), id: \.offset) { _, r in
                InboxSpawn(request: r, named: all.count > 1, meta: item.actions.spawnMeta(r), full: true)
            }
            tasks(ps.flatMap(\.tasks))
        case .proposal(let p, _, _):
            if !p.body.isEmpty { MarkdownView(source: p.body) }
            tasks(p.tasks)
            if let path = p.path { section("File") { code(abbreviatedPath(path)) } }
            if let diff = p.diff, !diff.isEmpty { section("Change") { code(diff) } }
        case .waiting(_, let message): MarkdownView(source: message)
        }
    }

    @ViewBuilder private func attention(_ a: Attention) -> some View {
        if let plan = a.planMarkdown, !plan.isEmpty {
            MarkdownView(source: plan)
        } else {
            let s = AttentionSummary(a)
            switch s.body {
            case .command(let c): code(c)
            case .file(let path, let diff):
                code(abbreviatedPath(path))
                if !diff.isEmpty { AttentionDiff(lines: diff) }
            case .text: if let d = a.failure?.detail ?? a.detail, !d.isEmpty { MarkdownView(source: d) }
            }
            if let note = s.note, !note.isEmpty { Text(note).font(QI.Typo.row).foregroundStyle(QI.textMuted).textSelection(.enabled) }
        }
    }

    @ViewBuilder private func tasks(_ list: [String]) -> some View {
        if !list.isEmpty {
            section("Tasks to create") {
                ForEach(Array(list.enumerated()), id: \.offset) { _, t in
                    Label(t, systemImage: "circle").font(QI.Typo.row).foregroundStyle(QI.text)
                }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: JC.z(6)) { SectionLabel(title); body() }
    }

    private func code(_ s: String) -> some View {
        Text(s).font(QI.Typo.code).foregroundStyle(QI.text).textSelection(.enabled)
            .padding(JC.z(10)).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
    }

    /// The card's answers that need no more input. One that does (a typed reply, plan changes) stays on the card.
    private var footer: some View {
        let spec = item.spec
        return HStack(spacing: JC.z(QI.Metric.space2)) {
            Button("Close") { dismiss() }.buttonStyle(NeedCardButtonStyle(look: .plain)).keyboardShortcut(.cancelAction)
            if let failure { Text(failure).font(QI.Typo.secondary).foregroundStyle(QI.errorText).lineLimit(2) }
            Spacer(minLength: JC.z(8))
            if resolving { JCSpinner(size: 12) }
            if let s = spec.secondary, !s.action.isLocal { button(s, .quiet) }
            if let p = spec.primary, !p.action.isLocal { button(p, .filled) }
        }
        .disabled(resolving)
    }

    private func button(_ b: NeedCardButton, _ look: NeedCardButtonStyle.Look) -> some View {
        let needsDaemon = if case .waiting = item.need { false } else { true }
        return Button(b.title) { run(b.action) }.buttonStyle(NeedCardButtonStyle(look: look)).disabled(needsDaemon && !canSend)
    }

    /// Proposals wait for the daemon, so a refusal (a failed PR, a stale proposal) shows here.
    private func run(_ action: NeedCardAction) {
        let ids: [ProposalID]
        switch item.need {
        case .spawns(let ps, _, _, _): ids = ps.map(\.id)
        case .proposal(let p, _, _): ids = [p.id]
        default: ids = []
        }
        guard case .resolve(let approve) = action, !ids.isEmpty else { item.perform(action); dismiss(); return }
        resolving = true; failure = nil
        Task {
            failure = await item.actions.resolveNow(ids, approve)
            resolving = false
            if failure == nil { dismiss() }
        }
    }
}

extension String {
    /// Markdown as running text, for a preview of a few lines: no heading, list, bold or code marks,
    /// and single spaces for line breaks.
    var oneLine: String {
        split(whereSeparator: \.isNewline).map { line in
            var l = Substring(line.trimmingCharacters(in: .whitespaces))
            if l.hasPrefix("#") { l = l.drop { $0 == "#" } }
            else if l.hasPrefix("- ") || l.hasPrefix("* ") { l = l.dropFirst(2) }
            return l.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                .split(separator: " ").joined(separator: " ")
        }
        .filter { !$0.isEmpty }.joined(separator: " ")
    }
}
