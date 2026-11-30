import Testing
import Foundation
import JoinerProtocol
import JoinerSystem
import JoinerAppDev
@testable import JoinerIntegration

/// Messages the router sends to sessions, by session.
final class SentMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [(SessionID, String)] = []
    func add(_ s: SessionID, _ t: String) { lock.lock(); _all.append((s, t)); lock.unlock() }
    func to(_ s: SessionID) -> [String] { lock.lock(); defer { lock.unlock() }; return _all.filter { $0.0 == s }.map(\.1) }
}

/// heavy_job_begin returns well under Claude Code's 120 s backgrounding, and a queued agent is messaged the
/// jobId when the slot is granted.
@Suite struct SlotMessageRouterTests {
    func make(slice: Duration = .milliseconds(100)) async throws -> (JoinerToolRouter, AdmissionController, SentMessages) {
        let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
        let sent = SentMessages()
        let router = JoinerToolRouter(admission: admission, runner: ToolsFakeRunner { _ in CommandResult(out: "") },
                                      credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                                      heavyWaitTimeout: .seconds(5), waitSlice: slice,
                                      messages: { sent.add($0, $1) })
        try await Task.sleep(for: .milliseconds(20))   // the notice handler is installed
        return (router, admission, sent)
    }

    func jobID(_ s: String) -> String? {
        s.split(separator: "\n").first { $0.hasPrefix("jobId: ") }.map { String($0.dropFirst("jobId: ".count)) }
    }

    @Test func defaultWaitIsUnderTheBackgroundingLimit() {
        let router = JoinerToolRouter(admission: AdmissionController(monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector()),
                                      runner: ToolsFakeRunner { _ in CommandResult(out: "") }, credentials: ToolsFakeCreds(creds: nil),
                                      http: ToolsFakeHTTP())
        #expect(router.waitSlice <= .seconds(90))
    }

    @Test func queuedBeginIsMessagedOnceAndEndReleases() async throws {
        let (router, admission, sent) = try await make()
        let first = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"a"}"#)
        let held = try #require(jobID(text(first)))
        #expect(sent.to("s1").isEmpty)   // quick grant: no message
        let q = await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"gradle assemble"}"#)
        #expect(text(q).hasPrefix("queued: position 1"), "\(text(q))")
        #expect(text(q).contains("Do not call heavy_job_begin again"))
        // A second call while queued keeps the same place.
        let q2 = await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"gradle assemble"}"#)
        #expect(text(q2).hasPrefix("queued: position 1") && text(q2).hasSuffix(String(text(q).suffix(36))), "\(text(q2))")
        #expect(await admission.queuedJobCount == 1)
        _ = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(held)\"}")
        try await Task.sleep(for: .milliseconds(200))
        let msgs = sent.to("s2")
        #expect(msgs.count == 1, "\(msgs)")
        let msg = try #require(msgs.first)
        #expect(msg.hasPrefix("Build slot granted for \"gradle assemble\": jobId "), "\(msg)")
        let at = try #require(msg.range(of: "jobId "))
        let granted = String(msg[at.upperBound...].prefix(36))
        // heavy_job_end takes the jobId from the message.
        let end = await router.call(sessionID: "s2", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(granted)\"}")
        #expect(text(end).hasPrefix("Released"), "\(text(end))")
        #expect(await admission.runningTickets.isEmpty)
        #expect(await admission.parkedJobCount == 0)
        #expect(sent.to("s2").count == 1)
    }

    @Test func blockingBeginWaitsInOneCall() async throws {
        let (router, admission, sent) = try await make(slice: .milliseconds(50))
        let first = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"a"}"#)
        let held = try #require(jobID(text(first)))
        let cli = Task { await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"b","block":true,"timeoutSeconds":5}"#) }
        try await Task.sleep(for: .milliseconds(200))   // past several slices
        _ = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(held)\"}")
        let got = await cli.value
        #expect(jobID(text(got)) != nil, "\(text(got))")
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent.to("s2").isEmpty)   // the waiting command got the slot itself: no message
        #expect(await admission.runningTickets.count == 1)
    }
}
