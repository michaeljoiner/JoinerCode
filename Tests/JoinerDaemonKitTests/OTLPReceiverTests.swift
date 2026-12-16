import Foundation
import Testing
@testable import JoinerDaemonKit

@Suite(.serialized) struct OTLPReceiverTests {
    private func tempDir() -> URL {
        URL(fileURLWithPath: "/private/tmp/claude-501/s/520650903201/scratchpad/otlp-\(UUID().uuidString)")
    }

    private func body(spans: [(session: String, input: Int, cacheRead: Int, cacheCreate: Int)]) -> Data {
        func attr(_ k: String, int v: Int) -> String { #"{"key":"\#(k)","value":{"intValue":"\#(v)"}}"# }
        let items = spans.map { s in
            #"{"name":"chat","startTimeUnixNano":"1000000000","endTimeUnixNano":"1250000000","attributes":["#
            + [attr("gen_ai.usage.input_tokens", int: s.input), attr("gen_ai.usage.output_tokens", int: 10),
               attr("gen_ai.usage.cache_read_input_tokens", int: s.cacheRead),
               attr("gen_ai.usage.cache_creation_input_tokens", int: s.cacheCreate),
               #"{"key":"session.id","value":{"stringValue":"\#(s.session)"}}"#].joined(separator: ",") + "]}"
        }.joined(separator: ",")
        return Data(#"{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"claude"}}]},"scopeSpans":[{"spans":["# .utf8) + Data(items.utf8) + Data("]}]}]}".utf8)
    }

    @Test func exactCacheHitRateFromSyntheticSpans() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let r = OTLPReceiver(directory: dir)
        // 100 input + 700 read + 200 created = 1000 prompt tokens, 700 read: exactly 70%.
        r.ingest(body(spans: [("s1", 100, 700, 200)]))
        // A second session: 500 read of 1000.
        r.ingest(body(spans: [("s2", 500, 500, 0)]))
        let rep = r.report()
        #expect(rep.bySession["s1"]?.cacheHitRate == 0.7)
        #expect(rep.bySession["s2"]?.cacheHitRate == 0.5)
        #expect(rep.byHarness["claude"]?.calls == 2)
        #expect(rep.byHarness["claude"]?.cacheHitRate == 1200.0 / 2000.0)
        #expect(rep.byHarness["claude"]?.meanLatencyMs == 250)
    }

    @Test func memoryStaysFlatOverTenThousandSpans() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let r = OTLPReceiver(directory: dir)
        // Warm up: one batch of 500 so the file handle, encoders and session table exist.
        r.ingest(body(spans: (0..<500).map { ("w\($0 % 8)", 100, 700, 200) }))
        let before = Self.footprint()
        for batch in 0..<95 {
            r.ingest(body(spans: (0..<100).map { ("s\(($0 + batch) % 8)", 100, 700, 200) }))
        }
        let after = Self.footprint()
        let rep = r.report()
        #expect(rep.byHarness["claude"]?.calls == 10_000)
        #expect(rep.byHarness["claude"]?.cacheHitRate == 0.7)
        #expect(after - before < 8 << 20, "grew by \((after - before) >> 10) KB")
        // Everything is on disk, not in memory.
        let size = (try FileManager.default.attributesOfItem(atPath: dir.appending(path: "spans-0.jsonl").path)[.size] as? Int) ?? 0
        #expect(size > 500_000)
    }

    @Test func segmentsAreCappedOnDisk() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let r = OTLPReceiver(directory: dir)
        for _ in 0..<(OTLPReceiver.segmentBytes * (OTLPReceiver.maxSegments + 1) / 200 / 100 + 50) {
            r.ingest(body(spans: (0..<100).map { _ in ("s", 1, 1, 1) }))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.count <= OTLPReceiver.maxSegments)
        #expect(Retention.size(of: dir) <= OTLPReceiver.segmentBytes * OTLPReceiver.maxSegments)
    }

    @Test func reloadRebuildsTotalsFromDisk() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let r = OTLPReceiver(directory: dir)
        r.ingest(body(spans: [("a", 100, 300, 0), ("a", 100, 300, 0)]))
        let fresh = OTLPReceiver(directory: dir)
        fresh.reload()
        #expect(fresh.report().bySession["a"]?.cacheHitRate == 0.75)
    }

    @Test func listensOnLoopbackAndAcceptsHTTPPost() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let r = OTLPReceiver(directory: dir)
        defer { r.stop() }
        let port = try #require(r.startOnDemand())
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/traces")!)
        req.httpMethod = "POST"
        req.httpBody = body(spans: [("http", 100, 100, 0)])
        let (_, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(r.report().bySession["http"]?.cacheHitRate == 0.5)
        #expect(OTLPReceiver.environment(port: port)["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://127.0.0.1:\(port)")
    }

    @Test func fastFailCatchesEmptyAndConflictMarkers() {
        #expect(FastFail.problems(inDiff: "") == ["The diff is empty."])
        let bad = "+++ b/a.swift\n+<<<<<<< HEAD\n+x\n+=======\n+y\n+>>>>>>> other\n"
        #expect(FastFail.problems(inDiff: bad).count == 1)
        #expect(FastFail.problems(inDiff: "+++ b/a.md\n+Title\n+=======\n").isEmpty)
    }

    @Test func blindJudgeParsesLabelsAndHidesNames() {
        let p = BlindJudge.prompt(task: "Fix it", diffs: [(label: "A", diff: "d1"), (label: "B", diff: "d2")])
        #expect(p.contains("Solution A") && !p.contains("claude"))
        let v = BlindJudge.parse(#"Sure. {"scores": {"A": {"score": 82, "notes": "ok"}, "B": {"score": 150}}}"#)
        #expect(v["A"]?.score == 82 && v["A"]?.notes == "ok")
        #expect(v["B"]?.score == 100)
    }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
