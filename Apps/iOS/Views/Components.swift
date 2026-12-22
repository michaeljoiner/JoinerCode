import SwiftUI
import JoinerProtocol

enum SessionPresentation {
    /// The account's usage limit, in the Mac's words: "Limit, resets 9:40 PM", or "Limit reached" when
    /// no time is known. Nil when no limit holds the agent.
    static func limitLabel(_ s: Session) -> String? {
        guard s.state != .exited, let hold = s.usageLimit else { return nil }
        if let until = hold.until { return "Limit, resets \(until.timeText)" }
        return "Limit reached"
    }

    /// The header's state chip, only when there is something to say: "Needs you", "Failed" (an error,
    /// or an ended session with an open failure card), "Rate limited", "Waiting for memory". Working,
    /// done and ready say nothing; the mark already does. Color only for needs you and failures.
    static func chip(_ s: Session, failed: Bool) -> (text: String, color: Color)? {
        if failed || s.state == .error { return ("Failed", QI.errorText) }
        switch s.state {
        case .needsInput: return ("Needs you", QI.attentionText)
        case .rateLimited: return ("Rate limited", QI.textMuted)
        case .waitingForResources: return ("Waiting for memory", QI.textMuted)
        default: return limitLabel(s).map { ($0, QI.textMuted) }
        }
    }

    /// The state in words, for VoiceOver.
    static func spoken(_ s: Session, failed: Bool) -> String {
        failed ? "Failed" : (limitLabel(s) ?? s.state.label)
    }

    static func subtitle(_ s: Session) -> String? {
        for candidate in [s.activity, s.lastMessage] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    static func isRunning(_ s: Session) -> Bool { s.state != .exited && s.endReason == nil }

    /// A done or parked row fades to `doneOpacity`, as does an ended one under History.
    static func faded(_ s: Session, failed: Bool) -> Bool {
        if failed { return false }
        return s.state == .done || s.state == .parked || !isRunning(s)
    }
}

/// The one status mark at the trailing edge of an agent row, the same on every client (design 5.3.2):
/// a spinner while it works, the needs-you dot with its halo, a muted check when done, a red dot when
/// it failed, an hourglass while it waits on a limit or on memory, a pause glyph when parked, and
/// nothing when ready or ended.
struct StatusMark: View {
    let state: SessionState
    /// An ended chat session with an open failure card.
    var failed = false

    var body: some View {
        Group {
            if failed { dot(QI.error, halo: false) }
            else {
                switch state {
                case .starting, .working: SpinningRing(color: QI.accent, size: QI.Metric.markSpinner)
                case .needsInput: dot(QI.attention, halo: true)
                case .done: symbol("checkmark")
                case .error: dot(QI.error, halo: false)
                case .rateLimited, .waitingForResources: symbol("hourglass")
                case .parked: symbol("pause.fill")
                case .ready, .exited: Color.clear
                }
            }
        }
        .frame(width: QI.Metric.markSpinner + 2 * QI.Metric.markHalo, height: QI.Metric.markSpinner + 2 * QI.Metric.markHalo)
        .accessibilityHidden(true)
    }

    private func dot(_ color: Color, halo: Bool) -> some View {
        Circle().fill(color)
            .frame(width: QI.Metric.markDot, height: QI.Metric.markDot)
            .padding(halo ? QI.Metric.markHalo : 0)
            .background { if halo { Circle().fill(QI.attentionHalo) } }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: QI.Metric.markSpinner - 1, weight: .semibold))
            .foregroundStyle(QI.textMuted)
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
            Circle().stroke(color.opacity(QI.Metric.markSpinnerTrackOpacity), lineWidth: QI.Metric.markSpinnerStroke)
            Circle().trim(from: 0, to: 0.3)
                .stroke(color, style: StrokeStyle(lineWidth: QI.Metric.markSpinnerStroke, lineCap: .round))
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

/// One agent in a list: glyph, title, one line of what it's doing, "+N" running subagents, and one
/// status mark. Done, parked and ended rows fade; color is only for needs you and failures.
struct SessionRow: View {
    @Environment(Computer.self) private var computer: Computer?
    var session: Session
    var title: String
    var subtitle: String?
    /// Read the subtitle (activity or last message) from `store.live`, so only this row follows it.
    var liveSubtitle = false

    private var subagentCount: Int { computer?.store.subagents[session.id]?.filter(\.isRunning).count ?? 0 }

    var body: some View {
        let store = computer?.store
        let glyph = store?.harness(session.harnessID)?.glyph ?? "terminal"
        let failed = store?.failureCard(for: session.id) != nil
        let subtitle = liveSubtitle ? store.flatMap { SessionPresentation.subtitle($0.withLive(session)) } : self.subtitle
        let helpers = subagentCount
        HStack(spacing: QI.Metric.space3) {
            if session.isCoordinator {
                Image(systemName: "safari")
                    .font(.system(size: QI.Metric.glyph - 2, weight: .medium))
                    .foregroundStyle(QI.coordinator)
                    .frame(width: QI.Metric.glyph, height: QI.Metric.glyph)
            } else {
                HarnessLogo(harnessID: session.harnessID, glyph: glyph, size: QI.Metric.glyph)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(QI.Typo.row).foregroundStyle(QI.text).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
                }
            }
            Spacer(minLength: QI.Metric.space2)
            if helpers > 0 {
                Text("+\(helpers)").font(QI.Typo.chip).foregroundStyle(QI.textMuted)
            }
            StatusMark(state: session.state, failed: failed)
        }
        .frame(minHeight: QI.Metric.rowHeight - 20)
        .opacity(SessionPresentation.faded(session, failed: failed) ? QI.Metric.doneOpacity : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(SessionPresentation.spoken(session, failed: failed))\(subtitle.map { ", " + $0 } ?? "")"
                            + (helpers > 0 ? ", \(helpers) subagents running" : ""))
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
    /// What VoiceOver calls the send arrow: "Send" when the agent is idle, "Queue" while it works.
    var sendLabel = "Send"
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
                    .font(QI.Typo.secondary).foregroundStyle(dictation.problem != nil ? QI.errorText : QI.textMuted)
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
                // The padding is most of the bar's height but isn't part of the field, so a tap there
                // brought no keyboard. The whole padded area focuses the field.
                .contentShape(.rect)
                .simultaneousGesture(TapGesture().onEnded { if !focused { focused = true } })
            Button {
                let session = draft.beginDictation()
                Task {
                    await dictation.toggle(text: { if draft.accepts(session) { text = $0 } }, current: text)
                }
            } label: {
                Image(systemName: dictation.isListening ? "mic.fill" : "mic")
                    .font(.title3)
                    .foregroundStyle(dictation.isListening ? QI.accent : QI.text)
                    .frame(width: 40, height: 44)
            }
            .accessibilityLabel(dictation.isListening ? "Stop dictation" : "Dictate")
            Button { send() } label: {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(canSend ? QI.bg : QI.textMuted)
                    .frame(width: 40, height: 40)
                    .background(canSend ? QI.text : QI.control, in: Circle())
            }
            .disabled(!canSend)
            .padding(.vertical, 2)
            .accessibilityLabel(sendLabel)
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

extension Date {
    /// "now", "4m", "2h", "3d": an age in a row.
    var compactAge: String {
        let s = max(0, Int(Date.now.timeIntervalSince(self)))
        return s < 60 ? "now" : s < 3600 ? "\(s / 60)m" : s < 86_400 ? "\(s / 3600)h" : "\(s / 86_400)d"
    }
}

func relative(_ date: Date) -> String {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .abbreviated
    return f.localizedString(for: date, relativeTo: .now)
}
