import Observation
import JoinerVoice

/// Press-to-talk dictation into a text field, on device (`JoinerVoice.VoiceInput`, Apple's
/// SpeechAnalyzer). The old version ran its audio and recognition callbacks with main-actor
/// isolation, which traps under Swift 6 when Core Audio calls them from its own thread.
@MainActor
@Observable
final class Dictation {
    let voice = VoiceInput()
    var isListening: Bool { voice.isActive }
    /// Set when dictation couldn't start or stopped with an error; `problem` says why.
    var denied: Bool { problem != nil }
    var problem: String? { if case .failed(let m) = voice.phase { m } else { nil } }
    /// Model download or mic start in progress.
    var status: String? { if case .preparing(let m) = voice.phase { m } else { nil } }

    /// Starts or stops listening. `text` gets the field's text before dictation plus what's heard, live.
    func toggle(text: @escaping @MainActor (String) -> Void, current: String) async {
        if isListening { await finish(text: text, current: current); return }
        voice.reset()
        let base = current
        voice.onText = { heard in text(VoiceText.append(heard, to: base)) }
        pending = (text, base)
        await voice.start()
    }

    /// Stops at once (sending, leaving the screen). What was heard is already in the field from the
    /// live updates; nothing is written after this, so a cleared field stays clear.
    func stop() {
        pending = nil
        voice.onText = nil
        if isListening { voice.cancel() }
    }

    @ObservationIgnored private var pending: ((@MainActor (String) -> Void), String)?

    private func finish(text: @escaping @MainActor (String) -> Void, current: String) async {
        let base = pending?.1 ?? current
        pending = nil
        voice.onText = nil
        let heard = await voice.finish()
        if !heard.isEmpty { text(VoiceText.append(heard, to: base)) }
    }
}
