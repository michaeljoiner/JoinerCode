import SwiftUI
import JoinerProtocol

/// One request on its own sheet, opened from a notification or the agent screen's Answer bar.
struct ApprovalSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    var attentionID: AttentionID

    var body: some View {
        let store = computer?.store
        let attention = store?.attention.first { $0.id == attentionID }
        let session = attention.flatMap { store?.session($0.sessionID) }
        VStack(alignment: .leading, spacing: 14) {
            if let attention {
                ScrollView {
                    // A question can come back with the next one under the same id (Claude's multi-question
                    // menu), so the sheet closes when the attention is gone, not on every answer.
                    RequestCard(attention: attention, session: session, place: .sheet) {
                        if attention.kind == .permission || attention.failure != nil { dismiss() }
                    }
                }
                Spacer(minLength: 0)
            } else {
                Spacer()
                Text("This request was already handled.").font(QI.Typo.rowStrong).foregroundStyle(QI.text).frame(maxWidth: .infinity)
                Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle())
                Spacer()
            }
        }
        .padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 12)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(QI.panel)
        // Answered on the Mac, in the terminal or on another phone: the Mac resolves it and the sheet goes.
        .onChange(of: attention == nil) { _, gone in if gone { dismiss() } }
    }
}

/// One proposal in full, from a notification or the Details link.
struct ProposalSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    var proposalID: ProposalID

    var body: some View {
        let proposal = computer?.store.proposals.first { $0.id == proposalID && $0.state == .open }
        VStack(alignment: .leading, spacing: 14) {
            if let proposal {
                ScrollView {
                    ProposalCard(proposal: proposal, compact: false) { dismiss() }
                }
            } else {
                Spacer()
                Text("This proposal was already answered.").font(QI.Typo.rowStrong).foregroundStyle(QI.text).frame(maxWidth: .infinity)
                Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle())
                Spacer()
            }
        }
        .padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 12)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(QI.panel)
        .onChange(of: proposal == nil) { _, gone in if gone { dismiss() } }
    }
}

// MARK: Request card

