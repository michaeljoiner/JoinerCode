import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

@MainActor
@Suite struct InboxQueueTests {
    typealias F = OverviewFixtures

    private func need(_ id: String, _ kind: AttentionKind = .permission) -> OverviewNeed {
        let s = F.sessions[0]
        return .attention(Attention(id: id, sessionID: s.id, kind: kind, title: id),
                          OverviewAgent(session: s, projectID: s.projectID, projectName: "p", title: "t"), dismissable: true)
    }
    private func done(_ id: String, after: String?) -> InboxQueue.Answered {
        .init(id: "a:" + id, section: .stopped, after: after.map { "a:" + $0 }, title: id, outcome: "Allowed")
    }

    @Test func stoppedAgentsComeFirst() {
        let list = [need("limit", .limit), need("ask", .question), need("idle", .idle), need("failed", .error)]
        #expect(InboxQueue.ordered(list).map(\.id) == ["a:ask", "a:failed", "a:limit", "a:idle"])
    }

    @Test func answeredRowsKeepTheirPlaceAndWaitForTheDaemon() {
        // B answered, then A, of A B C.
        let answered = [done("B", after: "A"), done("A", after: nil)]
        func ids(_ needs: [String]) -> [String] {
            InboxQueue.rows(.stopped, needs: needs.map { need($0) }, answered: answered).map(\.id)
        }
        #expect(ids(["C"]) == ["a:A", "a:B", "a:C"])
        let half = InboxQueue.rows(.stopped, needs: ["A", "C"].map { need($0) }, answered: answered)
        #expect(half.map(\.id) == ["a:A", "a:B", "a:C"])
        // A is still waiting: its answer hasn't gone through.
        guard case .open = half[0], case .answered = half[1] else { Issue.record("wrong rows"); return }
    }

    @Test func outcomesSayWhatHappened() {
        let item = InboxItem(need: .attention(NeedCardTests.permission, OverviewAgent(session: F.sessions[0], projectID: "p", projectName: "p", title: "t"),
                                              dismissable: false), project: nil, actions: .none, live: F.live([]))
        #expect(item.outcome(of: .answer(optionID: "yes")) == "Allowed")
        #expect(item.outcome(of: .answer(optionID: "no")) == "Denied")
        #expect(item.outcome(of: .openAgent) == nil)
    }

    @Test func noticesPutProblemsFirst() {
        let host = BuildHost(name: "mini", hostname: "mini.local")
        let low = BuildHostState(host: host, health: BuildHostHealth(name: "mini", reachable: true, freeDiskBytes: 4 * 1_073_741_824))
        let list = SystemNotice.current(localNetworkBlocked: true, fullDiskAccessMissing: true, hosts: [low])
        #expect(list == [.localNetworkBlocked, .hostDiskLow(name: "mini", freeGB: 4), .fullDiskAccess])
    }

    @Test func removingARuleKeepsTheRestOfTheFile() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "rules-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: ".claude"), withIntermediateDirectories: true)
        try #"{"env":{"A":"1"},"permissions":{"allow":["Bash(ls:*)","Bash(rm:*)"],"deny":["X"]}}"#
            .write(to: AllowedRules.url(root: root.path), atomically: true, encoding: .utf8)
        try AllowedRules.remove("Bash(rm:*)", root: root.path)
        #expect(AllowedRules.load(root: root.path) == ["Bash(ls:*)"])
        let o = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: AllowedRules.url(root: root.path))) as? [String: Any])
        #expect((o["env"] as? [String: String]) == ["A": "1"])
        #expect(((o["permissions"] as? [String: Any])?["deny"] as? [String]) == ["X"])
    }
}
