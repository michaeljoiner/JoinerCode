import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// When a digest may wake the Coordinator (pure rules, injected clock).
@Suite struct CoordinatorWakeTests {
    let t0 = Date(timeIntervalSince1970: 10_000)

    @Test func aFinishedTurnAloneIsHeld() {
        var d = DigestCoalescer()
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, "Pushed the fix.")), now: t0)
        #expect(d.quietUntil(now: t0.addingTimeInterval(60)) == t0.addingTimeInterval(DigestCoalescer.quietHold))
        #expect(DigestCoalescer.quietHold == 25 * 60)
    }

    @Test func aHeldFinishedTurnGoesWithTheNextRealDigest() {
        var d = DigestCoalescer()
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, nil)), now: t0)
        _ = d.add(DigestEvent(key: "task:1", title: "B", kind: .taskCompleted("Fix login")), now: t0.addingTimeInterval(300))
        #expect(d.quietUntil(now: t0.addingTimeInterval(301)) == nil)
        let text = d.drain() ?? ""
        #expect(text.contains("- A finished its turn"))
        #expect(text.contains("completed task \"Fix login\""))
        #expect(text.contains("peers_list"))
    }

    @Test func everyWorkerIdleForcesAWake() {
        var d = DigestCoalescer()
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, nil)), now: t0)
        #expect(d.quietUntil(now: t0.addingTimeInterval(60), allWorkersIdle: false) != nil)
        #expect(d.quietUntil(now: t0.addingTimeInterval(60), allWorkersIdle: true) == nil)
    }

    @Test func theCapForcesAWake() {
        var d = DigestCoalescer()
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, nil)), now: t0)
        _ = d.add(DigestEvent(key: "state:b", title: "B", kind: .state(.done, nil)), now: t0.addingTimeInterval(600))
        // The cap counts from the oldest held line.
        #expect(d.quietUntil(now: t0.addingTimeInterval(DigestCoalescer.quietHold - 1)) != nil)
        #expect(d.quietUntil(now: t0.addingTimeInterval(DigestCoalescer.quietHold + 1)) == nil)
    }

    @Test func aTurnThatEndsOnAQuestionWakes() {
        let asks = DigestEvent(key: "state:a", title: "A", kind: .state(.done, "Tests pass.\nShould I also bump the version?"))
        let tells = DigestEvent(key: "state:a", title: "A", kind: .state(.done, "Fixed the `isReady?` check."))
        #expect(DigestCoalescer.isActionable(asks))
        #expect(!DigestCoalescer.isActionable(tells))
    }
}

/// Usage limit rules per account (pure, injected clock).
@Suite struct UsageLimitTrackerTests {
    let t0 = Date(timeIntervalSince1970: 50_000)

    @Test func anUnknownResetBacksOff() {
        var t = UsageLimitTracker()
        var now = t0
        var waits: [TimeInterval] = []
        for _ in 0..<7 {
            let l = t.hit("account:a", windows: [], now: now)
            #expect(l.resetsAt == nil)
            let retry = l.retryAt ?? now
            waits.append(retry.timeIntervalSince(now))
            // A second session reporting the same limit doesn't move the retry.
            let again = t.hit("account:a", windows: [], now: now.addingTimeInterval(5))
            #expect(again.retryAt == l.retryAt)
            t.release("account:a")
            now = retry.addingTimeInterval(10)
        }
        #expect(waits == [5, 10, 20, 40, 60, 60, 60].map { $0 * 60.0 })
        // A finished turn starts the backoff over.
        _ = t.hit("account:a", windows: [], now: now)
        let lifted = t.turnFinished("account:a", now: now.addingTimeInterval(UsageLimitTracker.successGrace + 1))
        #expect(lifted)
        let fresh = t.hit("account:a", windows: [], now: now.addingTimeInterval(600))
        #expect(fresh.retryAt == now.addingTimeInterval(900))
    }

    @Test func aStopTakesItsResetFromANearlyFullWindow() {
        var t = UsageLimitTracker()
        let reset = t0.addingTimeInterval(3 * 3600)
        let windows = [UsageSnapshot(windowLabel: "5h", fraction: 0.97, resetsAt: reset),
                       UsageSnapshot(windowLabel: "weekly", fraction: 0.4, resetsAt: t0.addingTimeInterval(4 * 86400))]
        let l = t.hit("account:a", windows: windows, now: t0)
        #expect(l.resetsAt == reset && l.retryAt == nil)
        #expect(UsageLimitTracker.releaseAt(l, margin: 30) == reset.addingTimeInterval(30))
    }