/// A permission, a question or a failure, the same everywhere it shows: the Inbox, the agent's
/// conversation and the sheet a notification opens. Compact: a context line, the request on at most
/// a few lines (the rest behind More), numbered choices, then one primary button, one quiet one and
/// "...". In the Inbox, tapping the card opens the agent. It goes away by itself when the request is
/// answered anywhere, because the computer resolves it and the store drops it.
struct RequestCard: View {
    enum Place { case inbox, conversation, sheet }

    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var attention: Attention
    var session: Session?
    var place: Place
    var onAnswered: () -> Void = {}
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: QI.Metric.space3) {
            if place != .conversation { contextLine }
            if attention.failure != nil {
                FailureCardBody(attention: attention, expanded: expanded || place == .sheet,
                                openAgent: openAgentAction, onAnswered: onAnswered)
            } else {
                request
            }
            if place == .inbox, !expanded, hasMore {
                Button("More") { withAnimation(.snappy) { expanded = true } }
                    .font(QI.Typo.secondary).foregroundStyle(QI.accent)
            }
        }
        .padding(.vertical, place == .conversation ? QI.Metric.cardPaddingVertical : (place == .inbox ? QI.Metric.space1 : 0))
        .padding(.horizontal, place == .conversation ? QI.Metric.cardPaddingHorizontal : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if place == .conversation {
                RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel)
            }
        }
        .overlay {
            if place == .conversation {
                RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
                    .strokeBorder(attention.failure != nil ? QI.error.opacity(0.4) : QI.attention.opacity(0.4), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if place == .inbox { openAgentAction?() } }
    }

    @ViewBuilder private var request: some View {
        let summary = RequestSummary(attention)
        HStack(spacing: 6) {
            Label(summary.verb, systemImage: summary.icon)
            if let asker = summary.asker { Text("· \(asker)") }
        }
        .font(QI.Typo.secondary.weight(.semibold)).foregroundStyle(QI.textMuted)
        RequestSummaryView(summary: summary, compact: place != .sheet && !expanded, titleLines: place == .sheet || expanded ? nil : 2)
        if let plan = attention.planMarkdown, !plan.isEmpty { PlanCardView(markdown: plan, key: attention.id) }
        AttentionControls(attention: attention, showAll: place == .sheet || expanded,
                          openAgent: openAgentAction, onAnswered: onAnswered)
    }

    /// Whether the compact card leaves something out: a long body or more than four choices.
    private var hasMore: Bool {
        if attention.options.count > AttentionControls.visibleChoices, attention.kind != .permission { return true }
        let text = attention.failure?.detail ?? attention.detail ?? attention.request?.command ?? attention.request?.diff ?? ""
        return text.count > 240 || text.split(separator: "\n").count > 4
    }

    /// "Open agent", in the card's "..." menu. Only off the agent's own screen.
    private var openAgentAction: (() -> Void)? {
        guard place != .conversation, let session else { return nil }
        return { model.openAgent(session.id, on: computer?.id) }
    }

    /// "tennis · Upload ASC localizations", and how long ago it was asked.
    private var contextLine: some View {
        let store = computer?.store
        return HStack(spacing: QI.Metric.space2) {
            if let session {
                HarnessLogo(harnessID: session.harnessID, glyph: store?.harness(session.harnessID)?.glyph ?? "terminal",
                            size: QI.Metric.glyph)
                Text([store?.project(session.projectID)?.name, session.displayTitle].compactMap { $0 }.filter { !$0.isEmpty }
                        .joined(separator: " · "))
                    .font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
            }
            Spacer(minLength: QI.Metric.space1)
            Text(relative(attention.createdAt)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
        }
    }
}

/// A failed chat session's card (`Attention.failure`): what went wrong in `errorText`, the end of the
/// agent's error output, and a way out: Retry, Open in Terminal (on the computer) and Dismiss. A login
/// failure says to log in on the computer. An unknown kind shows the same plain card.
struct FailureCardBody: View {
    @Environment(Computer.self) private var computer: Computer?
    var attention: Attention
    var expanded: Bool
    var openAgent: (() -> Void)?
    var onAnswered: () -> Void = {}
    @State private var busy = false

    var body: some View {
        let failure = attention.failure
        let retry = option(ChatFailure.retryOption)
        let terminal = option(ChatFailure.terminalOption)
        let dismiss = option(ChatFailure.dismissOption)
        let known = Set([ChatFailure.retryOption, ChatFailure.terminalOption, ChatFailure.dismissOption])
        let others = attention.options.filter { !known.contains($0.id) }
        VStack(alignment: .leading, spacing: QI.Metric.space3) {
            Label(attention.title, systemImage: "exclamationmark.triangle")
                .font(QI.Typo.rowStrong).foregroundStyle(QI.errorText)
                .lineLimit(expanded ? nil : 2)
            if let detail = failure?.detail ?? attention.detail, !detail.isEmpty {
                Text(detail)
                    .font(failure?.kind == ChatFailure.auth ? QI.Typo.secondary : QI.Typo.code)
                    .foregroundStyle(QI.textMuted)
                    .lineLimit(expanded ? nil : 4)
                    .textSelection(.enabled)
            }
            if failure?.kind == ChatFailure.auth {
                Label("Log in on the computer", systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(QI.Typo.secondary).foregroundStyle(QI.text)
            }
            HStack(spacing: QI.Metric.space2) {
                if let retry {
                    Button("Retry") { submit(retry) }.buttonStyle(PrimaryButtonStyle())
                }
                if failure?.kind == ChatFailure.model, let openAgent {
                    Button("Change model", action: openAgent).buttonStyle(NeutralButtonStyle())
                } else if let terminal {
                    Button("Open in Terminal") { submit(terminal) }.buttonStyle(NeutralButtonStyle())
                        .accessibilityHint("Opens on the computer")
                }
                if dismiss != nil || openAgent != nil || !others.isEmpty || (failure?.kind == ChatFailure.model && terminal != nil) {
                    Menu {
                        if failure?.kind == ChatFailure.model, let terminal {
                            Button { submit(terminal) } label: { Label("Open in Terminal", systemImage: "terminal") }
                        }
                        ForEach(others) { o in Button(o.label.isEmpty ? o.id : o.label) { submit(o) } }
                        if let openAgent {
                            Button(action: openAgent) { Label("Open agent", systemImage: "arrow.up.forward") }
                        }
                        if let dismiss {
                            Button { submit(dismiss) } label: { Label("Dismiss", systemImage: "xmark") }
                        }
                    } label: { MoreButtonLabel() }
                    .accessibilityLabel("More")
                }
            }
            if terminal != nil, failure?.kind != ChatFailure.model {
                Text("Open in Terminal opens on the computer.").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
        }
        .disabled(busy)
    }

    private func option(_ id: String) -> AttentionOption? { attention.options.first { $0.id == id } }

    private func submit(_ o: AttentionOption) {
        busy = true
        Task {
            let ok = await computer?.answer(attention, option: o) ?? false
            busy = false
            if ok { onAnswered() }
        }
    }
}

/// The "..." button on a card: a quiet square the height of the card's buttons.
struct MoreButtonLabel: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(QI.Typo.button)
            .foregroundStyle(QI.text)
            .frame(width: QI.Metric.buttonHeight, height: QI.Metric.buttonHeight)
            .background(QI.control, in: RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous))
    }
}

