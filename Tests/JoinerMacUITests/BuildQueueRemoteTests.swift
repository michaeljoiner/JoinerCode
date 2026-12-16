import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// Jobs on build computers count as running and waiting on the Build queue page (with
/// JOINER_SNAPSHOT_DIR set, also `win-build-queue-remote.png`).
@MainActor
@Suite(.serialized) struct BuildQueueRemoteTests {
    private static func job(_ id: String, _ phase: RemoteJob.Phase, _ title: String, _ label: String, host: String = "mini") -> RemoteJob {
        RemoteJob(id: id, host: host, projectID: "tennis", sessionTitle: title, label: label, command: label, cwd: "/tmp", phase: phase,
                  queuedAt: Date(timeIntervalSinceNow: -760), startedAt: phase == .queued ? nil : Date(timeIntervalSinceNow: -754))
    }

    static var data: BuildQueueData {
        var d = BuildQueueData.build(system: nil, policy: .default,
                                     remote: [job("1", .running, "Release build 9", "xcodebuild test -scheme TennisUITests"),
                                              job("2", .queued, "Remove swipe arrows screenshots", "xcodebuild build -scheme Tennis"),
                                              job("3", .succeeded, "Old one", "swift test")],
                                     who: { _ in nil }, project: { _ in nil }, projectName: { $0 == "tennis" ? "tennis" : nil })
        d.loaded = true
        return d
    }

    @Test func jobsOnBuildComputersAreRunningAndWaiting() {
        let d = Self.data
        #expect(d.remoteRunning.map(\.id) == ["1"])
        #expect(d.remoteWaiting.map(\.id) == ["2"])
        #expect(d.remoteRunning.first?.project == "tennis")
        #expect(d.remoteRunning.first?.agent == "Release build 9")
    }

    @Test func snapshot() async throws {
        guard WindowSnapshots.dir != nil else { return }
        let model = AppModel(offline: ())
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 420), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: BuildQueueBody(data: Self.data).environment(model).frame(width: 900, height: 420)
            .background(Color.black).preferredColorScheme(.dark).environment(\.colorScheme, .dark))
        window.orderFrontRegardless()
        await UIPump.pump(1)
        try await WindowSnapshots.shoot(AppAtRestPerfTests.Hosted(model: model, window: window), "build-queue-remote")
    }
}
