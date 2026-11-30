import Testing
import Foundation
@testable import JoinerDaemonKit

@Suite struct ScreencastTests {
    @Test func framingRoundTripsAcrossChunks() {
        let a = Data([0xFF, 0xD8, 1, 2, 3]), b = Data(repeating: 7, count: 300)
        var stream = ScreencastFraming.encode(a)
        stream.append(ScreencastFraming.encode(b))
        #expect(stream.prefix(4) == Data([0, 0, 0, 5]))
        var dec = ScreencastFraming.Decoder()
        var out: [Data] = []
        for byte in stream { out.append(contentsOf: dec.push(Data([byte]))) }
        #expect(out == [a, b])
        var whole = ScreencastFraming.Decoder()
        #expect(whole.push(stream) == [a, b])
    }

    @Test func oversizedRecordOverflows() {
        var dec = ScreencastFraming.Decoder()
        #expect(dec.push(Data([0x7F, 0xFF, 0xFF, 0xFF])).isEmpty)
        #expect(dec.overflowed)
    }

    @Test func parsesFirstLines() throws {
        func obj(_ s: String) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]) }
        #expect(ScreencastRequest.parse(try obj(#"{"screencast":"s1","tab":"3","maxWidth":1280}"#)) == .stream(session: "s1", tab: 3, maxWidth: 1280))
        #expect(ScreencastRequest.parse(try obj(#"{"screencast":"s1","tab":"","maxWidth":99999}"#)) == .stream(session: "s1", tab: nil, maxWidth: 3000))
        #expect(ScreencastRequest.parse(try obj(#"{"browserTabs":"s1"}"#)) == .tabs(session: "s1"))
        guard case .input(let s, let tab, let e)? = ScreencastRequest.parse(
            try obj(#"{"browserInput":"s1","tab":"","event":{"kind":"mouse","type":"down","nx":0.5,"ny":0.25,"clickCount":2}}"#)) else {
            Issue.record("not an input request"); return
        }
        #expect(s == "s1" && tab == nil && e.kind == .mouse && e.type == "down" && e.nx == 0.5 && e.ny == 0.25 && e.clickCount == 2)
        #expect(ScreencastRequest.parse(try obj(#"{"hook":"Stop","session":"s1"}"#)) == nil)
    }
}
