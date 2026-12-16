import Foundation
import Testing
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct DoomLoopDetectorTests {
    @Test func detectsExactFailingRepeatAndDeduplicates() {
        var d = DoomLoopDetector()
        #expect(d.record(tool: "bash", arguments: "{\"cmd\":\"swift test\"}", ok: false) == nil)
        #expect(d.record(tool: "bash", arguments: "{\"cmd\":\"swift test\"}", ok: false) == nil)
        let alert = d.record(tool: "bash", arguments: "{\"cmd\":\"swift test\"}", ok: false)
        #expect(alert?.kind == .exactRepeat(tool: "bash", count: 3, failing: true))
        // Cooldown: same signature does not spam on the 4th consecutive identical failure.
        #expect(d.record(tool: "bash", arguments: "{\"cmd\":\"swift test\"}", ok: false) == nil)
    }

    @Test func detectsFailingToolThrashWithChangedArgs() {
        var d = DoomLoopDetector()
        for i in 1...3 {
            #expect(d.record(tool: "sim_boot", arguments: "{\"udid\":\"\(i)\"}", ok: false) == nil)
        }
        let alert = d.record(tool: "sim_boot", arguments: "{\"udid\":\"4\"}", ok: false)
        #expect(alert?.kind == .failingToolThrash(tool: "sim_boot", count: 4))
    }

    @Test func detectsAlternatingOscillation() {
        var d = DoomLoopDetector()
        #expect(d.record(tool: "edit", arguments: "a", ok: true) == nil)
        #expect(d.record(tool: "bash", arguments: "test", ok: false) == nil)
        #expect(d.record(tool: "edit", arguments: "a", ok: true) == nil)
        let alert = d.record(tool: "bash", arguments: "test", ok: false)
        #expect(alert?.kind == .oscillation(tools: ["edit", "bash"], cycles: 2))
    }

    @Test func zeroFalsePositivesOnNormalDiverseWork() {
        var d = DoomLoopDetector()
        for i in 0..<40 {
            #expect(d.record(tool: "read", arguments: "file_\(i).swift", ok: true) == nil)
        }
        #expect(d.record(tool: "edit", arguments: "a.swift", ok: true) == nil)
        #expect(d.record(tool: "bash", arguments: "swift test", ok: false) == nil)
        #expect(d.record(tool: "edit", arguments: "b.swift", ok: true) == nil)
        #expect(d.record(tool: "bash", arguments: "swift test", ok: true) == nil)
    }

    @Test func benchmarkDetectorThroughput() {
        var d = DoomLoopDetector()
        let clock = ContinuousClock()
        let start = clock.now
        for i in 0..<25_000 {
            _ = d.record(tool: "read", arguments: "path/\(i).swift", ok: true)
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[PERF] DoomLoopDetector (25,000 steps): %.2f ms (%.3f us/step)", ms, (ms * 1000.0) / 25_000.0))
        #expect(ms < 500.0)
    }
}

@Suite struct StreamingHotPathPerfTests {
    @Test func benchmarkCodexWebSocketBurstDecoding() {
        var payload = [UInt8]()
        let frameCount = 4_000
        let sample = #"{"method":"item/agentMessage/delta","params":{"itemId":"i1","delta":"token "}}"#
        let encodedFrame = CodexWebSocket.text(sample, maskKey: [0x11, 0x22, 0x33, 0x44])
        payload.reserveCapacity(encodedFrame.count * frameCount)
        for _ in 0..<frameCount { payload.append(contentsOf: encodedFrame) }

        let clock = ContinuousClock()
        let t0 = clock.now
        var decoder = CodexWebSocket.Decoder()
        let decoded = decoder.feed(payload)
        let elapsed = clock.now - t0
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[PERF] CodexWebSocket.Decoder (%d masked frames, %d KB): %.2f ms", frameCount, payload.count / 1024, ms))

        #expect(decoded.count == frameCount)
        #expect(!decoder.failed)
        #expect(ms < 1000.0)
    }

    @Test func benchmarkReadableDeltaStreamingNoQuadraticBlowup() {
        let tracker = ReadableDeltaTracker(conversationID: "conv-perf")
        var text = ""
        let chunk = String(repeating: "a", count: 50)
        var lastRev: String? = nil
        let clock = ContinuousClock()
        let t0 = clock.now
        for i in 1...400 {
            text += chunk
            let turn = ReadableTurn(id: "msg#0", kind: .agent, text: text, at: Date(timeIntervalSince1970: 1), streaming: true)
            let page = ReadableTurnsPage(available: true, turns: [turn], cursor: "msg#0", hasEarlier: i == 1 ? false : nil)
            let served = tracker.serve(page, since: lastRev)
            if i > 1 {
                #expect(served.turns.first?.text == chunk)
                #expect(served.turns.first?.textFrom == (i - 1) * 50)
            }
            lastRev = served.revision
        }
        let elapsed = clock.now - t0
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[PERF] ReadableDeltaTracker (400 x 50 B streaming deltas = 20 KB): %.2f ms", ms))
        #expect(ms < 500.0)
    }
}
