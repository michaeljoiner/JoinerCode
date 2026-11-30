import Foundation
import Testing
import JoinerProtocol
@testable import JoinerCore

/// Following a sent message (`ReadableFeedMerge.follow`), with fixtures shaped like the 2026-11-15
/// incident: "u turn the ios tool group on", typed by the daemon at 06:11:11, in the transcript at
/// 06:11:11.429Z, answered 28 s later, yet shown as "Didn't reach the agent".
@MainActor
@Suite struct ReadableDeliveryTests {
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static func at(_ s: String) -> Date { iso.date(from: s) ?? .distantPast }

    let sentAt = at("2026-11-15T06:11:11.050Z")
    let text = "u turn the ios tool group on"
    var held: [ReadableTurn] {
        [ReadableTurn(id: "3a887623-d92b-4dd8-9417-4fac0c6a3c60", kind: .agent, text: "If you turn the ios tool group on…",
                      at: Self.at("2026-11-15T05:58:56.196Z")),
         ReadableTurn(id: "f3fb853b-8e7d-427e-aea7-a6b9304152a3", kind: .event, text: "Worked for 5s",
                      at: Self.at("2026-11-15T05:58:56.248Z"), event: ReadableEvent(style: .duration))]
    }
    var userTurn: ReadableTurn {
        ReadableTurn(id: "327d1acc-868e-4505-8ece-bdbad38eb705", kind: .owner, text: text, at: Self.at("2026-11-15T06:11:11.429Z"))
    }

    /// The incident: the daemon said "typed", no `.turnsChanged` came (its watch lease had lapsed),
    /// and the old follow-up only waited, so it called the message lost. Fetching finds it.
    @Test func typedMessageNoPushIsFoundByFetching() async {
        var fetches = 0
        let all = held + [userTurn]
        let arrival = await ReadableFeedMerge.follow(text, since: sentAt, result: .sent,
                                                     stillPending: { true }, working: { false },
                                                     refresh: { fetches += 1; return all }, sleep: { _ in })
        #expect(arrival == .arrived)
        #expect(fetches == 1)
    }

    /// Whatever the send call said, a matching user turn after the send counts as delivered.
    @Test func arrivalWinsOverEveryResult() async {
        for result: ReadableFeedMerge.SendResult in [.sent, .queued, .uncertain, .refused("no such session")] {
            let arrival = await ReadableFeedMerge.follow(text, since: sentAt, result: result, stillPending: { true },
                                                         working: { false }, refresh: { held + [userTurn] }, sleep: { _ in })
            #expect(arrival == .arrived, "\(result)")
        }
    }

    /// Without a positive refusal, a message not seen ends quietly unconfirmed, never "Didn't reach".
    @Test func onlyARefusalEndsInDidntReach() async {
        let quiet = await ReadableFeedMerge.follow(text, since: sentAt, result: .sent, stillPending: { true },
                                                   working: { false }, refresh: { held }, sleep: { _ in })
        #expect(quiet == .unconfirmed)
        let unsure = await ReadableFeedMerge.follow(text, since: sentAt, result: .uncertain, stillPending: { true },
                                                    working: { false }, refresh: { held }, sleep: { _ in })
        #expect(unsure == .unconfirmed)
        let no = await ReadableFeedMerge.follow(text, since: sentAt, result: .refused("no such session"), stillPending: { true },
                                                working: { false }, refresh: { held }, sleep: { _ in })
        #expect(no == .refused("no such session"))
    }

    /// The same text sent earlier doesn't count as this one arriving.
    @Test func anOlderCopyIsNotThisMessage() async {
        let old = ReadableTurn(id: "old", kind: .owner, text: text, at: Self.at("2026-11-15T05:40:00Z"))
        let arrival = await ReadableFeedMerge.follow(text, since: sentAt, result: .sent, stillPending: { true },
                                                     working: { false }, refresh: { [old] + held }, sleep: { _ in })
        #expect(arrival == .unconfirmed)
    }

    /// A page that already cleared the bubble ends the follow-up without another fetch.
    @Test func aClearedBubbleStopsFollowing() async {
        var fetches = 0
        let arrival = await ReadableFeedMerge.follow(text, since: sentAt, result: .sent, stillPending: { false },
                                                     working: { true }, refresh: { fetches += 1; return [] }, sleep: { _ in })
        #expect(arrival == .arrived)
        #expect(fetches == 0)
    }

    /// While the agent works the wait goes on without fetching (pushes flow again after the first fetch).
    @Test func waitsForAWorkingAgentWithoutPolling() async {
        var fetches = 0, sleeps = 0
        let arrival = await ReadableFeedMerge.follow(text, since: sentAt, result: .sent, stillPending: { true },
                                                     working: { sleeps < 6 }, refresh: { fetches += 1; return held },
                                                     sleep: { _ in sleeps += 1 })
        #expect(arrival == .unconfirmed)
        #expect(fetches == 3)
    }

    @Test func sendResults() {
        #expect(ReadableFeedMerge.sendResult(reply: #"{"delivery":"typed"}"#) == .sent)
        #expect(ReadableFeedMerge.sendResult(reply: #"{"delivery":"queued"}"#) == .queued)
        #expect(ReadableFeedMerge.sendResult(reply: nil) == .sent)
        #expect(ReadableFeedMerge.sendResult(error: ClientStore.RequestError(message: "The daemon did not answer in time.")) == .uncertain)
        #expect(ReadableFeedMerge.sendResult(error: ClientStore.RequestError(message: "no such session")) == .refused("no such session"))
    }
}
