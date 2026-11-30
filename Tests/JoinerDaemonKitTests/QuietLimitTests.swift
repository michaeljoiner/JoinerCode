import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// A usage limit is information: the state says so, no attention item is raised.
@Suite struct QuietLimitTests {
    private let session = Session(id: "s", projectID: "p", harnessID: "claude", title: "depth", cwd: "/", state: .working)

    @Test func limitOutcomeRaisesNoAttention() {
        let a = Attention(sessionID: "s", kind: .limit, title: "Rate limit reached")
        let o = Daemon.quietingLimit(HookOutcome(newState: .rateLimited, attention: a, lastMessage: "You've hit your limit"))
        #expect(o.attention == nil)
        #expect(o.resolvesAttention)
        #expect(o.newState == .rateLimited)
        #expect(o.lastMessage == "You've hit your limit")
    }

    @Test func errorsStillRaiseAttention() {
        let a = Attention(sessionID: "s", kind: .error, title: "Agent stopped on an error")
        let o = Daemon.quietingLimit(HookOutcome(newState: .error, attention: a))
        #expect(o.attention?.kind == .error)
        #expect(!o.resolvesAttention)
    }

    @Test func terminalErrorOnALimitIsTheLimit() {
        var s = session
        #expect(Daemon.errorIsUsageLimit(s, message: "5-hour limit reached"))
        #expect(Daemon.errorIsUsageLimit(s, message: "You've hit your limit"))
        #expect(!Daemon.errorIsUsageLimit(s, message: "Build failed"))
        s.state = .rateLimited
        #expect(Daemon.errorIsUsageLimit(s, message: nil))
        s.state = .working; s.usageLimit = UsageLimitHold(since: .now)
        #expect(Daemon.errorIsUsageLimit(s, message: "API error"))
    }
}
