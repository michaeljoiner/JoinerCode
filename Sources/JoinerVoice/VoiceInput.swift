import AVFoundation
import Observation
import Speech

/// On-device dictation with Apple's SpeechAnalyzer: live text while the person talks, the final text
/// on `finish()`. Used by the Mac app (into a terminal, as one bracketed paste) and the iPhone app
/// (into a message field).
///
/// The audio side lives in `MicFeed`, which is not main-actor isolated: Core Audio calls its tap on
/// its own real-time thread, and a closure created in a main-actor method would trap there under
/// Swift 6. That is what made the old iPhone dictation crash.
@MainActor
@Observable
public final class VoiceInput {
    public enum Phase: Equatable, Sendable {
        case idle
        /// Getting ready: asking for the mic, loading or downloading the speech model.
        case preparing(String)
        case listening
        /// Stopped listening, waiting for the last words.
        case finishing
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    /// Text the recognizer has settled on.
    public private(set) var settled = ""
    /// Words still being heard; they can change.
    public private(set) var volatile = ""
    /// Mic level, 0...1, for a meter.
    public private(set) var level: Float = 0
    /// Called on every change of `text` while listening.
    @ObservationIgnored public var onText: ((String) -> Void)?

    /// Everything heard so far, settled and volatile.
    public var text: String { VoiceText.join(settled, volatile) }
    public var isActive: Bool {
        switch phase { case .preparing, .listening, .finishing: true; default: false }
    }

    @ObservationIgnored private var feed: MicFeed?
    @ObservationIgnored private var analyzer: SpeechAnalyzer?
    @ObservationIgnored private var results: Task<Void, Never>?
    /// Bumped by every start and cancel, so a late result from an earlier run is dropped.
    @ObservationIgnored private var generation = 0

    public init() {}

    /// Starts listening. Errors land in `phase` as `.failed` with a message for the person.
    public func start() async {
        guard !isActive else { return }
        generation &+= 1
        let run = generation
        settled = ""; volatile = ""; level = 0
        phase = .preparing("Starting the microphone")

        guard await Self.micAllowed() else {
            return fail(run, "Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone.")
        }
        guard generation == run else { return }

        do {
            var locale = Locale(identifier: "en-US")
            if let match = await SpeechTranscriber.supportedLocale(equivalentTo: .current) { locale = match }
            let module: any SpeechModule
            let stream: AsyncThrowingStream<(String, Bool), Error>
            if SpeechTranscriber.isAvailable {
                let t = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                          reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
                module = t
                stream = Self.texts(t.results.map { (String($0.text.characters), $0.isFinal) })
            } else {
                let t = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
                module = t
                stream = Self.texts(t.results.map { (String($0.text.characters), $0.isFinal) })
            }

            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                phase = .preparing("Downloading the speech model. This only happens once.")
                try await request.downloadAndInstall()
            }
            guard generation == run else { return }

            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                return fail(run, "Dictation isn't available for this language.")
            }
            let analyzer = SpeechAnalyzer(modules: [module])
            try await analyzer.prepareToAnalyze(in: format)
            guard generation == run else { return }

            let feed = try MicFeed(target: format) { [weak self] level in
                Task { @MainActor in
                    guard let self, self.generation == run else { return }
                    self.level = level
                }
            }
            self.analyzer = analyzer
            self.feed = feed
            results = Task { [weak self] in
                do {
                    for try await (text, final) in stream {
                        guard let self, self.generation == run else { return }
                        self.apply(text, final: final)
                    }
                } catch {
                    guard let self, self.generation == run, self.phase == .listening else { return }
                    self.fail(run, "Dictation stopped: \(error.localizedDescription)")
                }
            }
            try await analyzer.start(inputSequence: feed.inputs)
            try feed.start()
            guard generation == run else { feed.stop(); return }
            phase = .listening
        } catch {
            fail(run, Self.message(for: error))
        }
    }

    /// Stops listening, waits for the last words (up to a couple of seconds), and returns all the
    /// text. Returns "" if nothing was heard or it wasn't listening.
    @discardableResult
    public func finish() async -> String {
        // Still starting (asking for the mic, loading the model): nothing was heard yet. Cancelling
        // bumps the generation, which is what stops `start()` partway. Ending here without that let
        // the start run on and open the mic after the person had stopped, with nothing listening.
        guard phase == .listening else { cancel(); return "" }
        let run = generation
        phase = .finishing
        level = 0
        feed?.stop()
        if let analyzer {
            let done = Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
            // The last words normally come back in a few hundred milliseconds. Don't hang on a stuck model.
            let timeout = Task { try? await Task.sleep(for: .seconds(3)); done.cancel() }
            _ = await done.value
            timeout.cancel()
        }
        await results?.value
        guard generation == run else { return "" }
        let out = VoiceText.clean(text)
        tearDown()
        phase = .idle
        return out
    }

    /// Stops at once and drops what was heard.
    public func cancel() {
        generation &+= 1
        tearDown()
        settled = ""; volatile = ""; level = 0
        phase = .idle
    }

    /// Clears a failure so the next start shows no stale message.
    public func reset() { if case .failed = phase { phase = .idle } }

    private func apply(_ text: String, final: Bool) {
        if final { settled = VoiceText.join(settled, text); volatile = "" } else { volatile = text }
        onText?(self.text)
    }

    private func fail(_ run: Int, _ message: String) {
        guard generation == run else { return }
        tearDown()
        phase = .failed(message)
    }

    private func tearDown() {
        feed?.stop(); feed = nil
        results?.cancel(); results = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        level = 0
    }

    /// Wraps a module's results so both transcriber kinds look the same.
    nonisolated private static func texts<S: AsyncSequence & Sendable>(_ s: S) -> AsyncThrowingStream<(String, Bool), Error>
    where S.Element == (String, Bool) {
        AsyncThrowingStream { c in
            let t = Task {
                do { for try await e in s { c.yield(e) }; c.finish() } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }

    private static func micAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    private static func message(for error: Error) -> String {
        if let e = error as? MicFeed.Failure { return e.message }
        return "Dictation couldn't start: \(error.localizedDescription)"
    }
}

/// Text helpers, kept apart for tests.
public enum VoiceText {
    /// Joins two pieces of text with one space between them.
    public static func join(_ a: String, _ b: String) -> String {
        let a2 = a.trimmingCharacters(in: .whitespacesAndNewlines), b2 = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a2.isEmpty { return b2 }
        if b2.isEmpty { return a2 }
        return a2 + " " + b2
    }

    /// Final text for a paste: single spaces, no line breaks (a newline in a terminal can submit).
    public static func clean(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// `existing` plus `dictated`, with a space between them when `existing` doesn't end in one.
    public static func append(_ dictated: String, to existing: String) -> String {
        guard !dictated.isEmpty else { return existing }
        if existing.isEmpty || existing.last?.isWhitespace == true { return existing + dictated }
        return existing + " " + dictated
    }
}
