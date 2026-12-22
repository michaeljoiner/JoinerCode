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
                AttentionCard(attention: a, waiting: model.attentionCount(for: sessionID) - 1, collapse: {
                    model.collapsedAttention.insert(a.id)
                    TerminalPool.shared.requestFocus()
                })
                    .id(a.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .animation(.smooth(duration: 0.2), value: a?.id)
        .animation(.smooth(duration: 0.2), value: a.map { model.collapsedAttention.contains($0.id) })
    }
}

/// One attention item as the shared card (`NeedCard`), for the terminal's docked bar and the Reader's
/// attention slot. Answers go through `AppModel.perform(_:on:)`.
struct AttentionCard: View {
    @Environment(AppModel.self) private var model
    let attention: Attention
    /// More items from the same agent after this one.
    var waiting = 0
    var placement: NeedCardPlacement = .terminal
    /// Changes when the card should take the keyboard (Tab from an empty composer).
    var focusTick = 0
    /// Folds the card to a pill, where it covers something (the terminal).
    var collapse: (() -> Void)?

    var body: some View {
        let models = attention.failure?.kind == ChatFailure.model
            ? model.store.session(attention.sessionID).flatMap { model.harness($0.harnessID)?.models } ?? [] : []
        NeedCard(spec: NeedCardSpec.attention(attention, dismissable: model.isDismissable(attention), placement: placement,
                                              models: models),
                 waiting: waiting, placement: placement, enabled: model.canSend, focusTick: focusTick, collapse: collapse,
                 perform: { action in
                     model.perform(action, on: attention)
                     // An answer typed into the card leaves with the card: the keyboard goes back to the agent.
                     if case .sendText = action { model.focusAgentInput() }
                 }) {
            NeedCardAttentionBody(attention: attention)
        }
        .frame(maxWidth: JC.z(QI.Metric.readerMaxWidth), alignment: .leading)
    }

    static let terminalNote = "The agent stopped on a prompt this card can't show. Answer it in the terminal."

    /// The folded card's icon.
    nonisolated static func icon(_ a: Attention) -> String {
        if a.isTerminalOnly { return "terminal" }
        if a.isTrustPrompt { return "lock.shield" }
        return switch a.kind {
        case .question: "questionmark.bubble"
        case .permission: "hand.raised"
        case .error: "exclamationmark.triangle"
        default: "bell"
        }
    }

    /// The card's title.
    nonisolated static func headline(_ a: Attention, _ s: AttentionSummary) -> String {
        if a.isTerminalOnly { return "Waiting on a prompt in the terminal" }
        if a.isTrustPrompt { return a.title }
        if a.kind == .permission, let said = a.request?.summary, !said.isEmpty { return said }
        switch (a.kind, s.body) {
        case (.permission, .command(let c)): return "Run " + clipped(c)
        case (.permission, .file(let path, _)): return "Change " + (path as NSString).lastPathComponent
        case (.permission, _): return s.tool.map { "Allow \($0)?" } ?? "The agent wants permission"
        case (.question, _): return "The agent has a question"
        case (.error, _): return "The agent stopped on an error"
        case (.resources, _): return a.title   // a status card, such as computer use's "is using <app>"
        default: return "The agent needs you"
        }
    }

    /// A command's start, for a title; the whole of it is shown under the title.
    private nonisolated static func clipped(_ command: String) -> String {
        let line = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 70 ? String(line.prefix(69)) + "\u{2026}" : line
    }

    /// The filled button: the option the daemon marked as the default (Deny, on a risky approval), else
    /// Allow on a permission.
    nonisolated static func isMain(_ o: AttentionOption, in a: Attention) -> Bool {
        if a.options.contains(where: \.isPrimary) { return o.isPrimary }
        return a.kind == .permission && o.id == a.allowOption?.id
    }
}

/// A few lines of the change a file permission would make, in the diff colors.
struct AttentionDiff: View {
    let lines: [AttentionSummary.DiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                HStack(alignment: .firstTextBaseline, spacing: JC.z(6)) {
                    Text(Self.mark(l.kind)).foregroundStyle(Self.tint(l.kind)).frame(width: JC.z(10), alignment: .center)
                    Text(l.text.isEmpty ? " " : l.text).foregroundStyle(l.kind == .context || l.kind == .hunk ? QI.textMuted : QI.text)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .font(QI.Typo.code)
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
        switch k { case .added: QI.done; case .removed: QI.error; default: QI.textMuted }
    }

    static func fill(_ k: AttentionSummary.DiffLine.Kind) -> Color {
        switch k { case .added: QI.diffAddBg; case .removed: QI.diffRemoveBg; default: .clear }
    }
}
