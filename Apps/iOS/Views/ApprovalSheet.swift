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
                        if attention.kind == .permission { dismiss() }
                    }
                }
                Spacer(minLength: 0)
            } else {
                Spacer()
                Text("This request was already handled.").font(.headline).foregroundStyle(JC.text).frame(maxWidth: .infinity)
                Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle())
                Spacer()
            }
        }
        .padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 12)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(white: 0.1))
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
                Text("This proposal was already answered.").font(.headline).foregroundStyle(JC.text).frame(maxWidth: .infinity)
                Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle())
                Spacer()
            }
        }
        .padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 12)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(white: 0.1))
        .onChange(of: proposal == nil) { _, gone in if gone { dismiss() } }
    }
}

// MARK: Request card

/// A permission or a question, the same everywhere it shows: the Inbox, the agent's conversation and
/// the sheet a notification opens. It goes away by itself when the request is answered anywhere,
/// because the Mac resolves it and the store drops it.
struct RequestCard: View {
    enum Place { case inbox, conversation, sheet }

    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var attention: Attention
    var session: Session?
    var place: Place
    var onAnswered: () -> Void = {}

    var body: some View {
        let summary = RequestSummary(attention)
        VStack(alignment: .leading, spacing: 12) {
            if place != .conversation, let session { header(session) }
            HStack(spacing: 6) {
                Label(summary.verb, systemImage: summary.icon)
                if let asker = summary.asker { Text("· \(asker)").foregroundStyle(JC.text2) }
            }
            .font(.footnote.weight(.semibold)).foregroundStyle(JC.amber)
            RequestSummaryView(summary: summary, compact: place != .sheet)
            AttentionControls(attention: attention, onAnswered: onAnswered)
            if place == .inbox, let session {
                Button("Open agent") {
                    model.openAgent(session.id, on: computer?.id)
                }
                .font(.subheadline).foregroundStyle(JC.accent)
            }
        }
        .padding(place == .conversation ? 14 : 0)
        .padding(.vertical, place == .inbox ? 4 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if place == .conversation {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(JC.amber.opacity(0.08))
            }
        }
    }

    private func header(_ session: Session) -> some View {
        let store = computer?.store
        return HStack(spacing: 10) {
            HarnessLogo(harnessID: session.harnessID, glyph: store?.harness(session.harnessID)?.glyph ?? "terminal", size: 22)
            Text([store?.project(session.projectID)?.name, session.title].compactMap { $0 }.filter { !$0.isEmpty }
                    .joined(separator: " · "))
                .font(.subheadline.weight(.semibold)).foregroundStyle(JC.text).lineLimit(1)
            Spacer(minLength: 4)
            Text(relative(attention.createdAt)).font(.footnote).foregroundStyle(JC.text2)
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = summary.title, !title.isEmpty {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(JC.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch summary.body {
            case .command(let command)?:
                Text(command)
                    .font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    .lineLimit(compact ? 8 : nil)
                    .textSelection(.enabled)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            case .file(let path, let hunks, let more)?:
                Label(ReadableToolInfo.abbreviate(path), systemImage: "doc.text")
                    .font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    .lineLimit(2).truncationMode(.head)
                if !hunks.isEmpty { ReadableDiff(hunks: hunks, collapsed: compact ? 10 : 60) }
                if let more { Text(more).font(.caption).foregroundStyle(JC.text2) }
            case .domain(let domain, let url)?:
                Label(domain, systemImage: "globe")
                    .font(.system(.body, design: .monospaced).weight(.semibold)).foregroundStyle(JC.text)
                if let url, url != domain {
                    Text(url).font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text2)
                        .lineLimit(compact ? 2 : nil).textSelection(.enabled)
                }
            case .text(let text)?:
                Text(text).font(.subheadline).foregroundStyle(JC.text2)
                    .lineLimit(compact ? 8 : nil)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                EmptyView()
            }
        }
    }
}

// MARK: Controls

/// Allow, Always allow and Deny for a permission; the choices (one or several) and a typed answer for
/// a question.
struct AttentionControls: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var attention: Attention
    var onAnswered: () -> Void = {}
    @State private var text = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if attention.kind == .permission { permission } else { choices }
            if attention.kind != .permission, attention.acceptsText {
                DictationField(text: $text, prompt: "Or type an answer", isBusy: busy, clearsOnSend: false) { t in
                    submit(option: nil, text: t)
                }
                .background(JC.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .disabled(busy)
    }

    @ViewBuilder private var permission: some View {
        let buttons = PermissionButtons(attention)
        // Which option is Allow and which is Deny comes from the roles the Mac set (`Attention.allowOption`).
        // Allow is amber like the Mac; Deny and the rest are neutral.
        HStack(spacing: 10) {
            if let deny = buttons.deny {
                Button(deny.label) { submit(option: deny) }.buttonStyle(NeutralButtonStyle())
            }
            if let allow = buttons.allow {
                Button(allow.label) { submit(option: allow) }
                    .buttonStyle(PrimaryButtonStyle(tint: JC.amber, foreground: JC.amberInk))
            }
        }
        if let always = buttons.always {
            Button(always.label) { submit(option: always) }.buttonStyle(NeutralButtonStyle())
        }
        ForEach(buttons.others) { o in
            Button(o.label) { submit(option: o) }.buttonStyle(GhostButtonStyle())
        }
        if attention.risk != .low {
            Label("Face ID required to allow.", systemImage: "faceid")
                .font(.footnote).foregroundStyle(JC.text2)
        }
    }

    @ViewBuilder private var choices: some View {
        let list = QuestionChoices(attention)
        if list.multiSelect {
            Text("Pick any, then \(list.submit?.label ?? "Submit").").font(.footnote).foregroundStyle(JC.text2)
        }
        ForEach(Array(list.rows.enumerated()), id: \.element.option.id) { i, row in
            Button { submit(option: row.option) } label: {
                HStack(spacing: 10) {
                    if list.multiSelect {
                        Image(systemName: row.ticked ? "checkmark.square.fill" : "square")
                            .foregroundStyle(row.ticked ? JC.accent : JC.text2)
                    } else if list.rows.count > 1 {
                        Text("\(i + 1)").foregroundStyle(JC.text2).monospacedDigit()
                    }
                    Text(row.label).multilineTextAlignment(.leading)
                }
            }
            .buttonStyle(GhostButtonStyle())
            .accessibilityAddTraits(list.multiSelect && row.ticked ? .isSelected : [])
        }
        if let submit = list.submit {
            Button(submit.label) { self.submit(option: submit) }.buttonStyle(PrimaryButtonStyle())
        }
    }

    private func submit(option: AttentionOption?, text: String? = nil) {
        busy = true
        Task {
            let ok = await computer?.answer(attention, option: option, text: text) ?? false
            busy = false
            if ok { self.text = ""; onAnswered() }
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
