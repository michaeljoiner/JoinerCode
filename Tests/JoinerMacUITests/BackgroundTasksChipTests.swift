import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The chip above a chat agent's message box while it has background work.
@Suite struct BackgroundTasksChipTests {
    let now = Date(timeIntervalSince1970: 1_794_000_000)

    private func task(_ id: String, _ status: BackgroundTaskStatus, endedAgo: TimeInterval? = nil, exit: Int? = nil) -> SessionBackgroundTask {
        SessionBackgroundTask(id: id, title: "swift test", command: "swift test", status: status, startedAt: now.addingTimeInterval(-300),
                              endedAt: endedAgo.map { now.addingTimeInterval(-$0) }, exitCode: exit)
    }

    @Test func countsWhatRuns() {
        #expect(BackgroundTasksChip.label([task("a", .running)]) == "1 background task")
        #expect(BackgroundTasksChip.label([task("a", .running), task("b", .running), task("c", .completed, endedAgo: 5)])
                == "2 background tasks")
    }

    @Test func saysHowTheyEndedWhenNoneRuns() {
        #expect(BackgroundTasksChip.label([task("a", .completed, endedAgo: 5)]) == "1 background task finished")
        #expect(BackgroundTasksChip.label([task("a", .completed, endedAgo: 5), task("b", .killed, endedAgo: 5)]) == "2 background tasks finished")
        #expect(BackgroundTasksChip.label([task("a", .failed, endedAgo: 5, exit: 1), task("b", .completed, endedAgo: 5)])
                == "1 background task failed")
    }

    @Test func endedTasksLeaveAfterTenMinutes() {
        let list = [task("a", .running), task("b", .completed, endedAgo: 60), task("c", .failed, endedAgo: 700)]
        #expect(BackgroundTasksChip.visible(list, now: now).map(\.id) == ["a", "b"])
    }

    @Test func statusAndElapsedText() {
        #expect(BackgroundTasksChip.statusText(task("a", .failed, endedAgo: 1, exit: 2)) == "Failed, exit 2")
        #expect(BackgroundTasksChip.statusText(task("a", .running)) == "Running")
        #expect(BackgroundTasksChip.statusText(task("a", .killed, endedAgo: 1)) == "Stopped")
        #expect(BackgroundTasksChip.elapsed(45) == "45s")
        #expect(BackgroundTasksChip.elapsed(190) == "3m 10s")
        #expect(BackgroundTasksChip.elapsed(3840) == "1h 4m")
    }
}