    @Test func aFullWindowHoldsBeforeAnyStopAndAFinishedTurnOverrulesIt() {
        var t = UsageLimitTracker()
        let reset = t0.addingTimeInterval(3600)
        let full = [UsageSnapshot(windowLabel: "5h", fraction: 1, resetsAt: reset)]
        let partial = t.windows("account:a", [UsageSnapshot(windowLabel: "5h", fraction: 0.8, resetsAt: reset)], now: t0)
        #expect(!partial)
        let held = t.windows("account:a", full, now: t0)
        #expect(held)
        #expect(t.limit("account:a")?.resetsAt == reset)
        let same = t.windows("account:a", full, now: t0.addingTimeInterval(10))
        #expect(!same)
        // The account still answers (extra usage): the same full window doesn't hold it again.
        let lifted = t.turnFinished("account:a", now: t0.addingTimeInterval(300))
        #expect(lifted)
        let again = t.windows("account:a", full, now: t0.addingTimeInterval(310))
        #expect(!again)
        #expect(t.limit("account:a") == nil)
    }

    @Test func aTurnEndingRightAfterTheHitDoesNotLiftIt() {
        var t = UsageLimitTracker()
        _ = t.hit("account:a", windows: [], now: t0)
        let lifted = t.turnFinished("account:a", now: t0.addingTimeInterval(30))
        #expect(!lifted)
        #expect(t.limit("account:a") != nil)
    }

    @Test func accountsAreSeparate() {
        var t = UsageLimitTracker()
        _ = t.hit("account:a", windows: [], now: t0)
        #expect(t.limit("account:a") != nil)
        #expect(t.limit("account:b") == nil)
    }

    @Test func sessionsWithoutTheFieldStillDecode() throws {
        // A session as an older daemon or state.json wrote it: no usageLimit.
        let old = Session(projectID: "p", harnessID: "claude", title: "kernel", cwd: "/tmp")
        var obj = try #require(JSONSerialization.jsonObject(with: JoinerWire.encoder.encode(old)) as? [String: Any])
        obj["usageLimit"] = nil
        let back = try JoinerWire.decoder.decode(Session.self, from: JSONSerialization.data(withJSONObject: obj))
        #expect(back.usageLimit == nil && back.title == "kernel")
        var limited = old
        limited.usageLimit = UsageLimitHold(since: t0, resetsAt: t0.addingTimeInterval(60))
        let round = try JoinerWire.decoder.decode(Session.self, from: JoinerWire.encoder.encode(limited))
        #expect(round.usageLimit?.until == t0.addingTimeInterval(60))
    }
}

/// Holding and releasing messages for a limited account, through a running daemon.
@Suite struct UsageLimitDaemonTests {
    struct Setup {
        let d: Daemon
        let ctl: TestClient
        let project: Project
        let coordinator: Session
        let a: Session
        let b: Session
    }

