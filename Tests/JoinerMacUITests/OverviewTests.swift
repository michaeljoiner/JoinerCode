import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

@MainActor
@Suite struct OverviewTests {
    @Test func needsYouOrdersPromptsThenSpawnsThenGoAheads() {
        let snap = OverviewFixtures.snapshot()
        let ids = snap.needs.map(\.id)
        #expect(ids == ["a:att-ring", "s:bible:b-coord", "w:b-agent1"])
        // The four spawn proposals from one coordinator are one item.
        if case .spawns(let ps, _, _, let from) = snap.needs[1] {
            #expect(ps.count == 4)
            #expect(from?.id == "b-coord")
        } else { Issue.record("expected spawns") }
    }

    @Test func dismissedGoAheadStaysHiddenUntilANewMessage() throws {
        let agent = try #require(OverviewFixtures.sessions.first { $0.id == "b-agent1" })
        let said = try #require(agent.lastMessage)
        let hidden = OverviewFixtures.snapshot(waitingDismissed: ["b-agent1": said])
        #expect(!hidden.needs.contains { $0.id == "w:b-agent1" })
        #expect(hidden.resting.contains { $0.id == "b-agent1" })
        let back = OverviewFixtures.snapshot(waitingDismissed: ["b-agent1": "an older message"])
        #expect(back.needs.contains { $0.id == "w:b-agent1" })
    }

    @Test func coordinatorAskingForSpawnsIsNotAlsoAGoAhead() {
        let snap = OverviewFixtures.snapshot()
        #expect(!snap.needs.contains { if case .waiting(let a, _) = $0 { a.id == "b-coord" } else { false } })
        #expect(snap.resting.contains { $0.id == "b-coord" })
    }

    @Test func sectionsSplitByState() {
        let snap = OverviewFixtures.snapshot()
        #expect(snap.working.map(\.id) == ["b-reader", "t-coord", "t-sessions", "t-gameplay"])
        // Rate limited sits with the idle ones, newest first; never in needs.
        #expect(snap.resting.map(\.id) == ["b-coord", "t-depth", "b-audio", "m-coord"])
        #expect(snap.ended.map(\.id) == ["b-old1", "b-old2", "t-old"])
        #expect(!snap.needs.contains { $0.id.contains("t-depth") })
    }

    @Test func onlyAccountsInUseAreListed() {
        let snap = OverviewFixtures.snapshot()
        #expect(snap.accounts.map(\.id) == ["seat1", "seat2"])
        #expect(snap.idleAccounts == 4)
    }

    @Test func busyProjectsComeFirst() {
        let snap = OverviewFixtures.snapshot()
        #expect(snap.projects.map(\.id) == ["bible", "tennis", "mow", "walkie", "jobs"])
        #expect(snap.projects.last?.summary == "Last run 2 days ago")
        #expect(snap.projects.first { $0.id == "tennis" }?.summary == "3 working \u{00B7} 1 at limit")
    }

    @Test func emptyHasNothing() {
        let snap = OverviewFixtures.snapshot(projects: [], sessions: [], attention: [], proposals: [], accounts: [])
        #expect(snap.needs.isEmpty && snap.working.isEmpty && !snap.hasProjects)
    }

    @Test func goAheadWording() {
        #expect(WaitsOnOwner.matches("Build 41 is ready and held. Awaiting owner's go for phone install."))
        #expect(WaitsOnOwner.matches("Unlock your phone and say go, and I'll install it."))
        #expect(WaitsOnOwner.matches("Ready to merge once you approve."))
        #expect(WaitsOnOwner.matches("Waiting on your go-ahead before I push."))
        #expect(!WaitsOnOwner.matches("Added the fade on pause. Tests pass."))
        #expect(!WaitsOnOwner.matches("Want me to also add a test for the empty case?"))
        #expect(!WaitsOnOwner.matches("The worker is waiting for the build lock."))
    }

    // MARK: Usage limits

    @Test func limitNoticesNeverShow() {
        let a = Attention(sessionID: "s", kind: .limit, title: "Rate limit reached")
        #expect(!AppModel.attentionShows(a, state: .rateLimited, dismissed: [:]))
    }

    @Test func dismissalHoldsUntilTheStateChanges() {
        let a = Attention(id: "x", sessionID: "s", kind: .error, title: "Agent stopped on an error")
        let dismissed: [AttentionID: SessionState] = ["x": .error]
        #expect(!AppModel.attentionShows(a, state: .error, dismissed: dismissed))
        #expect(AppModel.attentionShows(a, state: .working, dismissed: dismissed))
        #expect(AppModel.attentionShows(a, state: .error, dismissed: [:]))
    }

    @Test func whatCanBeDismissed() {
        var s = Session(id: "s", projectID: "p", harnessID: "claude", title: "a", cwd: "/", state: .working)
        let permission = Attention(sessionID: "s", kind: .permission, title: "Bash(ls)")
        let question = Attention(sessionID: "s", kind: .question, title: "Stop and wait for the limit to reset?")
        #expect(!AppModel.attentionDismissable(permission, session: s))
        #expect(AppModel.attentionDismissable(Attention(sessionID: "s", kind: .error, title: "e"), session: s))
        // A menu on an agent held by its usage limit can go.
        s.usageLimit = UsageLimitHold(since: .now)
        #expect(AppModel.attentionDismissable(question, session: s))
        s.usageLimit = nil; s.state = .rateLimited
        #expect(AppModel.attentionDismissable(question, session: s))
    }

    @Test func limitLabel() {
        let reset = Calendar.current.date(bySettingHour: 21, minute: 40, second: 0, of: .now) ?? .now
        let time = reset.formatted(date: .omitted, time: .shortened)
        var s = Session(projectID: "p", harnessID: "claude", title: "a", cwd: "/", state: .rateLimited)
        #expect(s.stateLabelWithLimit == "Limit")
        s.usageLimit = UsageLimitHold(since: .now, resetsAt: reset)
        #expect(s.stateLabelWithLimit == "Limit, resets \(time)")
        s.state = .done
        #expect(s.stateLabelWithLimit == "done \u{00B7} limit, resets \(time)")
        // Working again: the account answered, so the row says working.
        s.state = .working
        #expect(s.stateLabelWithLimit == "working")
    }
}
