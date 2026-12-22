import Foundation
import Testing
import JoinerProtocol
@testable import JoinerDaemonKit

/// Waking a big worker after its prompt cache expired: the coordinator hears the cost once.
@Suite(.serialized) struct IdleWakeTests {
    private func metrics(tokens: Int?, idle: TimeInterval, ttl: Int? = 3600, model: String = "Opus 5.6") -> SessionMetrics {
        SessionMetrics(model: model, contextTokens: tokens, lastRequestAt: Date().addingTimeInterval(-idle), cacheTTLSeconds: ttl)
    }

    @Test func onlyExpiredBigContextsCount() throws {
        let now = Date()
        #expect(IdleWake.check(nil, now: now) == nil)
        #expect(IdleWake.check(metrics(tokens: 200_000, idle: 1800), now: now) == nil)   // cache still warm
        #expect(IdleWake.check(metrics(tokens: 40_000, idle: 9000), now: now) == nil)    // small
        #expect(IdleWake.check(metrics(tokens: nil, idle: 9000), now: now) == nil)
        let w = try #require(IdleWake.check(metrics(tokens: 100_000, idle: 9000), now: now))
        #expect(abs(w.cost - 0.80) < 0.001)   // 100k at Opus 5.6's one-hour cache write price, $8 per million
        #expect(w.note(title: "kernel").contains("idle 2 h") && w.note(title: "kernel").contains("$0.80"))
        // Five-minute caches (API keys) expire sooner and cost less to store.
        let short = try #require(IdleWake.check(metrics(tokens: 100_000, idle: 600, ttl: 300), now: now))
        #expect(abs(short.cost - 0.50) < 0.001)
        // No made-up price for a model the table doesn't know.
        #expect(try #require(IdleWake.check(metrics(tokens: 100_000, idle: 9000, model: "GPT-6"), now: now)).note(title: "x").contains("$") == false)
    }

    @Test func theCoordinatorIsToldOnceAndCanSendAnyway() throws {
        let s = try WakeDaemonTests().setUp()
        defer { s.d.stop() }
        let t = CoordinationDaemonTests()
        let big = metrics(tokens: 150_000, idle: 7200)
        let worker = s.a.id
        s.d.queue.sync { s.d.sessions[worker]?.metrics = big; s.d.sessions[worker]?.state = .done }
        let title = try #require(s.d.queue.sync { s.d.sessions[worker]?.title })
        let body = "{\"to\":\"\(title)\",\"body\":\"Please also fix the footer.\"}"
        let first = t.toolText(s.ctl, session: s.coordinator.id, "message_send", body)
        #expect(!first.ok && first.text.contains("Not sent to \(title)") && first.text.contains("150k tokens") && first.text.contains("replaces"), "\(first.text)")
        let again = t.toolText(s.ctl, session: s.coordinator.id, "message_send", body)
        #expect(again.text.contains("Sent to \(title)"), "\(again.text)")
    }

    @Test func urgentMessagesAndTheOwnerAreNeverHeld() throws {
        let s = try WakeDaemonTests().setUp()
        defer { s.d.stop() }
        let t = CoordinationDaemonTests()
        let big = metrics(tokens: 150_000, idle: 7200)
        let worker = s.a.id
        s.d.queue.sync { s.d.sessions[worker]?.metrics = big; s.d.sessions[worker]?.state = .done }
        let title = try #require(s.d.queue.sync { s.d.sessions[worker]?.title })
        let r = t.toolText(s.ctl, session: s.coordinator.id, "message_send", "{\"to\":\"\(title)\",\"body\":\"Stop now.\",\"urgent\":true}")
        #expect(r.text.contains("Sent to \(title)"), "\(r.text)")
        #expect(s.d.queue.sync { s.d.coord.extras.idleWakeTold.isEmpty })
    }
}
