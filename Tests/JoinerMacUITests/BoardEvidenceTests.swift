import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

struct BoardEvidenceTests {
    @Test func workerCapturesStayInTheCheckout() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let shots = root.appending(path: ".joiner/screenshots")
        try fm.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let local = shots.appending(path: "iPad landscape.png")
        let outside = root.appending(path: "other.png")
        try Data([1]).write(to: local)
        try Data([2]).write(to: outside)
        try fm.createSymbolicLink(at: shots.appending(path: "link.png"), withDestinationURL: outside)
        let note = """
        Screenshot: .joiner/screenshots/../../other.png
        Screenshot: .joiner/screenshots/link.png
        Screenshot: .joiner/screenshots/iPad landscape.png
        Screenshot: .joiner/screenshots/iPad landscape.png
        """
        #expect(BoardEvidence.captures(root: root.path, note: note) == [local.resolvingSymlinksInPath().path])
    }

    @Test func workerCapturesRejectEmptyNonPNGSymlinkedFolderAndCapAtTwo() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let shots = root.appending(path: ".joiner/screenshots")
        try fm.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let a = shots.appending(path: "a.png")
        let b = shots.appending(path: "b.png")
        let c = shots.appending(path: "c.png")
        let empty = shots.appending(path: "empty.png")
        let txt = shots.appending(path: "notes.txt")
        try Data([1]).write(to: a)
        try Data([2]).write(to: b)
        try Data([3]).write(to: c)
        try Data().write(to: empty)
        try Data([4]).write(to: txt)

        let note = """
        Screenshot: .joiner/screenshots/missing.png
        Screenshot: .joiner/screenshots/empty.png
        Screenshot: .joiner/screenshots/notes.txt
        Screenshot: .joiner/screenshots/a.png
        Screenshot: .joiner/screenshots/b.png
        Screenshot: .joiner/screenshots/c.png
        """
        #expect(BoardEvidence.captures(root: root.path, note: note) == [
            a.resolvingSymlinksInPath().path,
            b.resolvingSymlinksInPath().path
        ])

        // Symlinked .joiner/screenshots pointing outside the checkout must be rejected.
        let escapedRoot = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let outsideDir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: escapedRoot.appending(path: ".joiner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: escapedRoot); try? fm.removeItem(at: outsideDir) }
        try Data([9]).write(to: outsideDir.appending(path: "leak.png"))
        try fm.createSymbolicLink(at: escapedRoot.appending(path: ".joiner/screenshots"), withDestinationURL: outsideDir)
        #expect(BoardEvidence.captures(root: escapedRoot.path, note: "Screenshot: .joiner/screenshots/leak.png").isEmpty)
    }

    @MainActor
    @Test func taskCardPillPrioritizesVerificationAndBlockers() {
        let blocker = BoardTask(projectID: "p", number: 1, title: "Setup", status: .inProgress)
        let blocked = BoardTask(projectID: "p", number: 2, title: "Follow-up", status: .pending, blockedBy: [blocker.id])
        #expect(TaskCard.pill(task: blocked, blockers: [blocker], assignee: nil) == .after("#1"))

        let unassigned = BoardTask(projectID: "p", number: 3, title: "Open", status: .pending)
        #expect(TaskCard.pill(task: unassigned, blockers: [], assignee: nil) == .unassigned)

        let failed = BoardTask(projectID: "p", number: 4, title: "Fix timer", status: .review,
                               verification: TaskVerification(state: .failed, problems: ["Double countdown"]))
        if case .verification(_, let running)? = TaskCard.pill(task: failed, blockers: [], assignee: nil) {
            #expect(!running)
        } else {
            Issue.record("Expected verification pill for failed task")
        }
    }
}

@MainActor
@Suite(.serialized) struct OrchestrationSnapshots {
    @Test func boardAndDevices() async throws {
        guard WindowSnapshots.dir != nil else { return }
        for panel in [SidePanel.board, .devices] {
            let host = await WindowSnapshots.host(.project("fitness"), width: 1480, height: 860) { model in
                var state = PreviewData.fullState()
                state.tasks = [
                    BoardTask(projectID: "fitness", number: 12, title: "Restore the last workout after relaunch"),
                    BoardTask(projectID: "fitness", number: 13, title: "Check landscape layout on iPad", status: .inProgress,
                              assignee: "workout-timer", note: "Exercising rotation with a workout in progress."),
                    BoardTask(projectID: "fitness", number: 14, title: "Match Android rest timer behavior", status: .review,
                              assignee: "android-parity", note: "The countdown resumes after unlocking the phone.",
                              verification: TaskVerification(state: .failed, problems: ["Timer runs twice after a second unlock."])),
                    BoardTask(projectID: "fitness", number: 15, title: "Show trial duration at checkout", status: .done,
                              assignee: "paywall-copy", verification: TaskVerification(state: .passed, note: "Checkout flow passed."))
                ]
                model.store.apply(.snapshot(state))
                model.rebuildRows()
                model.panels["fitness"] = panel
                model.expandedDevices = true
            }
            try await WindowSnapshots.shoot(host, "orchestration-" + panel.rawValue)
        }
    }
}
