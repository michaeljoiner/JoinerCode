import SwiftUI
import JoinerProtocol

struct StateStyle {
    var label: String
    var color: Color     // text color
    var dot: Color
    var emphasis = false
    /// Drives the mark beside the label (`AgentStateBadge`).
    var state: SessionState = .ready
}

enum SessionPresentation {
    static func style(_ s: Session, attention: Attention?) -> StateStyle {
        var style = baseStyle(s, attention: attention)
        style.state = s.state
        // An account at its usage limit holds automatic messages: say so in the state text, in orange.
        // Quiet like the Mac: a limit waits on the clock, not on the person.
        if let limited = limitLabel(s) {
            style.label = limited
            style.color = JC.orange
            style.emphasis = false
        }
        return style
    }

    /// The Mac's wording: "Limit, resets 9:40 PM", or "Limit reached" when no time is known. Nil when
    /// no limit holds the agent.
    static func limitLabel(_ s: Session) -> String? {
        guard s.state != .exited, let hold = s.usageLimit else { return nil }
        if let until = hold.until { return "Limit, resets \(until.timeText)" }
        return "Limit reached"
    }

    /// Words and colours come from the shared table (`Shared/Palette.swift`), so the list, the agent
    /// screen and the widgets say the same thing as the Mac.
    private static func baseStyle(_ s: Session, attention: Attention?) -> StateStyle {
        let state = s.state
        let emphasis = state == .needsInput || state == .error
        let dot: Color = switch state {
        case .waitingForResources, .parked: JC.text2.opacity(0.5)
        case .exited: JC.text2.opacity(0.4)
        default: state.labelColor
        }
        return StateStyle(label: state.label, color: state.labelColor, dot: dot, emphasis: emphasis)
    }

    static func subtitle(_ s: Session) -> String? {
        for candidate in [s.activity, s.lastMessage] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    static func isRunning(_ s: Session) -> Bool { s.state != .exited && s.endReason == nil }
}

struct StateLabel: View {
    var style: StateStyle
    var body: some View {
        HStack(spacing: 6) {
            AgentStateBadge(state: style.state, size: 13)
            Text(style.label).lineLimit(1)
                .font(.footnote.weight(style.emphasis ? .semibold : .regular))
                .foregroundStyle(style.color)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What an agent is doing, readable at a glance and matching the Mac: a turning ring while it works, a
/// check once it has finished, a stop mark once it has ended. Shapes differ as well as colors.
struct AgentStateBadge: View {
    let state: SessionState
    var size: CGFloat = 13

    var body: some View {
        Group {
            switch state {
            case .working: SpinningRing(color: JC.accent, size: size)
            case .starting: SpinningRing(color: JC.accent.opacity(0.55), size: size)
            case .needsInput: symbol("exclamationmark.circle.fill", JC.amber)
            case .done: symbol("checkmark.circle.fill", JC.green)
            case .ready: symbol("circle", JC.green.opacity(0.8))
            case .error: symbol("xmark.octagon.fill", JC.red)
            case .rateLimited: symbol("hourglass.circle.fill", JC.orange)
            case .waitingForResources: symbol("hourglass.circle.fill", JC.purple)
            case .parked: symbol("pause.circle.fill", JC.text2)
            case .exited: symbol("stop.circle.fill", JC.text2.opacity(0.7))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func symbol(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).resizable().scaledToFit().foregroundStyle(color)
    }
}

/// A ring that turns. Only the rotation is animated, and the ring is its own layer, so a row moving
/// as it appears never gets caught in the endless animation (the arc drifting off its track).
struct SpinningRing: View {
    let color: Color
    var size: CGFloat
    @State private var turning = false

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.22), lineWidth: max(1.5, size * 0.16))
            Circle().trim(from: 0, to: 0.3)
                .stroke(color, style: StrokeStyle(lineWidth: max(1.5, size * 0.16), lineCap: .round))
                .animation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    $0.rotationEffect(.degrees(turning ? 360 : 0))
                }
        }
        .padding(size * 0.08)
        .frame(width: size, height: size)
        .geometryGroup()
        .onAppear { turning = true }
    }
}

/// Logo, title lines and state: one row for every list of agents.
struct SessionRow: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var session: Session
    var title: String
    var subtitle: String?
    /// Read the subtitle (activity or last message) from `store.live`, so only this row follows it.
    var liveSubtitle = false
    var attention: Attention?

