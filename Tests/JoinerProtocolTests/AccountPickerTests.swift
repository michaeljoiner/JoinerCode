import Foundation
import Testing
@testable import JoinerProtocol

@Suite struct AccountPickerTests {
    func account(_ label: String, five: Double? = nil, week: Double? = nil, resets: Date? = nil) -> Account {
        var a = Account(id: label, harnessID: "claude", label: label)
        if let five { a.usage = UsageSnapshot(windowLabel: "5h", fraction: five, resetsAt: resets) }
        if let week { a.weeklyUsage = UsageSnapshot(windowLabel: "weekly", fraction: week) }
        return a
    }

    @Test func preferredAccountWinsUnderTheCeiling() {
        let p = AccountPicker.pick([account("a", five: 0.2), account("b", five: 0.1)], harnessID: "claude", preferred: "a")
        #expect(p.account?.id == "a")
        #expect(p.note == nil)
    }

    @Test func skipsAccountsOver85PercentOfEitherWindow() {
        let accts = [account("a", five: 0.9), account("b", five: 0.3, week: 0.95), account("c", five: 0.5, week: 0.4)]
        let p = AccountPicker.pick(accts, harnessID: "claude", preferred: "a")
        #expect(p.account?.id == "c")
        #expect(p.note?.contains("a is over 85%") == true)
    }

    @Test func exactlyAtTheCeilingIsStillAllowed() {
        #expect(AccountPicker.pick([account("a", five: 0.85)], harnessID: "claude", preferred: "a").account?.id == "a")
    }

    @Test func allOverFallsBackToMostRoomWithAMessage() {
        let now = Date()
        let accts = [account("a", five: 0.97, resets: now.addingTimeInterval(7200)), account("b", five: 0.9, resets: now.addingTimeInterval(3600))]
        let p = AccountPicker.pick(accts, harnessID: "claude", harnessName: "Claude Code", now: now)
        #expect(p.account?.id == "b")
        #expect(p.note?.contains("Every Claude Code account is over 85%") == true)
        #expect(p.note?.contains("resets in 1h") == true)
    }

    @Test func aWindowThatAlreadyResetCountsAsEmpty() {
        let past = Date().addingTimeInterval(-60)
        #expect(AccountPicker.isOverCeiling(account("a", five: 0.99, resets: past)) == false)
    }

    @Test func otherHarnessesAndNoAccounts() {
        #expect(AccountPicker.pick([account("a")], harnessID: "opencode").account == nil)
        #expect(AccountPicker.pick([], harnessID: "claude").note == nil)
    }
}

@Suite struct HarnessUpdateWireTests {
    @Test func helloTokenRoundTripsAndIsOptional() throws {
        let hello = ClientHello(client: .cli, clientVersion: "x", sessionToken: "abc")
        let data = try JoinerWire.encoder.encode(hello)
        #expect(try JoinerWire.decoder.decode(ClientHello.self, from: data).sessionToken == "abc")
        let old = Data(#"{"wireVersion":1,"client":"cli","clientVersion":"x"}"#.utf8)
        #expect(try JoinerWire.decoder.decode(ClientHello.self, from: old).sessionToken == nil)
    }

    @Test func unknownUpdateStateDecodesAsQueued() throws {
        #expect(try JSONDecoder().decode([HarnessUpdateState].self, from: Data(#"["updating","somethingNew"]"#.utf8)) == [.updating, .queued])
    }

    @Test func newCommandsRoundTrip() throws {
        for c in [Command.harnessReleaseNotes(id: "claude"), .setHarnessAutoUpdate(id: "pi", enabled: true)] {
            let line = try JoinerWire.line(CommandEnvelope(command: c))
            _ = try JoinerWire.decoder.decode(CommandEnvelope.self, from: line)
        }
    }
}
