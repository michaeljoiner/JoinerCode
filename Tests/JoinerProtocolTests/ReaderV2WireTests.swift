import Testing
import Foundation
import Observation
import JoinerProtocol
import JoinerCore

private struct IdleTransport: DaemonTransport {
    func send(_ envelope: CommandEnvelope) async throws {}
    func events() -> AsyncStream<ServerEvent> { AsyncStream { $0.finish() } }
}

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JoinerWire.decoder.decode(type, from: Data(json.utf8))
}

@Suite struct ReaderV2WireTests {
    @Test func oldSessionAndAttentionDecodeWithNilV2Fields() throws {
        let s = try decode(Session.self, #"{"id":"s1","projectID":"p","harnessID":"claude","title":"A","cwd":"/x","state":"ready","startedAt":"2026-11-06T21:20:00Z","updatedAt":"2026-11-06T21:20:00Z","tools":[]}"#)
        #expect(s.driverCapabilities == nil && s.cacheHitRate == nil && s.queuedMessages == nil)
        let a = try decode(Attention.self, #"{"id":"a","sessionID":"s1","kind":"permission","title":"t","options":[],"acceptsText":false,"createdAt":"2026-11-06T21:20:00Z","version":1}"#)
        #expect(a.responseCapability == nil && a.planMarkdown == nil && a.responseMode == nil)
    }

    @Test func unknownValuesDoNotThrow() throws {
        #expect(try decode(MessageMode.self, #""later""#) == .queue)
        let q = try decode(QueuedUserMessage.self, #"{"id":"q","text":"hi","mode":"future","queuedAt":"2026-11-06T21:20:00Z"}"#)
        #expect(q.mode == .queue)
        let c = try decode(SessionDriverCapabilities.self, #"{"streaming":true,"steer":true,"teleport":true}"#)
        #expect(c.streaming && c.steer && !c.interrupt && !c.canHandoffToTerminal)
        var a = Attention(sessionID: "s1", kind: .permission, title: "t")
        a.responseCapability = "somethingNew"
        #expect(a.responseMode == .message)
        a.responseCapability = "live"
        #expect(a.responseMode == .live)
        a.responseCapability = "notResumable"
        #expect(a.responseMode == .notResumable)
    }

    @Test func v2FieldsRoundTrip() throws {
        var s = Session(projectID: "p", harnessID: "claude", title: "A", cwd: "/x")
        s.driverCapabilities = SessionDriverCapabilities(streaming: true, interrupt: true, steer: true, canHandoffToTerminal: true)
        s.cacheHitRate = 0.9
        s.queuedMessages = [QueuedUserMessage(id: "q1", text: "x", mode: .steer, queuedAt: Date(timeIntervalSince1970: 1_794_000_000))]
        let back = try JoinerWire.decoder.decode(Session.self, from: JoinerWire.encoder.encode(s))
        #expect(back.driverCapabilities == s.driverCapabilities && back.cacheHitRate == 0.9 && back.queuedMessages == s.queuedMessages)
    }

    @Test func commandsAndEventRoundTrip() throws {
        let commands: [Command] = [
            .interruptSession(id: "s1"),
            .messageWithMode(sessionID: "s1", text: "go", mode: .steer),
            .editQueuedMessage(sessionID: "s1", messageID: "q1", text: nil),
            .handoffSession(id: "s1", toChatMode: true),
            .listCheckpoints(sessionID: "s1"),
            .checkpointDiff(sessionID: "s1", fromRef: "a", toRef: nil),
            .restoreCheckpoint(sessionID: "s1", refName: "a"),
            .startTournament(TournamentRequest(projectID: "p", prompt: "x", slots: [TournamentSlot(harnessID: "claude")])),
        ]
        for c in commands {
            let env = CommandEnvelope(requestID: "r", command: c)
            let back = try JoinerWire.decoder.decode(CommandEnvelope.self, from: JoinerWire.encoder.encode(env))
            #expect(try JoinerWire.encoder.encode(back) == JoinerWire.encoder.encode(env))
        }
        let page = ReadableTurnsPage(available: true, turns: [ReadableTurn(id: "a1", kind: .agent, text: "hi", at: Date(timeIntervalSince1970: 1_794_000_000))], cursor: "a1")
        let ev = ServerEvent.readerDelta(sessionID: "s1", seq: 3, page: page)
        let back = try JoinerWire.decoder.decode(ServerEvent.self, from: JoinerWire.encoder.encode(ev))
        guard case .readerDelta("s1", 3, let p) = back else { Issue.record("not a readerDelta"); return }
        #expect(p == page)
        #expect(DaemonFeature.readerDeltaPush == "readerDeltaPush" && DaemonFeature.chatDriversV2 == "chatDriversV2")
    }

    @MainActor @Test func storeKeepsNewestDeltaWithoutPulling() {
        let store = ClientStore(transport: IdleTransport())
        let s = Session(id: "s1", projectID: "p", harnessID: "claude", title: "A", cwd: "/x")
        store.apply(.snapshot(FullState(sessions: [s])))
        let live = store.live("s1")
        let revision = live.turnsRevision, global = store.turnsRevision["s1"]
        func page(_ id: String) -> ReadableTurnsPage { ReadableTurnsPage(available: true, turns: [ReadableTurn(id: id, kind: .agent, text: id)], cursor: id) }

        store.apply(.readerDelta(sessionID: "s1", seq: 5, page: page("a")))
        #expect(live.readerDelta?.seq == 5 && live.readerDelta?.page.cursor == "a")
        store.apply(.readerDelta(sessionID: "s1", seq: 4, page: page("old")))   // late
        store.apply(.readerDelta(sessionID: "s1", seq: 5, page: page("dup")))
        #expect(live.readerDelta?.page.cursor == "a")
        store.apply(.readerDelta(sessionID: "s1", seq: 6, page: page("b")))
        #expect(live.readerDelta?.seq == 6 && live.readerDelta?.page.cursor == "b")
        // No pull trigger.
        #expect(live.turnsRevision == revision && store.turnsRevision["s1"] == global)
        // Unknown session: ignored. Reconnect: counters start over.
        store.apply(.readerDelta(sessionID: "nope", seq: 1, page: page("z")))
        #expect(store.session("nope") == nil)
        store.apply(.welcome(wireVersion: 1, daemonVersion: "x", features: nil))
        #expect(live.readerDelta == nil)
        store.apply(.readerDelta(sessionID: "s1", seq: 1, page: page("c")))
        #expect(live.readerDelta?.seq == 1)
    }

    @MainActor @Test func cacheHitRateReachesLive() {
        let store = ClientStore(transport: IdleTransport(), liveFieldsPerSession: true)
        var s = Session(id: "s1", projectID: "p", harnessID: "claude", title: "A", cwd: "/x")
        store.apply(.snapshot(FullState(sessions: [s])))
        s.cacheHitRate = 0.75
        store.apply(.sessionUpserted(s))
        #expect(store.live("s1").cacheHitRate == 0.75)
        #expect(store.withLive(s).cacheHitRate == 0.75)
    }

    @MainActor @Test func storeTracksFeaturesAndTournaments() {
        let store = ClientStore(transport: IdleTransport())
        #expect(store.daemonFeatures.isEmpty)
        store.apply(.welcome(wireVersion: 1, daemonVersion: "x", features: [DaemonFeature.chatDriversV2, DaemonFeature.tournamentsV2]))
        #expect(store.daemonFeatures.contains(DaemonFeature.chatDriversV2) && !store.daemonFeatures.contains(DaemonFeature.readerDeltaPush))
        store.apply(.tournamentUpdated(TournamentRunSummary(prompt: "p", ranked: [], runID: "r1", status: "running")))
        store.apply(.tournamentUpdated(TournamentRunSummary(prompt: "p", ranked: [], runID: "r1", status: "done")))
        #expect(store.tournaments.count == 1 && store.tournaments[0].status == "done")
        store.apply(.welcome(wireVersion: 1, daemonVersion: "x", features: nil))
        #expect(store.daemonFeatures.isEmpty)
    }

    @Test func round2Tolerance() throws {
        let c = try decode(SessionDriverCapabilities.self, #"{"streaming":true}"#)
        #expect(c.permissionModes == nil)
        let r = try decode(TournamentRunSummary.self, #"{"prompt":"p","ranked":[],"judgeInvokedCount":0,"cleanedWorktrees":[]}"#)
        #expect(r.runID == nil && r.status == nil && r.projectID == nil)
        let t = try decode(TelemetryReport.self, #"{"rows":[{"key":"s1","kind":"session"}]}"#)
        #expect(t.rows[0].cacheHitPercent == nil && t.since == nil)
    }
}