/// What a request card says about the request, worked out once from the attention. A card from
/// Claude's permission hook carries `Attention.request` (the tool, the command, the file and its diff,
/// the site); cards from older Macs or from the screen only have their title and detail.
struct RequestSummary: Equatable {
    enum Body: Equatable {
        /// A shell command, shown as typed.
        case command(String)
        /// A file to write or edit, with the change when the Mac sent it.
        case file(path: String, hunks: [ReadablePatchHunk], more: String?)
        /// A site the agent wants to reach, and the address when there is one.
        case domain(String, url: String?)
        /// Anything else: the request's own words.
        case text(String)
    }

    var verb: String
    var icon: String
    var title: String?
    var body: Body?
    /// The subagent that asked ("Explore"), when it wasn't the main agent.
    var asker: String?

    init(_ a: Attention) {
        let r = a.request
        asker = r?.agentID == nil ? nil : (r?.agentType ?? "A subagent")
        guard a.kind == .permission else {
            verb = r?.mcpServer.map { "\($0) asks" } ?? "Asks"
            icon = "questionmark.bubble"
            title = a.title
            body = Self.plain(a.detail)
            return
        }
        guard let r else {
            verb = "Wants to run"; icon = "exclamationmark.bubble"
            title = a.title
            body = Self.plain(a.detail).map { if case .text(let t) = $0 { .command(t) } else { $0 } }
            return
        }
        let tool = r.tool.map(ReadableToolName.canonical)
        if let command = r.command, !command.isEmpty {
            verb = "Wants to run"; icon = "terminal"
            title = nil
            body = .command(command)
        } else if let path = r.path, !path.isEmpty {
            let reading = ReadableToolName.kind(tool) == .read
            verb = reading ? "Wants to read" : tool == "Write" ? "Wants to write" : "Wants to edit"
            icon = reading ? "doc.text" : "pencil"
            title = nil
            let diff = Self.hunks(r.diff)
            body = .file(path: path, hunks: diff.hunks, more: diff.more)
        } else if let domain = r.domain ?? r.url.flatMap({ URL(string: $0)?.host() }), !domain.isEmpty {
            verb = "Wants to open"; icon = "globe"
            title = nil
            body = .domain(domain, url: r.url)
        } else {
            verb = tool.map { "Wants to use \(Self.toolName($0))" } ?? "Wants to run"
            icon = "exclamationmark.bubble"
            title = a.title
            body = Self.plain(a.detail)
        }
    }

    private static func plain(_ s: String?) -> Body? {
        guard let s, !s.isEmpty else { return nil }
        return .text(s)
    }

    /// "mcp__github__create_issue" reads as "github create_issue".
    static func toolName(_ tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        return tool.dropFirst(5).replacingOccurrences(of: "__", with: " ")
    }

    /// The Mac's diff preview ("-" and "+" lines, maybe a last "… N more lines") as one hunk without
    /// line numbers, and the note about what was cut.
    static func hunks(_ diff: String?) -> (hunks: [ReadablePatchHunk], more: String?) {
        guard let diff, !diff.isEmpty else { return ([], nil) }
        var lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last?.isEmpty == true { lines.removeLast() }
        var more: String?
        if let last = lines.last, last.hasPrefix("…") {
            more = String(last.dropFirst()).trimmingCharacters(in: .whitespaces)
            lines.removeLast()
        }
        let marked = lines.map { $0.first == "+" || $0.first == "-" ? $0 : " " + $0 }
        return (marked.isEmpty ? [] : [ReadablePatchHunk(oldStart: 0, newStart: 0, lines: marked)], more)
    }
}

