import Testing
import Foundation
import JoinerProtocol
import JoinerCore

/// Same cases as Android `NeedsYouOrderTest.kt` and Rust `needs_you_order.rs`. Change all three together.
@Suite struct NeedsYouOrderTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func card(_ id: String, _ kind: AttentionKind, _ secs: Double) -> Attention {
        Attention(id: id, sessionID: "s-" + id, kind: kind, title: id, createdAt: t0.addingTimeInterval(secs))
    }

    @Test func groups() {
        #expect(NeedsYouOrder.group(.permission) == 0)
        #expect(NeedsYouOrder.group(.question) == 0)
        #expect(NeedsYouOrder.proposalGroup == 1)
        #expect(NeedsYouOrder.group(.error) == 2)
        #expect(NeedsYouOrder.group(.limit) == 2)
        #expect(NeedsYouOrder.group(.resources) == 2)
        #expect(NeedsYouOrder.group(.idle) == 3)
    }

    @Test func mixedCards() {
        let input = [
            card("idle-old", .idle, 0),
            card("err-new", .error, 50),
            card("perm-new", .permission, 40),
            card("limit-old", .limit, 5),
            card("q-old", .question, 10),
            card("res-mid", .resources, 20),
            card("tie-b", .question, 30),
            card("tie-a", .permission, 30),
        ]
        #expect(NeedsYouOrder.sorted(input).map(\.id) ==
                ["q-old", "tie-a", "tie-b", "perm-new", "limit-old", "res-mid", "err-new", "idle-old"])
    }

    @Test func proposalsSitBetweenQuestionsAndFailures() {
        let proposal = Proposal(id: "pr1", projectID: "p1", kind: .idea, title: "Split", createdAt: t0.addingTimeInterval(-100))
        let items = NeedsYouOrder.merged(attention: [card("idle", .idle, 0), card("err", .error, -200), card("q", .question, 100)],
                                         proposals: [proposal])
        #expect(items.map(\.id) == ["attention:q", "proposal:pr1", "attention:err", "attention:idle"])
    }

    @Test func emptyStaysEmpty() {
        #expect(NeedsYouOrder.sorted([Attention]()).isEmpty)
    }
}
