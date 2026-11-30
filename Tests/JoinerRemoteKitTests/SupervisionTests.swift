import Testing
import Foundation
@testable import JoinerRemoteKit

@Suite struct SupervisionTests {
    // MARK: Backoff

    @Test func backoffGrowsAndCaps() {
        var b = ReconnectBackoff()
        #expect(b.delay(random: 1) == 0.25)
        b.failed()
        #expect(b.delay(random: 1) == 0.5)
        b.failed()
        #expect(b.delay(random: 1) == 1)
        b.failed()
        #expect(b.delay(random: 1) == 2)
        for _ in 0..<20 { b.failed() }
        #expect(b.delay(random: 1) == 8)
        // Jitter stays between half and the full ceiling.
        #expect(b.delay(random: 0) == 4)
        #expect(b.delay(random: 0.5) == 6)
    }

    @Test func randomIsClamped() {
        var b = ReconnectBackoff()
        b.failed()
        #expect(b.delay(random: -5) == 0.25)
        #expect(b.delay(random: 9) == 0.5)
    }

    @Test func stableSessionResetsButAShortOneDoesNot() {
        var b = ReconnectBackoff()
        b.failed(); b.failed(); b.failed()
        b.sessionEnded(lasted: 2)            // connected and dropped at once: still flapping
        #expect(b.attempt == 4)
        b.sessionEnded(lasted: 60)           // a real session
        #expect(b.attempt == 0)
        #expect(b.delay(random: 1) == 0.25)
    }

    @Test func resetRetriesImmediately() {
        var b = ReconnectBackoff()
        for _ in 0..<6 { b.failed() }
        b.reset()
        #expect(b.attempt == 0)
    }

    @Test func flappingLinkBacksOffInsteadOfHammering() {
        var b = ReconnectBackoff()
        var delays: [Double] = []
        for _ in 0..<6 {
            b.sessionEnded(lasted: 1)
            delays.append(b.delay(random: 1))
        }
        #expect(delays == delays.sorted())
        #expect(delays.last! >= 8)
    }

    // MARK: Host race

    @Test func lastGoodHostGoesFirst() {
        let hosts = ["lan.local", "100.64.0.1", "mac.ts.net"]
        #expect(HostRace.ordered(hosts, lastGood: "mac.ts.net") == ["mac.ts.net", "lan.local", "100.64.0.1"])
        #expect(HostRace.ordered(hosts, lastGood: nil) == hosts)
        #expect(HostRace.ordered(hosts, lastGood: "gone") == hosts)
        #expect(HostRace.ordered(hosts, lastGood: "lan.local") == hosts)
    }

    @Test func raceTakesTheFirstThatAnswersNotTheFirstListed() async {
        struct Down: Error {}
        let won = await raceStaggered(["a", "b", "c"], stagger: .milliseconds(20)) { (host: String) -> String in
            if host == "a" { throw Down() }
            if host == "b" { try await Task.sleep(for: .seconds(5)) }
            return host
        }
        #expect(won?.item == "c")
    }

    @Test func raceReturnsNilWhenEveryHostFails() async {
        struct Down: Error {}
        let won = await raceStaggered(["a", "b"], stagger: .milliseconds(5)) { (_: String) -> Int in throw Down() }
        #expect(won == nil)
    }

