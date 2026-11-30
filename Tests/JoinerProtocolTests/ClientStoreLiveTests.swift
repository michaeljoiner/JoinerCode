import Testing
import Foundation
import Observation
import Synchronization
import JoinerProtocol
import JoinerCore

private struct NullTransport: DaemonTransport {
    func send(_ envelope: CommandEnvelope) async throws {}
    func events() -> AsyncStream<ServerEvent> { AsyncStream { $0.finish() } }
}

/// True when `change` notifies an observer of what `read` touched.
@MainActor
private func notifies(_ read: () -> Void, _ change: () -> Void) -> Bool {
    let fired = Mutex(false)
    withObservationTracking(read) { fired.withLock { $0 = true } }
    change()
    return fired.withLock { $0 }
}

@MainActor
@Suite struct ClientStoreLiveTests {
    private func session(_ id: String = "s1") -> Session {
        Session(id: id, projectID: "p", harnessID: "claude", title: "A", cwd: "/tmp", state: .working)
    }

    @Test func liveFieldChangesSkipListReaders() {
        let store = ClientStore(transport: NullTransport(), liveFieldsPerSession: true)
        var s = session()
        store.apply(.snapshot(FullState(sessions: [s])))
        let live = store.live(s.id)

        s.metrics = SessionMetrics(contextPercent: 40)
        s.activity = "Editing a file"
        s.updatedAt = .now.addingTimeInterval(5)
        s.residentBytes = 300 << 20
        #expect(!notifies({ _ = store.sessions }, { store.apply(.sessionUpserted(s)) }))
        // The array is still current, and the per-session object saw it.
        #expect(store.session(s.id)?.activity == "Editing a file")
        #expect(live.metrics?.contextPercent == 40)
        #expect(live.activity == "Editing a file")

        s.metrics = SessionMetrics(contextPercent: 41)
        #expect(notifies({ _ = live.metrics }, { store.apply(.sessionUpserted(s)) }))

        s.state = .ready
        #expect(notifies({ _ = store.sessions }, { store.apply(.sessionUpserted(s)) }))
    }

    @Test func otherSessionsTicksDontReachThisSession() {
        let store = ClientStore(transport: NullTransport(), liveFieldsPerSession: true)
        var a = session("a"), b = session("b")
        store.apply(.snapshot(FullState(sessions: [a, b])))
        let liveA = store.live(a.id)
        b.activity = "Running tests"
        #expect(!notifies({ _ = liveA.activity; _ = liveA.metrics }, { store.apply(.sessionUpserted(b)) }))
        a.activity = "Reading"
        #expect(notifies({ _ = liveA.activity }, { store.apply(.sessionUpserted(a)) }))
        #expect(store.withLive(a).activity == "Reading")
    }

    @Test func defaultStoreNotifiesListReadersOnEveryChange() {
        let store = ClientStore(transport: NullTransport())
        var s = session()
        store.apply(.snapshot(FullState(sessions: [s])))
        s.activity = "Thinking"
        #expect(notifies({ _ = store.sessions }, { store.apply(.sessionUpserted(s)) }))
        // An identical upsert notifies nobody.
        #expect(!notifies({ _ = store.sessions }, { store.apply(.sessionUpserted(s)) }))
    }

    /// Ten agents, one metrics tick a second each for a minute (as busy Claude sessions send), and a
    /// state change every 30 events: how often a view listing sessions would redraw.
    @Test func listRedrawsUnderTicks() {
        func run(_ split: Bool) -> (list: Int, oneRow: Int) {
            let store = ClientStore(transport: NullTransport(), liveFieldsPerSession: split)
            var all = (0..<10).map { session("s\($0)") }
            store.apply(.snapshot(FullState(sessions: all)))
            let watched = store.live("s3")
            var list = 0, oneRow = 0
            for i in 0..<600 {
                let k = i % 10
                if i % 30 == 29 {
                    all[k].state = all[k].state == .working ? .ready : .working
                } else {
                    all[k].metrics = SessionMetrics(contextPercent: Double(i % 100))
                    all[k].updatedAt = Date(timeIntervalSince1970: Double(i))
                }
                let event = ServerEvent.sessionUpserted(all[k])
                let rowFired = Mutex(false)
                withObservationTracking({ _ = watched.metrics; _ = watched.updatedAt }, onChange: { rowFired.withLock { $0 = true } })
                if notifies({ _ = store.sessions }, { store.apply(event) }) { list += 1 }
                if rowFired.withLock({ $0 }) { oneRow += 1 }
            }
            return (list, oneRow)
        }
        let before = run(false), after = run(true)
        print("ClientStore list redraws for 600 events: \(before.list) before, \(after.list) after; one row's: \(after.oneRow)")
        #expect(before.list == 600)
        #expect(after.list == 20)
        #expect(after.oneRow == 60)   // its own ticks only, not the other 540
    }

    @Test func removedSessionsDropTheirLiveObject() {
        let store = ClientStore(transport: NullTransport(), liveFieldsPerSession: true)
        let s = session()
        store.apply(.snapshot(FullState(sessions: [s])))
        let first = store.live(s.id)
        #expect(store.live(s.id) === first)
        store.apply(.sessionRemoved(id: s.id))
        #expect(store.sessions.isEmpty)
        #expect(store.live(s.id) !== first)
    }

    @Test func snapshotsWithOnlyLiveChangesSkipListReaders() {
        let store = ClientStore(transport: NullTransport(), liveFieldsPerSession: true)
        var s = session()
        store.apply(.snapshot(FullState(sessions: [s])))
        let live = store.live(s.id)
        s.lastMessage = "Done with the parser"
        #expect(!notifies({ _ = store.sessions }, { store.apply(.snapshot(FullState(sessions: [s]))) }))
        #expect(live.lastMessage == "Done with the parser")
    }
}

@Test func visibilityWireIsBackwardCompatible() throws {
    // An old daemon's welcome has no features; a new one lists them.
    let old = try JoinerWire.decoder.decode(ServerEvent.self, from: Data(#"{"welcome":{"wireVersion":1,"daemonVersion":"0.1"}}"#.utf8))
    guard case .welcome(_, _, let none) = old else { Issue.record("not a welcome"); return }
    #expect(none == nil)
    let line = try JoinerWire.line(ServerEvent.welcome(wireVersion: 1, daemonVersion: "x", features: [DaemonFeature.visibility]))
    guard case .welcome(_, _, let some) = try JoinerWire.decoder.decode(ServerEvent.self, from: line.dropLast()) else {
        Issue.record("not a welcome"); return
    }
    #expect(some == [DaemonFeature.visibility])
    // An old client's hello has no `live`.
    let hello = try JoinerWire.decoder.decode(ClientHello.self, from: Data(#"{"wireVersion":1,"client":"ios","clientVersion":"1"}"#.utf8))
    #expect(hello.live == nil)
    let cmd = try JoinerWire.line(CommandEnvelope(command: .setVisibility(visible: false)))
    guard case .setVisibility(let v) = try JoinerWire.decoder.decode(CommandEnvelope.self, from: cmd.dropLast()).command else {
        Issue.record("wrong case"); return
    }
    #expect(v == false)
}
