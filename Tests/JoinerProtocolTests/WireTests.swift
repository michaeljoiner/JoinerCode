import Testing
import Foundation
@testable import JoinerProtocol

@Test func commandRoundTrips() throws {
    let env = CommandEnvelope(command: .answer(attentionID: "a1", version: 2, optionID: "allow", text: nil))
    let data = try JoinerWire.line(env)
    #expect(data.last == 0x0A)
    let back = try JoinerWire.decoder.decode(CommandEnvelope.self, from: data.dropLast())
    guard case .answer(let id, let v, let opt, _) = back.command else { Issue.record("wrong case"); return }
    #expect(id == "a1" && v == 2 && opt == "allow")
}

@Test func unknownSessionStateDecodesAsWorking() throws {
    let states = try JoinerWire.decoder.decode([SessionState].self, from: Data(#"["ready","starting","somethingNew"]"#.utf8))
    #expect(states == [.ready, .starting, .working])
}