    func setUp() throws -> Setup {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        let root = FileManager.default.temporaryDirectory.appending(path: "limit\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "Limit", kind: .other, rootPath: root.path)
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let t = CoordinationDaemonTests()
        let coordinator = try #require(t.newSession(ctl, project: project, title: "Coordinator", role: .coordinator, harness: "claude"))
        let a = try #require(t.newSession(ctl, project: project, title: "kernel"))
        let b = try #require(t.newSession(ctl, project: project, title: "media"))
        // kernel runs on account A, media and the coordinator on account B.
        d.queue.sync {
            d.sessions[a.id]?.accountID = "acct-a"
            d.sessions[b.id]?.accountID = "acct-b"
            d.sessions[coordinator.id]?.accountID = "acct-b"
            d.coord.extras.limitResetMargin = 0
            d.coord.extras.limitReleaseSpacing = 0.05
        }
        return Setup(d: d, ctl: ctl, project: project, coordinator: coordinator, a: a, b: b)
    }

    func inbox(_ d: Daemon, _ sid: SessionID) -> [String] { d.queue.sync { d.coord.inbox[sid]?.map(\.text) ?? [] } }

    @Test func theOwnersMessageGoesThroughDuringALimit() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d
        d.queue.sync { if let k = d.sessions[s.a.id] { d.noteUsageLimitHit(k) } }
        let peer = d.queue.sync { d.deliverMessage("from media", to: s.a.id, fromPeer: s.b.id) }
        guard case .heldForLimit(let until) = peer else { Issue.record("not held: \(peer)"); return }
        #expect(until != nil)
        let owner = d.queue.sync { d.deliverMessage("from the owner", to: s.a.id, fromPeer: nil, fromOwner: true) }
        if case .heldForLimit = owner { Issue.record("the owner's message was held") }
        // A plain terminal can't take messages, so what went through waits in the inbox.
        #expect(inbox(d, s.a.id) == ["from the owner"])
        // The sender learns it is held, not lost.
        let r = CoordinationDaemonTests().toolText(s.ctl, session: s.b.id, "message_send", #"{"to":"kernel","body":"ping"}"#)
        #expect(r.ok && r.text.contains("usage limit") && r.text.contains("not lost"))
        // The row shows it.
        let shown = d.queue.sync { d.sessions[s.a.id]?.usageLimit }
        #expect(shown?.retryAt != nil)
    }

    @Test func heldMessagesGoOutOnceAfterTheResetInOrder() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d
        let reset = Date().addingTimeInterval(0.8)
        d.queue.sync {
            d.accounts["acct-a"] = Account(id: "acct-a", harnessID: "claude", label: "A",
                                           usage: UsageSnapshot(windowLabel: "5h", fraction: 1, resetsAt: reset))
            if let k = d.sessions[s.a.id] { d.noteUsageWindows(k) }
        }
        #expect(d.queue.sync { d.sessions[s.a.id].flatMap(d.usageLimitHold)?.resetsAt } == reset)
        for text in ["first", "second", "third"] {
            let o = d.queue.sync { d.deliverMessage(text, to: s.a.id, fromPeer: s.b.id) }
            #expect(o == .heldForLimit(reset))
        }
        #expect(inbox(d, s.a.id).isEmpty)
        Thread.sleep(forTimeInterval: 1.6)
        let got = inbox(d, s.a.id)
        #expect(got.count == 1)
        let text = got.first ?? ""
        let i1 = text.range(of: "first"), i2 = text.range(of: "second"), i3 = text.range(of: "third")
        #expect(i1 != nil && i2 != nil && i3 != nil)
        if let i1, let i2, let i3 { #expect(i1.lowerBound < i2.lowerBound && i2.lowerBound < i3.lowerBound) }
        #expect(d.queue.sync { d.coord.extras.limitHeld[s.a.id] == nil && d.coord.extras.limits.isEmpty })
        #expect(d.queue.sync { d.sessions[s.a.id]?.usageLimit } == nil)
        // Nothing more arrives later.
        Thread.sleep(forTimeInterval: 0.3)
        #expect(inbox(d, s.a.id).count == 1)
    }

    @Test func aLimitOnOneAccountDoesNotHoldAnother() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d
        d.queue.sync { if let k = d.sessions[s.a.id] { d.noteUsageLimitHit(k) } }
        let toB = d.queue.sync { d.deliverMessage("hello media", to: s.b.id, fromPeer: s.a.id) }
        if case .heldForLimit = toB { Issue.record("account B was held") }
        #expect(inbox(d, s.b.id) == ["hello media"])
        let toA = d.queue.sync { d.deliverMessage("hello kernel", to: s.a.id, fromPeer: s.b.id) }
        #expect(toA.isSuccess)
        if case .heldForLimit = toA {} else { Issue.record("account A was not held") }
        d.queue.sync {}
        #expect(d.queue.sync { d.sessions[s.b.id]?.usageLimit } == nil)
        #expect(d.queue.sync { d.sessions[s.a.id]?.usageLimit } != nil)
    }

    @Test func aRateLimitedStateHoldsItsAccountAndAFinishedTurnLiftsIt() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d
        d.queue.sync {
            if var k = d.sessions[s.a.id] { k.state = .rateLimited; d.commit(k) }
        }
        #expect(d.queue.sync { d.sessions[s.a.id].flatMap(d.usageLimitHold) } != nil)
        _ = d.queue.sync { d.deliverMessage("wait for it", to: s.a.id, fromPeer: s.b.id) }
        #expect(inbox(d, s.a.id).isEmpty)
        // Pretend the hit was long ago, then the agent finishes a turn: the limit lifted.
        d.queue.sync {
            _ = d.coord.extras.limits.release("account:acct-a")
            _ = d.coord.extras.limits.hit("account:acct-a", windows: [], now: Date().addingTimeInterval(-600))
            if var k = d.sessions[s.a.id] { k.state = .done; d.commit(k) }
        }
        #expect(d.queue.sync { d.sessions[s.a.id].flatMap(d.usageLimitHold) } == nil)
        #expect(inbox(d, s.a.id) == ["wait for it"])
    }

    @Test func allWorkersIdleIsJudgedFromLiveWorkers() throws {
        let s = try setUp()
        defer { s.d.stop() }
        let d = s.d
        d.queue.sync {
            if var k = d.sessions[s.a.id] { k.state = .working; d.commit(k) }
            if var k = d.sessions[s.b.id] { k.state = .done; d.commit(k) }
        }
        #expect(!d.queue.sync { d.allWorkersIdle(s.project.id) })
        d.queue.sync { if var k = d.sessions[s.a.id] { k.state = .done; d.commit(k) } }
        #expect(d.queue.sync { d.allWorkersIdle(s.project.id) })
    }
}
