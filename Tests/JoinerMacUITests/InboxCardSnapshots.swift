import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The Inbox's cards and the Details sheet: what each kind offers, and (with JOINER_SNAPSHOT_DIR set)
/// `win-cards.png` and `win-detail-*.png`.
@MainActor
@Suite(.serialized) struct InboxCardTests {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    static let prompt = """
    Task #54. The owner OK'd it today (Dec 16): send the pending foldable screenshot change to Play review.

    ## State
    - Six foldable screenshots are uploaded and saved as a draft.
    - Nothing else in the listing may change.

    Check the draft, send it for review, then report the review status.
    """

    static var snapshot: OverviewSnapshot {
        let one = Proposal(id: "one", projectID: "tennis", sessionID: F.sessions.first { $0.projectID == "tennis" && $0.isCoordinator }?.id,
                           kind: .idea, title: "Start", spawn: [SpawnRequest(harnessID: "claude", title: "Send foldable screenshots",
                                                                             prompt: prompt, model: "opus", effort: "high")], createdAt: F.ago(0))
        let ship = Proposal(id: "ship", projectID: "Mow", kind: .ship, title: "Ship the ring copy", body: "Two strings changed in the paywall.", createdAt: F.ago(3))
        return F.snapshot(attention: F.attention, proposals: F.proposals + [one, ship])
    }

    private static func item(_ need: OverviewNeed) -> InboxItem {
        InboxItem(need: need, project: snapshot.projects[need.projectID], actions: .none, live: F.live(F.sessions))
    }

    @Test func cardsWithMoreToReadOfferDetails() throws {
        for need in Self.snapshot.needs {
            let spec = Self.item(need).spec
            if case .attention = need { #expect(spec.details == nil) } else { #expect(spec.details?.action == .details) }
        }
        var plan = Attention(id: "x", sessionID: "w", kind: .permission, title: "Plan", options: [], createdAt: F.ago(1))
        plan.planMarkdown = "# Plan\nStep"
        #expect(NeedCardSpec.attention(plan, dismissable: false, placement: .overview).details != nil)
        #expect(NeedCardSpec.attention(plan, dismissable: false, placement: .reader).details == nil)
    }

    /// Details opens the whole card, so every agent a coordinator asked for, not the first one.
    @Test func detailsCarriesTheWholeGroup() throws {
        var opened: OverviewNeed?
        var actions = OverviewActions.none
        actions.details = { opened = $0 }
        let need = try #require(Self.snapshot.needs.first { $0.id == "s:bible:b-coord" })
        InboxItem(need: need, project: nil, actions: actions, live: F.live([])).perform(.details)
        guard case .spawns(let ps, _, _, _) = try #require(opened) else { Issue.record("not a spawn group"); return }
        #expect(ps.flatMap(\.spawn).count == 4)
    }

    @Test func previewsDropMarkdownMarks() {
        #expect("## State\n- `One` is **done**.\n\nTwo #3 - ok".oneLine == "State One is done. Two #3 - ok")
    }

    @Test func snapshots() async throws {
        guard W.dir != nil else { return }
        try await shoot("cards", 792, 900) {
            OverviewBody(snapshot: Self.snapshot, working: 2, actions: .none, live: F.live(F.sessions)).padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
        }
        for need in Self.snapshot.needs {
            try await shoot("detail-" + need.id.replacingOccurrences(of: ":", with: "-"), 640, 520) {
                InboxDetail(item: Self.item(need), canSend: true)
            }
        }
    }

    private func shoot(_ name: String, _ w: CGFloat, _ h: CGFloat, @ViewBuilder _ view: () -> some View) async throws {
        let model = AppModel(offline: ())
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: w, height: h), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view().environment(model).frame(width: w, height: h)
            .background(Color.black).preferredColorScheme(.dark).environment(\.colorScheme, .dark))
        window.orderFrontRegardless()
        await UIPump.pump(1)
        try await W.shoot(AppAtRestPerfTests.Hosted(model: model, window: window), name)
    }
}
