import AVFoundation
import Speech
import Observation

/// Press-to-talk dictation into a text field, on device when the language supports it.
@MainActor
@Observable
final class Dictation {
    private(set) var isListening = false
    private(set) var denied = false

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var prefix = ""
    /// Bumped by every start and stop. A recognition callback from an earlier session (the extra
    /// one `cancel()` fires, a late partial) carries an older value and is ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var tapInstalled = false

    /// Starts or stops listening. `text` is updated live with the existing text plus the transcript.
    func toggle(text: @escaping @MainActor (String) -> Void, current: String) async {
        if isListening { stop(); return }
        guard await authorize() else { denied = true; return }
        denied = false
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable else { denied = true; return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        self.request = request
        prefix = current.isEmpty || current.hasSuffix(" ") ? current : current + " "
        generation &+= 1
        let session = generation

        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audio.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            nonisolated(unsafe) let req = request
            removeTap()
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                req.append(buffer)
            }
            tapInstalled = true
            engine.prepare()
            try engine.start()
        } catch {
            stop(); return
        }
        isListening = true
        let base = prefix
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let finished = result?.isFinal ?? false || error != nil
            Task { @MainActor in
                guard let self, self.generation == session, self.isListening else { return }
                if let transcript { text(base + transcript) }
                if finished { self.stop() }
            }
        }
    }

    func stop() {
        generation &+= 1
        if engine.isRunning { engine.stop() }
        removeTap()
        request?.endAudio()
        task?.cancel()
        request = nil; task = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Safe to call whether or not a tap is installed (a second install would raise).
    private func removeTap() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    private func authorize() async -> Bool {
        let speech = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}
