import AVFoundation
import Speech

/// The microphone, converted to the analyzer's format and handed over as `AnalyzerInput`.
///
/// Deliberately not main-actor isolated: the tap block runs on Core Audio's real-time thread. Its
/// state is either set before the tap is installed and never changed, or guarded by `lock`.
final class MicFeed: @unchecked Sendable {
    struct Failure: Error { let message: String }

    let inputs: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let engine = AVAudioEngine()
    private let target: AVAudioFormat
    private let onLevel: @Sendable (Float) -> Void
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var running = false
    private var lastLevelAt: UInt64 = 0

    init(target: AVAudioFormat, onLevel: @escaping @Sendable (Float) -> Void) throws {
        self.target = target
        self.onLevel = onLevel
        (inputs, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
    }

    func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .spokenAudio,
                                    options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            throw Failure(message: "The microphone is busy (a call or another app may be using it).")
        }
        #endif
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // Installing a tap on a format with no channels or no sample rate raises an Objective-C
        // exception, which no Swift catch can stop. Check first.
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw Failure(message: "No microphone found.")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw Failure(message: "The microphone's audio format isn't supported.")
        }
        converter.primeMethod = .none
        lock.withLock { self.converter = converter; running = true }
        installTap(on: input, format: format)
        engine.prepare()
        do { try engine.start() } catch {
            stop()
            throw Failure(message: "The microphone couldn't start: \(error.localizedDescription)")
        }
    }

    /// Safe to call more than once and from any thread.
    func stop() {
        let wasRunning = lock.withLock { () -> Bool in
            defer { running = false; converter = nil }
            return running
        }
        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
        continuation.finish()
    }

    deinit { stop() }

    /// Nonisolated on purpose; see the type's comment.
    private func installTap(on input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
    }

    private func receive(_ buffer: AVAudioPCMBuffer) {
        guard let converter = lock.withLock({ running ? converter : nil }) else { return }
        reportLevel(buffer)
        guard let out = Self.convert(buffer, with: converter, to: target) else { return }
        continuation.yield(AnalyzerInput(buffer: out))
    }

    /// RMS of the first channel, mapped to 0...1, at most about 20 times a second.
    private func reportLevel(_ buffer: AVAudioPCMBuffer) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastLevelAt > 50_000_000 else { return }
        lastLevelAt = now
        onLevel(Self.level(buffer))
    }

    static func level(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { let s = data[0][i]; sum += s * s }
        let rms = (sum / Float(n)).squareRoot()
        // -50 dB is silence, 0 dB is full scale.
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 50) / 50))
    }

    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to target: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == target { return buffer }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var handed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if handed { inputStatus.pointee = .noDataNow; return nil }
            handed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, out.frameLength > 0 else { return nil }
        return out
    }
}