/// The body of a request: the command, the file and a short diff, the site, or plain text.
struct RequestSummaryView: View {
    let summary: RequestSummary
    /// On a list or in the conversation: shorter diffs and fewer lines.
    var compact = true
    /// The title's line limit; nil shows all of it.
    var titleLines: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = summary.title, !title.isEmpty {
                Text(title).font(QI.Typo.rowStrong).foregroundStyle(QI.text)
                    .lineLimit(titleLines)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch summary.body {
            case .command(let command)?:
                Text(command)
                    .font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    .lineLimit(compact ? 4 : nil)
                    .textSelection(.enabled)
                    .padding(QI.Metric.space3).frame(maxWidth: .infinity, alignment: .leading)
                    .background(QI.inset, in: RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
            case .file(let path, let hunks, let more)?:
                Label(ReadableToolInfo.abbreviate(path), systemImage: "doc.text")
                    .font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    .lineLimit(2).truncationMode(.head)
                if !hunks.isEmpty { ReadableDiff(hunks: hunks, collapsed: compact ? 6 : 60) }
                if let more { Text(more).font(.caption).foregroundStyle(JC.text2) }
            case .domain(let domain, let url)?:
                Label(domain, systemImage: "globe")
                    .font(.system(.body, design: .monospaced).weight(.semibold)).foregroundStyle(JC.text)
                if let url, url != domain {
                    Text(url).font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text2)
                        .lineLimit(compact ? 2 : nil).textSelection(.enabled)
                }
            case .text(let text)?:
                Text(text).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                    .lineLimit(compact ? 4 : nil)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                EmptyView()
            }
        }
    }
}

// MARK: Controls

/// The answer row of a card. A permission: Allow (primary), Deny (quiet), and "..." with Always allow,
/// any other option and Open agent. A question: up to four numbered choices (the rest with More), then
/// "Answer N" for the picked one, Reply for a typed answer, and "...". A multiple-choice question ticks
/// boxes and submits with its own button.
struct AttentionControls: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var attention: Attention
    /// Every choice, not just the first four (the sheet, or after More).
    var showAll = true
    var openAgent: (() -> Void)?
    var onAnswered: () -> Void = {}
    @State private var text = ""
    @State private var busy = false
    @State private var picked = 0
    @State private var replying = false

    /// Choices shown on a compact card.
    static let visibleChoices = 4

    var body: some View {
        // A card whose live channel is gone degrades to a chat message instead of hanging.
        if let mode = attention.responseMode, mode != .live {
            StaleCardControls(attention: attention, resumable: mode == .message, onAnswered: onAnswered)
        } else { live }
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: QI.Metric.space2) {
            if attention.kind == .permission { permission } else { choices }
            if attention.kind != .permission, attention.acceptsText, replying || attention.options.isEmpty {
                DictationField(text: $text, prompt: "Type an answer", isBusy: busy, clearsOnSend: false) { t in
                    submit(option: nil, text: t)
                }
                .background(QI.control, in: RoundedRectangle(cornerRadius: QI.Metric.radiusComposer, style: .continuous))
            }
        }
        .disabled(busy)
    }

    @ViewBuilder private var permission: some View {
        let buttons = PermissionButtons(attention)
        let plan = !(attention.planMarkdown ?? "").isEmpty
        // Which option is Allow and which is Deny comes from the roles the computer set
        // (`Attention.allowOption`). Allow answers a waiting agent, so it carries the attention color.
        HStack(spacing: QI.Metric.space2) {
            if let allow = buttons.allow {
                Button(allow.label.isEmpty && plan ? "Approve" : allow.label) { submit(option: allow) }
                    .buttonStyle(PrimaryButtonStyle(tint: QI.attention, foreground: QI.onAttention))
            }
            if let deny = buttons.deny {
                Button(deny.label.isEmpty && plan ? "Keep planning" : deny.label) { submit(option: deny) }
                    .buttonStyle(NeutralButtonStyle())
            }
            if buttons.always != nil || !buttons.others.isEmpty || openAgent != nil {
                Menu {
                    if let always = buttons.always {
                        Button { submit(option: always) } label: { Label(always.label, systemImage: "checkmark.seal") }
                    }
                    ForEach(buttons.others) { o in Button(o.label) { submit(option: o) } }
                    if let openAgent {
                        Button(action: openAgent) { Label("Open agent", systemImage: "arrow.up.forward") }
                    }
                } label: { MoreButtonLabel() }
                .accessibilityLabel("More")
            }
        }
        if attention.risk != .low {
            Label("Face ID required to allow.", systemImage: "faceid")
                .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
        }
    }

    @ViewBuilder private var choices: some View {
        let list = QuestionChoices(attention)
        let shown = showAll ? list.rows : Array(list.rows.prefix(Self.visibleChoices))
        if list.multiSelect {
            Text("Pick any, then \(list.submit?.label ?? "Submit").").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
        }
        let numbered = !list.multiSelect && list.rows.count > 1
        ForEach(Array(shown.enumerated()), id: \.element.option.id) { i, row in
            Button {
                if numbered { picked = i } else { submit(option: row.option) }
            } label: {
                HStack(spacing: QI.Metric.space3) {
                    if list.multiSelect {
                        Image(systemName: row.ticked ? "checkmark.square.fill" : "square")
                            .foregroundStyle(row.ticked ? QI.accent : QI.textMuted)
                    } else if numbered {
                        Text("\(i + 1)").font(QI.Typo.chip)
                            .foregroundStyle(picked == i ? QI.onAttention : QI.textMuted)
                            .frame(width: 22, height: 22)
                            .background(picked == i ? QI.attention : QI.control, in: RoundedRectangle(cornerRadius: QI.Metric.radiusTile, style: .continuous))
                    }
                    Text(row.label).multilineTextAlignment(.leading).foregroundStyle(QI.text)
                }
            }
            .buttonStyle(GhostButtonStyle())
            .accessibilityAddTraits((list.multiSelect && row.ticked) || (numbered && picked == i) ? .isSelected : [])
        }
        HStack(spacing: QI.Metric.space2) {
            if let submit = list.submit {
                Button(submit.label) { self.submit(option: submit) }
                    .buttonStyle(PrimaryButtonStyle(tint: QI.attention, foreground: QI.onAttention))
            } else if numbered, list.rows.indices.contains(picked) {
                Button("Answer \(picked + 1)") { submit(option: list.rows[picked].option) }
                    .buttonStyle(PrimaryButtonStyle(tint: QI.attention, foreground: QI.onAttention))
                    .accessibilityHint(list.rows[picked].label)
            }
            if attention.acceptsText, !attention.options.isEmpty {
                Button(replying ? "Cancel" : "Reply") { withAnimation(.snappy) { replying.toggle() } }
                    .buttonStyle(NeutralButtonStyle())
            }
            if let openAgent {
                Menu {
                    Button(action: openAgent) { Label("Open agent", systemImage: "arrow.up.forward") }
                } label: { MoreButtonLabel() }
                .accessibilityLabel("More")
            }
        }
    }

    private func submit(option: AttentionOption?, text: String? = nil) {
        busy = true
        Task {
            let ok = await computer?.answer(attention, option: option, text: text) ?? false
            busy = false
            if ok { self.text = ""; replying = false; onAnswered() }
        }
    }
}