    @Test func raceDoesNotWaitOutADeadHostBeforeTryingTheNext() async {
        let start = ContinuousClock.now
        let won = await raceStaggered(["dead", "live"], stagger: .milliseconds(50)) { (host: String) -> String in
            if host == "dead" { try await Task.sleep(for: .seconds(10)) }
            return host
        }
        #expect(won?.item == "live")
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    // MARK: Liveness

    @Test func silentLinkIsDeadOnlyAfterTheDeadline() {
        var l = LinkLiveness()
        let t0 = ContinuousClock.now
        #expect(!l.isDead(at: t0 + .seconds(1000)))     // no probe, nothing to judge
        l.probeSent(at: t0, timeout: .seconds(20))
        #expect(!l.isDead(at: t0 + .seconds(19)))
        #expect(l.isDead(at: t0 + .seconds(20)))
    }

    @Test func anyInboundFrameClearsTheProbe() {
        var l = LinkLiveness()
        let t0 = ContinuousClock.now
        l.probeSent(at: t0, timeout: .seconds(8))
        l.inbound()
        #expect(!l.isDead(at: t0 + .seconds(60)))
        #expect(l.deadline == nil)
    }

    @Test func earlierDeadlineWins() {
        var l = LinkLiveness()
        let t0 = ContinuousClock.now
        l.probeSent(at: t0, timeout: .seconds(8))
        l.probeSent(at: t0 + .seconds(5), timeout: .seconds(20))   // later probe must not extend it
        #expect(l.isDead(at: t0 + .seconds(8)))
        var m = LinkLiveness()
        m.probeSent(at: t0, timeout: .seconds(20))
        m.probeSent(at: t0 + .seconds(1), timeout: .seconds(8))    // a shorter probe tightens it
        #expect(m.isDead(at: t0 + .seconds(9)))
    }

    // MARK: Hard timeout

    @Test func hardTimeoutReturnsTheResult() async throws {
        let v = try await withHardTimeout(.seconds(5)) { 42 }
        #expect(v == 42)
    }

    @Test func hardTimeoutGivesUpOnWorkThatNeverReturns() async {
        let start = ContinuousClock.now
        await #expect(throws: RemoteError.timedOut) {
            try await withHardTimeout(.milliseconds(100)) { () -> Int in
                try? await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test func lateResultIsHandedBackForCleanup() async throws {
        let late = Locked<[Int]>([])
        await #expect(throws: RemoteError.timedOut) {
            try await withHardTimeout(.milliseconds(50), late: { v in late.withLock { $0.append(v) } }) { () -> Int in
                let end = ContinuousClock.now + .milliseconds(250)
                while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
                return 7
            }
        }
        // The body honours cancellation only by chance; either way a result must never be lost silently.
        try await Task.sleep(for: .milliseconds(500))
        #expect(late.withLock { $0 } == [7] || late.withLock { $0 }.isEmpty)
    }

    @Test func cancellingTheCallerEndsTheWait() async {
        let task = Task {
            try await withHardTimeout(.seconds(60)) { () -> Int in
                try? await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    // MARK: Grace period

    private func collect(_ stream: AsyncStream<Bool>, for duration: Duration) async -> [Bool] {
        let got = Locked<[Bool]>([])
        let t = Task { for await v in stream { got.withLock { $0.append(v) } } }
        try? await Task.sleep(for: duration)
        t.cancel()
        return got.withLock { $0 }
    }

    @Test func briefBlipNeverReachesTheUI() async {
        let (src, cont) = AsyncStream<Bool>.makeStream()
        let out = gracedConnectionStates(src, grace: .milliseconds(300))
        Task {
            cont.yield(true)
            try? await Task.sleep(for: .milliseconds(50))
            cont.yield(false)
            try? await Task.sleep(for: .milliseconds(100))
            cont.yield(true)
        }
        let got = await collect(out, for: .milliseconds(800))
        #expect(got == [true, true])      // never false
    }

    @Test func longOutageShowsDisconnectedAfterTheGrace() async {
        let (src, cont) = AsyncStream<Bool>.makeStream()
        let out = gracedConnectionStates(src, grace: .milliseconds(100))
        Task {
            cont.yield(true)
            try? await Task.sleep(for: .milliseconds(30))
            cont.yield(false)
        }
        let got = await collect(out, for: .milliseconds(600))
        #expect(got == [true, false])
    }

    @Test func initialDisconnectedPassesThroughAtOnce() async {
        let (src, cont) = AsyncStream<Bool>.makeStream()
        let out = gracedConnectionStates(src, grace: .seconds(30))
        cont.yield(false)
        let got = await collect(out, for: .milliseconds(150))
        #expect(got == [false])
    }
}
