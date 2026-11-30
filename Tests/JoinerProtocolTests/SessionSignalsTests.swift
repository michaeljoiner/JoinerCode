import Testing
import Foundation
@testable import JoinerProtocol
@testable import JoinerCore

/// The additive wire types from the harness's hooks: old shapes still decode, new ones round-trip,
/// and the client store keeps what it is sent.
@Suite struct SessionSignalsTests {
    func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JoinerWire.decoder.decode(T.self, from: JoinerWire.encoder.encode(value))
    }

    @Test func anAttentionFromAnOlderDaemonHasNoRequest() throws {
        let old = #"{"id":"a","sessionID":"s","kind":"permission","title":"Allow Bash?","options":[{"id":"yes","label":"Yes","keystrokes":"1","isPrimary":true}],"acceptsText":false,"createdAt":"2026-11-01T10:00:00Z","version":1}"#
        let a = try JoinerWire.decoder.decode(Attention.self, from: Data(old.utf8))
        #expect(a.request == nil && a.title == "Allow Bash?")
        // And a card with one is still an attention to a client that ignores the field.
        var card = a
        card.request = AttentionRequest(tool: "Bash", command: "npm test", agentID: "ag1", promptID: "p1")
        let json = String(decoding: try JoinerWire.encoder.encode(card), as: UTF8.self)
        #expect(json.contains(#""request":{"agentID":"ag1","command":"npm test","promptID":"p1","tool":"Bash"}"#))
        #expect(try roundTrip(card) == card)
    }

    @Test func theNewEventsRoundTrip() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let delivery = MessageDelivery(id: "d1", sessionID: "s", state: .delivered, text: "hi", sentAt: at, promptID: "p1")
        let events: [ServerEvent] = [
            .messageDelivery(delivery),
            .turnMarker(TurnMarker(sessionID: "s", kind: .end, at: at, promptID: "p1", failed: true)),
            .agentNotification(AgentNotification(sessionID: "s", title: "Claude Code", body: "Done", at: at)),
        ]
        for e in events {
            let line = try JoinerWire.line(e)
            switch (e, try JoinerWire.decoder.decode(ServerEvent.self, from: line)) {
            case (.messageDelivery(let a), .messageDelivery(let b)): #expect(a == b)
            case (.turnMarker(let a), .turnMarker(let b)): #expect(a == b)
            case (.agentNotification(let a), .agentNotification(let b)): #expect(a == b)
            default: Issue.record("decoded as another event")
            }
        }
        #expect(String(decoding: try JoinerWire.encoder.encode(events[0]), as: UTF8.self).hasPrefix(#"{"messageDelivery":{"_0":{"id":"d1""#))
    }

    @Test func aDeliveryStateThisBuildDoesNotKnowIsStillSending() throws {
        let json = #"{"id":"d","sessionID":"s","state":"heldForLimit","text":"hi","sentAt":"2026-11-01T10:00:00Z","updatedAt":"2026-11-01T10:00:00Z"}"#
        #expect(try JoinerWire.decoder.decode(MessageDelivery.self, from: Data(json.utf8)).state == .sending)
    }

    @Test func aSnapshotWithoutDeliveriesStillDecodes() throws {
        let old = String(decoding: try JoinerWire.encoder.encode(FullState()), as: UTF8.self)
        #expect(!old.contains("deliveries"))
        #expect(try JoinerWire.decoder.decode(FullState.self, from: Data(old.utf8)).deliveries == nil)
        let full = FullState(deliveries: [MessageDelivery(id: "d", sessionID: "s", text: "hi")])
        #expect(try roundTrip(full).deliveries?.first?.id == "d")
    }

    @Test func theReplyTellsWhetherTheMessageIsFollowed() {
        #expect(ReadableFeedMerge.deliveryID(reply: #"{"delivery":"typed","deliveryID":"abc"}"#) == "abc")
        #expect(ReadableFeedMerge.deliveryID(reply: #"{"delivery":"queued"}"#) == nil)
        #expect(ReadableFeedMerge.deliveryID(reply: nil) == nil)
        // Clients that only look for the old field read the reply as before.
        #expect(ReadableFeedMerge.sendResult(reply: #"{"delivery":"queued","deliveryID":"abc"}"#) == .queued)
        #expect(ReadableFeedMerge.sendResult(reply: #"{"delivery":"typed","deliveryID":"abc"}"#) == .sent)
    }

    @MainActor private final class NoTransport: DaemonTransport {
        func send(_ envelope: CommandEnvelope) async throws {}
        nonisolated func events() -> AsyncStream<ServerEvent> { AsyncStream { $0.finish() } }
    }

    @MainActor @Test func theStoreKeepsDeliveriesTurnMarkersAndPassesNotificationsOn() {
        let store = ClientStore(transport: NoTransport())
        let s = Session(id: "s", projectID: "p", harnessID: "claude", title: "A", cwd: "/")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        store.apply(.snapshot(FullState(sessions: [s], deliveries: [MessageDelivery(id: "old", sessionID: "s", text: "earlier", sentAt: at)])))
        #expect(store.deliveries["old"]?.state == .sending)

        var d = MessageDelivery(id: "d1", sessionID: "s", text: "hi", sentAt: at)
        store.apply(.messageDelivery(d))
        d.state = .delivered; d.promptID = "p1"
        store.apply(.messageDelivery(d))
        #expect(store.deliveries["d1"]?.state == .delivered && store.deliveries["d1"]?.promptID == "p1")

        store.apply(.turnMarker(TurnMarker(sessionID: "s", kind: .start, at: at, promptID: "p1")))
        store.apply(.turnMarker(TurnMarker(sessionID: "s", kind: .end, at: at, promptID: "p1")))
        store.apply(.turnMarker(TurnMarker(sessionID: "gone", kind: .start, at: at)))
        #expect(store.live("s").turnMarkers.map(\.kind) == [.start, .end])
        #expect(store.live("gone").turnMarkers.isEmpty)

        var notes: [AgentNotification] = []
        store.onAgentNotification = { notes.append($0) }
        store.apply(.agentNotification(AgentNotification(sessionID: "s", title: "Claude Code", body: "Needs you", at: at)))
        #expect(notes.map(\.body) == ["Needs you"])

        // Settled deliveries are bounded; one still sending is never dropped for room.
        for i in 0..<(ClientStore.settledDeliveryCap + 20) {
            store.apply(.messageDelivery(MessageDelivery(id: "x\(i)", sessionID: "s", state: .delivered, text: "m",
                                                         sentAt: at, updatedAt: at.addingTimeInterval(Double(i + 1)))))
        }
        #expect(store.deliveries.values.filter { $0.state != .sending }.count == ClientStore.settledDeliveryCap)
        #expect(store.deliveries["old"] != nil && store.deliveries["x0"] == nil)

        for i in 0..<(SessionLive.turnMarkerCap + 5) { store.apply(.turnMarker(TurnMarker(sessionID: "s", kind: .start, at: at, promptID: "t\(i)"))) }
        #expect(store.live("s").turnMarkers.count == SessionLive.turnMarkerCap)

        store.apply(.sessionRemoved(id: "s"))
        #expect(store.deliveries.isEmpty)
    }
}