/// A permission's buttons by role: Allow, Always allow (when offered), Deny, and anything else.
struct PermissionButtons {
    var allow: AttentionOption?
    var always: AttentionOption?
    var deny: AttentionOption?
    var others: [AttentionOption]

    init(_ a: Attention) {
        allow = a.allowOption
        deny = a.denyOption
        always = a.options.first { $0.role == .allowAlways }
        let taken = Set([allow?.id, always?.id, deny?.id].compactMap { $0 })
        others = a.options.filter { !taken.contains($0.id) }
    }
}

/// A question's choices. A multiple-choice question from the Mac (`request.multiSelect`, or older Macs'
/// labels) marks each option ticked or not ("☑ " or "☐ " before its label) and adds an option "done"
/// that submits; the phone shows ticks as
/// checkboxes and the submit option as the main button. A tap on a choice is sent at once, and the
/// Mac sends the card back with the tick moved.
struct QuestionChoices {
    struct Row { var option: AttentionOption; var label: String; var ticked: Bool }
    var rows: [Row]
    var submit: AttentionOption?
    var multiSelect: Bool

    static let tickedMark = "☑ "
    static let openMark = "☐ "
    /// The option that submits a multiple-choice question.
    static let doneID = "done"

    init(_ a: Attention) {
        let marked = a.options.contains { $0.label.hasPrefix(Self.tickedMark) || $0.label.hasPrefix(Self.openMark) }
        multiSelect = a.request?.multiSelect ?? marked
        if multiSelect {
            let done = a.options.first { $0.id == Self.doneID }
                ?? a.options.first { $0.isPrimary && !$0.label.hasPrefix(Self.tickedMark) && !$0.label.hasPrefix(Self.openMark) }
            submit = done
            rows = a.options.filter { $0.id != done?.id }.map { o in
                let ticked = o.label.hasPrefix(Self.tickedMark)
                let label = ticked ? String(o.label.dropFirst(Self.tickedMark.count))
                    : o.label.hasPrefix(Self.openMark) ? String(o.label.dropFirst(Self.openMark.count)) : o.label
                return Row(option: o, label: label, ticked: ticked)
            }
        } else {
            submit = nil
            rows = a.options.map { Row(option: $0, label: $0.label, ticked: false) }
        }
    }
}
