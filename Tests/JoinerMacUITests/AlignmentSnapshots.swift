import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// Writes `win-fix-*.png` only when JOINER_SNAPSHOT_DIR is set: the sidebar's header at three widths,
/// the device panel's header at three, and the project header's icons.
@MainActor
@Suite(.serialized) struct AlignmentSnapshots {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    @Test func headers() async throws {
        guard W.dir != nil else { return }
        let key = SidebarPrefs.widthKey, before = UserDefaults.standard.object(forKey: key)
        defer { if let before { UserDefaults.standard.set(before, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        for side in [150.0, 190, 240] {
            UserDefaults.standard.set(side, forKey: key)
            let h = await W.host(.overview, width: 1100, height: 660)
            try await W.shoot(h, "fix-side-\(Int(side))")
        }
        let agent = try #require(AppAtRestPerfTests.sessions.first { $0.projectID == F.bible.id && !$0.isCoordinator })
        try await W.shoot(await W.host(.project(F.bible.id), width: 1300, height: 660, agent: agent.id), "fix-header")
        for w in [300.0, 505, 900] {
            let model = AppModel(offline: ())
            var system = AppAtRestPerfTests.system(0.2)
            system.simslimInstalled = true
            model.store.apply(.snapshot(FullState(projects: [F.bible], system: system)))
            let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: w, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: DevicesPanel(project: F.bible).environment(model).frame(width: w, height: 300)
                .background(Color(white: 0.1)).preferredColorScheme(.dark).environment(\.colorScheme, .dark))
            window.orderFrontRegardless()
            await UIPump.pump(1)
            try await W.shoot(AppAtRestPerfTests.Hosted(model: model, window: window), "fix-devices-\(Int(w))")
        }
    }
}
