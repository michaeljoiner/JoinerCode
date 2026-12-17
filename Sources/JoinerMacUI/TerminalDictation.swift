import AppKit
import SwiftUI
import JoinerTerminal
import JoinerVoice

/// Dictation into an agent's terminal. ⌥⌘V (or the mic on the terminal) starts listening; the words
/// show live in a bar over the terminal. ⌥⌘V again, or the mic, pastes the text into the terminal
/// once, as a bracketed paste, without pressing Return, so it works the same in every harness: a
/// leading `/` or `!` is text, not a command. Esc drops it.
@MainActor
@Observable
final class TerminalDictation {
    static let shared = TerminalDictation()

    let voice = VoiceInput()
    /// The run whose terminal gets the text (`Session.runKey`).
    private(set) var runKey: String?
    /// A note after a run: where the text went, or why nothing did. Cleared on the next start.
    private(set) var note: String?
    @ObservationIgnored private var noteClear: Task<Void, Never>?
    /// ⌥⌘V on a chat agent: its composer's mic starts or stops (`ReaderComposer` follows this).
    private(set) var composerRequest: ComposerRequest?

    /// Which chat agent's composer should toggle its mic; `tick` makes each press a change.
    struct ComposerRequest: Equatable { var sessionID: String; var tick: Int }

    private init() {}

    /// Starts or stops dictation in a chat agent's composer, which puts the words in its box.
    func toggleComposer(sessionID: String) {
        composerRequest = ComposerRequest(sessionID: sessionID, tick: (composerRequest?.tick ?? 0) &+ 1)
    }

    func isTarget(_ runKey: String) -> Bool { self.runKey == runKey && (voice.isActive || note != nil || isFailed) }
    var isFailed: Bool { if case .failed = voice.phase { true } else { false } }

    /// Starts listening for `runKey`'s terminal, or finishes and pastes if already listening.
    func toggle(runKey: String) {
        if voice.isActive {
            if voice.phase == .finishing { return }
            Task { await finish() }
            return
        }
        start(runKey: runKey)
    }

    func start(runKey: String) {
        noteClear?.cancel(); note = nil
        voice.reset()
        self.runKey = runKey
        Task { await voice.start() }
    }

    /// Stops listening and pastes what was heard.
    func finish() async {
        guard let runKey else { voice.cancel(); return }
        let text = await voice.finish()
        guard !text.isEmpty else { show("Didn't catch anything.") ; return }
        if TerminalPool.shared.paste(text, runKey: runKey) {
            note = nil
            self.runKey = nil
            TerminalPool.shared.requestFocus()
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            show("The terminal wasn't ready. The text is on the clipboard.")
        }
    }

    func cancel() {
        voice.cancel()
        noteClear?.cancel(); note = nil
        runKey = nil
    }

    private func show(_ message: String) {
        note = message
        noteClear?.cancel()
        noteClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.note = nil
            if !self.voice.isActive { self.runKey = nil }
        }
    }

    /// ⌥⌘V, whatever has focus (a terminal would otherwise take it).
    nonisolated static func isToggleKey(chars: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        return mods == [.command, .option] && chars?.lowercased() == "v"
    }
}

extension AppModel {
    /// ⌥⌘V dictates to the agent on screen: into the composer for a chat agent, into the terminal
    /// otherwise. Esc drops a terminal dictation in progress. Installed once.
    func installDictationKeys() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let took = MainActor.assumeIsolated { () -> Bool in
                let dictation = TerminalDictation.shared
                if event.keyCode == 53, dictation.voice.isActive {   // Esc
                    dictation.cancel()
                    return true
                }
                guard TerminalDictation.isToggleKey(chars: event.charactersIgnoringModifiers, modifiers: event.modifierFlags),
                      let window = event.window, window.sheetParent == nil, window.attachedSheet == nil else { return false }
                if dictation.voice.isActive { dictation.toggle(runKey: dictation.runKey ?? ""); return true }
                guard let self, let s = self.paletteCurrentSession, s.state != .exited else { TerminalSound.beep(); return true }
                if s.chatMode == true { dictation.toggleComposer(sessionID: s.id); return true }
                // Dictated text lands in the terminal, so show it.
                if self.pane(for: s) != .terminal { self.openTerminal(s.id) }
                dictation.start(runKey: s.runKey)
                return true
            }
            return took ? nil : event
        }
    }
}

/// The mic in the terminal's corner, and the live bar while dictating to it.
struct TerminalDictationOverlay: View {
    let runKey: String
    private var dictation: TerminalDictation { .shared }

    var body: some View {
        let active = dictation.isTarget(runKey)
        VStack(alignment: .trailing, spacing: 6) {
            if active { bar }
            Button { dictation.toggle(runKey: runKey) } label: {
                Image(systemName: active && dictation.voice.isActive ? "mic.fill" : "mic")
                    .font(JC.ui(JC.Size.body, weight: .medium))
                    .foregroundStyle(active && dictation.voice.isActive ? QI.accent : QI.text.opacity(0.75))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(QI.panel.opacity(0.9)))
                    .overlay(Circle().strokeBorder(QI.separator, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(active && dictation.voice.isActive ? "Paste what you said (⌥⌘V). Esc drops it." : "Dictate to this agent (⌥⌘V)")
            .opacity(active ? 1 : 0.55)
        }
        .padding(10)
    }

    private var bar: some View {
        let voice = dictation.voice
        return HStack(alignment: .center, spacing: 8) {
            LevelBars(level: voice.phase == .listening ? voice.level : 0)
            Text(line).font(JC.ui(JC.Size.small)).foregroundStyle(lineColor)
                .lineLimit(3).truncationMode(.head)
                .frame(maxWidth: 420, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(QI.panel.opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
    }

    private var line: String {
        let voice = dictation.voice
        if let note = dictation.note { return note }
        switch voice.phase {
        case .preparing(let m): return m
        case .listening: return voice.text.isEmpty ? "Listening… ⌥⌘V pastes, Esc cancels" : voice.text
        case .finishing: return voice.text.isEmpty ? "Finishing…" : voice.text
        case .failed(let m): return m
        case .idle: return ""
        }
    }

    private var lineColor: Color {
        if dictation.isFailed { return QI.errorText }
        return dictation.voice.text.isEmpty || dictation.note != nil ? QI.textMuted : QI.text
    }
}

private struct LevelBars: View {
    let level: Float
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                let on = level > Float(i) * 0.22
                Capsule().fill(on ? QI.accent : QI.text.opacity(0.25))
                    .frame(width: 3, height: 5 + CGFloat(i) * 3)
            }
        }
        .animation(.easeOut(duration: 0.08), value: level)
        .frame(height: 14)
    }
}
