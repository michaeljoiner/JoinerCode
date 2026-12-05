import AVFoundation
import Testing
@testable import JoinerVoice

@Suite struct VoiceTextTests {
    @Test func joinsWithOneSpace() {
        #expect(VoiceText.join("", "hello") == "hello")
        #expect(VoiceText.join("hello ", " world") == "hello world")
        #expect(VoiceText.join("hello", "") == "hello")
    }

    @Test func cleanDropsLineBreaksSoATerminalNeverSubmits() {
        #expect(VoiceText.clean("  run the\ntests  now\n") == "run the tests now")
        #expect(VoiceText.clean("\n") == "")
    }

    @Test func appendsAfterExistingText() {
        #expect(VoiceText.append("fix it", to: "") == "fix it")
        #expect(VoiceText.append("fix it", to: "please") == "please fix it")
        #expect(VoiceText.append("fix it", to: "please ") == "please fix it")
        #expect(VoiceText.append("", to: "please") == "please")
    }

    @Test func convertsMicAudioToTheAnalyzerRate() throws {
        let src = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let dst = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: src, frameCapacity: 4800))
        buf.frameLength = 4800
        for i in 0..<4800 { buf.floatChannelData![0][i] = sin(Float(i) * 0.05) * 0.5 }
        let conv = try #require(AVAudioConverter(from: src, to: dst))
        conv.primeMethod = .none
        // The resampler holds back its filter's few milliseconds and hands them over with the next
        // buffer, so a stream of buffers comes out at the analyzer's rate with nothing lost.
        var total = 0
        for _ in 0..<5 { total += Int(try #require(MicFeed.convert(buf, with: conv, to: dst)).frameLength) }
        #expect(abs(total - 5 * 1600) <= 300, "got \(total)")
        #expect(MicFeed.level(buf) > 0.5)
    }
}
