import SwiftUI
import JoinerProtocol

/// The card pinned over the bottom of an agent's terminal while the agent needs you: a permission
/// (the tool and its command, or the file with a diff preview), a question with its options, or a
/// prompt only the terminal can answer. Answers go through `AppModel.answer`, like the phone's.
/// It goes away the moment the daemon clears the item, which includes answering in the terminal.
/// Its own view, so a change to any attention item redraws only this, not the terminal column.
struct AttentionBar: View {
    @Environment(AppModel.self) private var model
    let sessionID: SessionID

    var body: some View {
        let a = model.attention(for: sessionID)
        ZStack(alignment: .bottomLeading) {
            if let a, model.collapsedAttention.contains(a.id) {
                // Folded away so the terminal under it shows: one click brings it back.
                Button { model.collapsedAttention.remove(a.id) } label: {
                    Label(AttentionCard.headline(a, AttentionSummary(a)), systemImage: AttentionCard.icon(a)).lineLimit(1)
                }
                .buttonStyle(RectButtonStyle(kind: .filled(JC.amber, JC.amberInk), height: 28))
                .help("Show the card again")
                .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
                .frame(maxWidth: .infinity, alignment: .bottomTrailing)
                .transition(.opacity)
            } else if let a {
                // Subagents can ask at the same time: one card at a time, saying how many wait behind it.
                AttentionCard(attention: a, waiting: model.attentionCount(for: sessionID) - 1)
                    .id(a.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .animation(.smooth(duration: 0.2), value: a?.id)
        .animation(.smooth(duration: 0.2), value: a.map { model.collapsedAttention.contains($0.id) })
    }
}

/// One attention item as a compact card. See `AttentionBar`.
struct AttentionCard: View {
    @Environment(AppModel.self) private var model
    let attention: Attention
    /// More items from the same agent after this one.
    var waiting = 0
    @State private var reply = ""
    @FocusState private var replyFocused: Bool

    private var summary: AttentionSummary { AttentionSummary(attention) }
    private var focused: Bool { model.cardFocus == attention.id }

    var body: some View {
        let s = summary
        VStack(alignment: .leading, spacing: JC.z(10)) {
            header(s)
            if !attention.isTerminalOnly { content(s) }
            if let note = attention.isTerminalOnly ? (attention.detail ?? Self.terminalNote) : s.note, !note.isEmpty {
                Text(note).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            actions
        }
        .padding(EdgeInsets(top: JC.z(12), leading: JC.z(14), bottom: JC.z(12), trailing: JC.z(14)))
        .frame(maxWidth: JC.Width.reading, alignment: .leading)
        // Opaque under the tint: it sits on the terminal's text.
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.surface))
        .jcCard(JC.amber)
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous)
            .strokeBorder(JC.amber, lineWidth: 2).opacity(focused ? 1 : 0).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        // A click on the card gives it the keyboard: 1 to 9 pick, Esc goes back to the terminal.
        .contentShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        .onTapGesture(perform: takeKeyboard)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.headline(attention, s))
    }

    static let terminalNote = "The agent stopped on a prompt this card can't show. Answer it in the terminal."

    // MARK: Header

    private func header(_ s: AttentionSummary) -> some View {
        HStack(spacing: JC.z(8)) {
            Image(systemName: Self.icon(attention)).font(JC.ui(JC.Size.body, weight: .semibold)).foregroundStyle(JC.amber)
            Text(Self.headline(attention, s)).font(JC.ui(JC.Size.bodySmall, weight: .semibold)).lineLimit(1)
            if let sub = s.subagent {
                Text("from \(sub)").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(1)
            }
            Spacer(minLength: JC.z(8))
            if waiting > 0 {
                Text("\(waiting) more waiting").font(JC.ui(JC.Size.caption, weight: .medium)).foregroundStyle(JC.amberText)
            }
            Button {
                if focused { model.cardFocus = nil }
                model.collapsedAttention.insert(attention.id)
                TerminalPool.shared.requestFocus()
            } label: { Image(systemName: "chevron.down").font(JC.ui(JC.Size.small, weight: .semibold)) }
                .buttonStyle(RectButtonStyle(kind: .quiet, height: 22))
                .help("Show the terminal under this card. The prompt stays open.")
                .accessibilityLabel("Show terminal")
        }
    }

    static func icon(_ a: Attention) -> String {
        if a.isTerminalOnly { return "terminal" }
        if a.isTrustPrompt { return "lock.shield" }
        return switch a.kind {
        case .question: "questionmark.bubble"
        case .permission: "hand.raised"
        case .error: "exclamationmark.triangle"
        default: "bell"
        }
    }

