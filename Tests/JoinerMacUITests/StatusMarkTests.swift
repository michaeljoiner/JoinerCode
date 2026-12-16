import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The one status mark per row (5.3.2), the "+N" count, the History split, the sidebar's trailing
/// badge and footer, and where the keyboard goes when an agent comes on screen.
@MainActor
@Suite struct StatusMarkTests {
    typealias F = OverviewFixtures

    @Test func markForEachState() {
        let expected: [SessionState: StatusMark] = [
            .starting: .spinner, .working: .spinner, .needsInput: .attention, .done: .check, .error: .failed,
            .rateLimited: .hourglass, .waitingForResources: .hourglass, .parked: .paused, .ready: .none, .exited: .none,
        ]
        for state in SessionState.allCases { #expect(StatusMark.of(state) == expected[state], "\(state)") }
        #expect(StatusMark.rowFades(.done) && StatusMark.rowFades(.parked))
        #expect(!StatusMark.rowFades(.working) && !StatusMark.rowFades(.needsInput) && !StatusMark.rowFades(.ready))
    }

    /// An ended session with an open failure card is failed, unfaded, and stays with the live agents.
    @Test func endedWithAFailureCard() {
        #expect(StatusMark.of(.exited, failureCard: true) == .failed)
        #expect(!StatusMark.rowFades(.exited, failureCard: true))

        let model = AppModel(offline: ())
        let failed = F.session("b-fail", F.bible, "fail", .exited)
        let ended = F.session("b-old", F.bible, "old", .exited)
        let live = F.session("b-live", F.bible, "live", .working)
        var card = Attention(id: "a-fail", sessionID: failed.id, kind: .error, title: "Not logged in")
        card.failure = ChatFailure(kind: ChatFailure.auth)
        model.store.apply(.snapshot(FullState(projects: [F.bible], accounts: F.accounts, sessions: [failed, ended, live],
                                              attention: [card], system: nil, tasks: [], proposals: [])))
        model.rebuildRows()
        let rows = model.agents(in: F.bible.id)
        #expect(rows.workers.map(\.id).contains(failed.id))
        #expect(rows.ended.map(\.id) == [ended.id])
        #expect(model.statusMark(for: failed) == .failed)
        #expect(model.statusMark(for: ended) == .none)
        #expect(model.statusMark(for: live) == .spinner)

        // Dismissed, the card no longer holds it: back under History.
        model.dismissedAttention[card.id] = .exited
        model.rebuildRows()
        #expect(model.agents(in: F.bible.id).ended.map(\.id).sorted() == [ended.id, failed.id].sorted())
    }

    @Test func subagentCount() {
        #expect(SubagentBadge.text(running: 2, total: 5) == "+2")
        #expect(SubagentBadge.text(running: 0, total: 3) == "+3")
    }

    @Test func projectTrailing() {
        #expect(ProjectSection.trailing(needYou: 2, working: 3, folded: false) == .needsYou(2))
        #expect(ProjectSection.trailing(needYou: 0, working: 3, folded: true) == .working(3))
        #expect(ProjectSection.trailing(needYou: 0, working: 3, folded: false) == .none)
        #expect(ProjectSection.trailing(needYou: 0, working: 0, folded: true) == .none)
    }

    @Test func footerBuilds() {
        #expect(SidebarView.buildsText(hosts: []) == "Builds")
        #expect(SidebarView.buildsText(hosts: ["mini"]) == "Builds · mini 1")
        #expect(SidebarView.buildsText(hosts: ["mini", "mini", "trinity"]) == "Builds · 2 Macs 3")
    }

    @Test func sidebarDefaultWidth() {
        #expect(PaneLayout.sidebarDefault == 240)
    }

    /// The composer for a chat session, the terminal otherwise.
    @Test func focusAgentInputPicksTheComposerForChat() {
        var chat = F.session("c", F.bible, "c", .working)
        chat.chatMode = true
        var terminal = F.session("t", F.bible, "t", .working)
        terminal.chatMode = false
        #expect(AppModel.focusesComposer(chat))
        #expect(!AppModel.focusesComposer(terminal))
        #expect(!AppModel.focusesComposer(F.session("u", F.bible, "u", .working)))
        #expect(!AppModel.focusesComposer(nil))

        let model = AppModel(offline: ())
        model.store.apply(.snapshot(FullState(projects: [F.bible], accounts: F.accounts, sessions: [chat, terminal],
                                              attention: [], system: nil, tasks: [], proposals: [])))
        model.rebuildRows()
        model.select(.project(F.bible.id))
        model.selectedSession[F.bible.id] = chat.id
        let before = model.composerFocusTick
        model.focusAgentInput()
        #expect(model.composerFocusTick == before + 1)
        model.selectedSession[F.bible.id] = terminal.id
        model.focusAgentInput()
        #expect(model.composerFocusTick == before + 1)
    }

    @Test func readerFindTicks() {
        let model = AppModel(offline: ())
        let before = model.readerFindTick
        model.showReaderFind()
        #expect(model.readerFindTick == before + 1)
    }
}
