import Testing
import Foundation
@testable import JoinerProtocol

@Suite struct ReadableDeltaPageTests {
    /// A page from an older daemon (no `revision`, `order`, `textFrom` or `outputCut`) still decodes,
    /// and is not a delta.
    @Test func oldPageShapeDecodes() throws {
        let json = #"{"available":true,"cursor":"t1","turns":[{"id":"t1","kind":"tool","text":"Bash ls","failed":false,"#
            + #""at":"2026-11-13T10:00:00Z","tool":"Bash","call":{"input":"ls","output":"a\nb","truncated":true}}]}"#
        let page = try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data(json.utf8))
        #expect(page.revision == nil && page.order == nil)
        #expect(page.turns[0].textFrom == nil && page.turns[0].call?.outputCut == nil && page.turns[0].call?.truncated == true)
        #expect(page.expanded(holding: []) == page)
    }

    @Test func expandsADeltaPage() throws {
        let held = [ReadableTurn(id: "u1", kind: .owner, text: "hi"), ReadableTurn(id: "a1", kind: .agent, text: "Héllo")]
        let grown = ReadableTurn(id: "a1", kind: .agent, text: " wörld", streaming: true, textFrom: "Héllo".utf8.count)
        let page = ReadableTurnsPage(available: true, turns: [grown, ReadableTurn(id: "t1", kind: .tool, text: "ls")],
                                     cursor: "t1", revision: "e.4", order: ["u1", "a1", "t1"])
        let decoded = try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: JoinerWire.encoder.encode(page))
        let whole = try #require(decoded.expanded(holding: held))
        #expect(whole.order == nil && whole.revision == "e.4" && whole.cursor == "t1")
        #expect(whole.turns.map(\.id) == ["u1", "a1", "t1"])
        #expect(whole.turns[1].text == "Héllo wörld" && whole.turns[1].textFrom == nil && whole.turns[1].streaming == true)
        // Held text of another length: the delta can't be applied.
        #expect(decoded.expanded(holding: [held[0], ReadableTurn(id: "a1", kind: .agent, text: "Hi")]) == nil)
    }
}