    private var subagentCount: Int { computer?.store.subagents[session.id]?.filter(\.isRunning).count ?? 0 }

    var body: some View {
        let glyph = computer?.store.harness(session.harnessID)?.glyph ?? "terminal"
        let style = SessionPresentation.style(session, attention: attention)
        let subtitle = liveSubtitle ? computer.flatMap { SessionPresentation.subtitle($0.store.withLive(session)) } : self.subtitle
        HStack(spacing: 12) {
            HarnessLogo(harnessID: session.harnessID, glyph: glyph)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).foregroundStyle(JC.text).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.subheadline).foregroundStyle(JC.text2).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            let helpers = subagentCount
            if helpers > 0 {
                // Subagents the harness spawned and that are still running.
                HStack(spacing: 2) {
                    Image(systemName: "arrow.triangle.branch").font(.caption2.weight(.semibold))
                    Text("\(helpers)").font(.caption.weight(.medium)).monospacedDigit()
                }
                .foregroundStyle(JC.text2)
            }
            StateLabel(style: style)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(style.label)\(subtitle.map { ", " + $0 } ?? "")"
                            + (subagentCount > 0 ? ", \(subagentCount) subagents running" : ""))
    }
}

/// Text field with a mic for dictation and a send button. `onSend` gets the trimmed message.
/// Dictation stops and the field clears before `onSend` runs, so a late transcript or an
/// autocorrect commit cannot put the sent text back.
struct DictationField: View {
    @Binding var text: String
    var prompt: String
    var isBusy = false
    /// Clear the field on send. Turn off when the caller keeps the text until the send succeeds.
    var clearsOnSend = true
    /// Photos and files waiting to go with the message; shows an attach button and their chips.
    var attachments: AttachmentComposer?
    var onSend: (String) -> Void
    @State private var dictation = Dictation()
    @State private var draft = ComposerDraft()
    @FocusState private var focused: Bool

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canSend: Bool {
        guard !isBusy else { return false }
        guard let attachments, !attachments.isEmpty else { return hasText }
        // Sends once every upload has landed, with or without text.
        return (hasText || attachments.readyToSend) && !attachments.uploading && !attachments.hasFailed
    }

    var body: some View {
        VStack(spacing: 0) {
            if let attachments, !attachments.isEmpty || attachments.notice != nil { AttachmentChips(composer: attachments) }
            if let note = dictation.status ?? dictation.problem {
                Text(note)
                    .font(.footnote).foregroundStyle(dictation.problem != nil ? JC.red : JC.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.top, 8)
            }
            row
        }
    }

    private var row: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if let attachments { AttachMenuButton(composer: attachments) }
            TextField(prompt, text: $text, axis: .vertical)
                .id(draft.fieldID)
                .lineLimit(1...5)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit { send() }
                .padding(.vertical, 12)
                .padding(.leading, 6)
            Button {
                let session = draft.beginDictation()
                Task {
                    await dictation.toggle(text: { if draft.accepts(session) { text = $0 } }, current: text)
                }
            } label: {
                Image(systemName: dictation.isListening ? "mic.fill" : "mic")
                    .font(.title3)
                    .foregroundStyle(dictation.isListening ? JC.red : JC.text)
                    .frame(width: 40, height: 44)
            }
            .accessibilityLabel(dictation.isListening ? "Stop dictation" : "Dictate")
            Button { send() } label: {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(canSend ? Color.black : JC.text2)
                    .frame(width: 40, height: 40)
                    .background(canSend ? Color.white.opacity(0.92) : JC.surface, in: Circle())
            }
            .disabled(!canSend)
            .padding(.vertical, 2)
            .accessibilityLabel("Send")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .onDisappear { dictation.stop() }
    }

    private func send() {
        guard canSend, let message = draft.commitSend(of: text, allowEmpty: attachments?.readyToSend == true) else { return }
        dictation.stop()
        guard clearsOnSend else { onSend(message); return }
        let hadFocus = focused
        text = ""
        // The new field identity drops the old field's focus; give it back so the keyboard stays up.
        if hadFocus { Task { focused = true } }
        // If autocorrect recommitted the old text after the clear, clear once more.
        Task { if ComposerDraft.resurfaced(current: text, sent: message) { text = "" } }
        onSend(message)
    }
}

extension Date {
    var timeText: String { formatted(date: .omitted, time: .shortened) }
}

func relative(_ date: Date) -> String {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .abbreviated
    return f.localizedString(for: date, relativeTo: .now)
}