    static func headline(_ a: Attention, _ s: AttentionSummary) -> String {
        if a.isTerminalOnly { return "Waiting on a prompt in the terminal" }
        if a.isTrustPrompt { return a.title }
        switch (a.kind, s.body) {
        case (.permission, .command): return "\(s.tool ?? "The agent") wants to run a command"
        case (.permission, .file): return "\(s.tool ?? "The agent") wants to change a file"
        case (.permission, _): return s.tool.map { "Allow \($0)?" } ?? "The agent wants permission"
        case (.question, _): return "The agent has a question"
        case (.error, _): return "The agent stopped on an error"
        case (.resources, _): return a.title   // a status card, such as computer use's "is using <app>"
        default: return "The agent needs you"
        }
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ s: AttentionSummary) -> some View {
        switch s.body {
        case .command(let c):
            Text(c).font(JC.mono(JC.Size.bodySmall)).foregroundStyle(JC.amberCode)
                .lineLimit(6).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset))
        case .file(let path, let diff):
            VStack(alignment: .leading, spacing: 0) {
                Text(abbreviatedPath(path)).font(JC.mono(JC.Size.small, weight: .semibold)).foregroundStyle(Color.primary)
                    .lineLimit(1).truncationMode(.head)
                    .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(7))
                if !diff.isEmpty { AttentionDiff(lines: diff) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset))
            .clipShape(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
        case .text(let t):
            Text(t).font(JC.ui(attention.kind == .question ? JC.Size.bodyLarge : JC.Size.body))
                .lineLimit(5).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        if attention.isTerminalOnly {
            // The card sits over the bottom of the terminal, where the agent's prompt is: answering
            // there means getting it out of the way first.
            HStack(spacing: JC.z(6)) {
                Button {
                    model.dismiss(attention)
                    TerminalPool.shared.requestFocus()
                } label: { Label("Answer in the terminal", systemImage: "terminal") }
                    .buttonStyle(RectButtonStyle(kind: .filled(JC.amber, JC.amberInk), height: 28))
                    .help("Hide this card and type in the terminal")
                dismiss
            }
            replyField.disabled(!model.canSend)
        } else {
            VStack(alignment: .leading, spacing: JC.z(8)) {
                if !attention.options.isEmpty {
                    // A row wraps onto a second line rather than squeezing labels.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: JC.z(6)) { optionButtons; dismiss }
                        VStack(alignment: .leading, spacing: JC.z(6)) { optionButtons; dismiss }
                    }
                } else {
                    dismiss
                }
                // Always there on a question or an approval: when no button fits, words still get through.
                if attention.acceptsText || attention.kind == .question || attention.kind == .permission { replyField }
            }
            // Answers can't reach a daemon that's down; the connection banner says so.
            .disabled(!model.canSend)
        }
    }

    private var optionButtons: some View {
        ForEach(attention.options) { o in
            Button { model.answer(attention, option: o) } label: {
                HStack(spacing: JC.z(6)) {
                    Text(o.label).lineLimit(1)
                    if let k = AttentionKeys.hint(for: o, in: attention, focused: focused) {
                        Text(k).font(JC.ui(JC.Size.caption)).opacity(0.6)
                    }
                }
            }
            .buttonStyle(RectButtonStyle(kind: Self.isMain(o, in: attention) ? .filled(JC.amber, JC.amberInk) : .outline, height: 28))
            .help(AttentionKeys.hint(for: o, in: attention, focused: focused).map { "\(o.label) (\($0))" } ?? o.label)
        }
    }

    @ViewBuilder
    private var dismiss: some View {
        if model.isDismissable(attention) {
            Button("Dismiss") { model.dismiss(attention) }
                .buttonStyle(RectButtonStyle(kind: .quiet, height: 28))
                .help("Hide this until the agent's state changes")
        }
    }

    /// The filled button: the option the daemon marked as the default (Deny, on a risky approval), else
    /// Allow on a permission.
    static func isMain(_ o: AttentionOption, in a: Attention) -> Bool {
        if a.options.contains(where: \.isPrimary) { return o.isPrimary }
        return a.kind == .permission && o.id == a.allowOption?.id
    }

    private var replyField: some View {
        HStack(spacing: JC.z(8)) {
            TextField(Self.replyPrompt(attention), text: $reply, axis: .vertical)
                .textFieldStyle(.plain).font(JC.ui(JC.Size.body)).lineLimit(1...4)
                .focused($replyFocused)
                .onSubmit(sendReply)
                .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(6))
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
            Button("Send", action: sendReply)
                .buttonStyle(RectButtonStyle(kind: .outline, height: 28))
                .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    /// What the reply field does with its text, said in the field.
    static func replyPrompt(_ a: Attention) -> String {
        if !a.acceptsText { return "Type into the terminal" }
        if a.kind == .permission {
            return a.title == "Approve the plan?" ? "Or say what to change" : "Or deny and say why"
        }
        return a.options.isEmpty ? "Type an answer" : "Or type an answer"
    }

    /// Takes the keyboard from the terminal without putting it in the reply field.
    private func takeKeyboard() {
        replyFocused = false
        NSApp.keyWindow?.makeFirstResponder(nil)
        model.cardFocus = attention.id
    }

    private func sendReply() {
        let t = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if attention.acceptsText { model.answer(attention, text: t) } else { model.typeIntoTerminal(attention, text: t) }
        reply = ""
        // The card goes away with its field: the keyboard goes back to the terminal, not nowhere.
        TerminalPool.shared.requestFocus()
    }
}

/// A few lines of the change a file permission would make, red and green like the terminal's.
struct AttentionDiff: View {
    let lines: [AttentionSummary.DiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                HStack(alignment: .firstTextBaseline, spacing: JC.z(6)) {
                    Text(Self.mark(l.kind)).foregroundStyle(Self.tint(l.kind)).frame(width: JC.z(10), alignment: .center)
                    Text(l.text.isEmpty ? " " : l.text).foregroundStyle(l.kind == .context || l.kind == .hunk ? JC.secondary : JC.termText)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .font(JC.mono(JC.Size.small))
                .padding(.horizontal, JC.z(10)).padding(.vertical, 1)
                .background(Self.fill(l.kind))
            }
        }
        .padding(.bottom, JC.z(6))
        .textSelection(.enabled)
    }

    static func mark(_ k: AttentionSummary.DiffLine.Kind) -> String {
        switch k { case .added: "+"; case .removed: "\u{2212}"; case .context, .hunk: " " }
    }

    static func tint(_ k: AttentionSummary.DiffLine.Kind) -> Color {
        switch k { case .added: JC.greenText; case .removed: JC.redText; default: JC.secondary }
    }

    static func fill(_ k: AttentionSummary.DiffLine.Kind) -> Color {
        switch k { case .added: JC.green.opacity(0.12); case .removed: JC.red.opacity(0.12); default: .clear }
    }
}
