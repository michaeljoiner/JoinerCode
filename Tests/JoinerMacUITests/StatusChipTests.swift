import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The header's status chip (5.3.3 item 3): one muted pill, segments joined by " · ".
@Suite struct StatusChipTests {
    let wt = WorktreeInfo(path: "/x/app-worktrees/wt-2", branch: "joiner/rest", baseRef: "origin/main", createdAt: .now)

    private func pr(failing: [String] = [], state: PRState = .open) -> PRStatus {
        PRStatus(number: 12, url: "https://example.com/pr/12", state: state, checksPassed: 3, checksTotal: 4, failing: failing, updatedAt: .now)
    }

    private func text(worktree: WorktreeInfo? = nil, branch: String = "", changes: ChangeSummary? = nil, pr: PRStatus? = nil,
                      remote: String? = nil, context: Double? = nil) -> String {
        StatusChipModel.text(StatusChipModel.segments(worktree: worktree, branch: branch, changes: changes, pr: pr,
                                                      remoteHost: remote, contextPercent: context))
    }

    @Test func everything() {
        #expect(text(worktree: wt, branch: "main", changes: ChangeSummary(filesChanged: 4, insertions: 88, deletions: 6),
                     pr: pr(), remote: "mini", context: 52.4) == "wt-2 · +88 -6 · PR 12 · mini · 52%")
    }

    @Test func branchWhenNoWorktree() {
        #expect(text(branch: "main") == "main")
        #expect(text(worktree: wt, branch: "main") == "wt-2")
    }

    @Test func emptyWhenNothingApplies() {
        #expect(StatusChipModel.segments(worktree: nil, branch: "", changes: ChangeSummary(filesChanged: 0, insertions: 0, deletions: 0),
                                         pr: nil, remoteHost: nil, contextPercent: nil).isEmpty)
    }

    @Test func changesAndContextAlone() {
        #expect(text(changes: ChangeSummary(filesChanged: 1, insertions: 3, deletions: 0), context: 8) == "+3 -0 · 8%")
    }

    /// Only a failing PR and a nearly full context are tinted; the diff counts stay muted.
    @Test func tones() {
        let segs = StatusChipModel.segments(worktree: nil, branch: "main", changes: ChangeSummary(filesChanged: 1, insertions: 1, deletions: 1),
                                            pr: pr(failing: ["UI tests"]), remoteHost: nil, contextPercent: 91)
        #expect(segs.map(\.tone) == [.muted, .muted, .error, .attention])
        // A merged PR with an old failure is not failing.
        let merged = StatusChipModel.segments(worktree: nil, branch: "", changes: nil, pr: pr(failing: ["x"], state: .merged),
                                              remoteHost: nil, contextPercent: 89.4)
        #expect(merged.map(\.tone) == [.muted, .muted])
    }
}
