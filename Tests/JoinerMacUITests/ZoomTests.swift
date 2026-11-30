import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// ⌘+ / ⌘− / ⌘0: the steps, the limits, what is remembered, and which keys ask for them.
@MainActor
@Suite struct ZoomTests {
    private func defaults() -> UserDefaults {
        let name = "zoom-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func stepsRunFrom85To160ThroughActualSize() {
        #expect(UIScale.steps.first == 0.85)
        #expect(UIScale.steps.last == 1.6)
        #expect(UIScale.steps.contains(1))
        #expect(UIScale.steps == UIScale.steps.sorted())
    }

    @Test func stepsMoveOneAtATime() {
        #expect(UIScale.next(.in, from: 1) == 1.1)
        #expect(UIScale.next(.out, from: 1) == 0.92)
        #expect(UIScale.next(.in, from: 1.45) == 1.6)
        #expect(UIScale.next(.reset, from: 1.45) == 1)
        // Between two steps (an old saved value) goes to the neighbor in that direction.
        #expect(UIScale.next(.in, from: 1.15) == 1.2)
        #expect(UIScale.next(.out, from: 1.15) == 1.1)
    }

    @Test func limitsHoldAndGreyOut() {
        let s = UIScale(defaults: defaults())
        for _ in 0..<20 { s.apply(.in) }
        #expect(s.factor == 1.6)
        #expect(!s.canZoomIn && s.canZoomOut)
        #expect(s.apply(.in) == false)
        for _ in 0..<20 { s.apply(.out) }
        #expect(s.factor == 0.85)
        #expect(s.canZoomIn && !s.canZoomOut)
        #expect(s.apply(.out) == false)
        #expect(s.apply(.reset))
        #expect(s.isActualSize)
    }

    @Test func everyPressCountsForTheHUDEvenAtALimit() {
        let s = UIScale(defaults: defaults())
        #expect(s.changes == 0)
        s.apply(.in)
        s.apply(.reset)
        s.apply(.reset)
        #expect(s.changes == 3)
    }

    @Test func sizeIsRememberedAcrossLaunches() {
        let d = defaults()
        let first = UIScale(defaults: d)
        first.apply(.in); first.apply(.in)
        #expect(UIScale(defaults: d).factor == 1.2)
        first.apply(.reset)
        #expect(d.object(forKey: UIScale.key) == nil)
        #expect(UIScale(defaults: d).factor == 1)
    }

    @Test func savedValuesSnapToAStep() {
        #expect(UIScale.restored(nil) == 1)
        #expect(UIScale.restored("big") == 1)
        #expect(UIScale.restored(-2.0) == 1)
        #expect(UIScale.restored(Double.nan) == 1)
        #expect(UIScale.restored(1.35) == 1.3)     // the old top step
        #expect(UIScale.restored(1.08) == 1.1)
        #expect(UIScale.restored(9.0) == 1.6)
        #expect(UIScale.restored(0.5) == 0.85)
        #expect(UIScale.restored(NSNumber(value: 1.45)) == 1.45)
    }

    @Test func percentReads() {
        #expect(UIScale.percent(1) == "100%")
        #expect(UIScale.percent(0.92) == "92%")
        #expect(UIScale.percent(1.45) == "145%")
    }

    @Test func keysForZoom() {
        let cmd = NSEvent.ModifierFlags.command
        #expect(AppModel.zoomStep(key: "=", modifiers: cmd) == .in)
        #expect(AppModel.zoomStep(key: "+", modifiers: [.command, .shift]) == .in)
        #expect(AppModel.zoomStep(key: "+", modifiers: [.command, .numericPad]) == .in)
        #expect(AppModel.zoomStep(key: "-", modifiers: cmd) == .out)
        #expect(AppModel.zoomStep(key: "0", modifiers: [.command, .capsLock]) == .reset)
        #expect(AppModel.zoomStep(key: "=", modifiers: []) == nil)
        #expect(AppModel.zoomStep(key: "=", modifiers: [.command, .option]) == nil)
        #expect(AppModel.zoomStep(key: "-", modifiers: [.command, .control]) == nil)
        #expect(AppModel.zoomStep(key: "k", modifiers: cmd) == nil)
    }

    /// Pure, so it doesn't touch the shared zoom other suites render with.
    @Test func layoutFiguresScaleOnTheHalfPointGrid() {
        #expect(JC.z(12, factor: 1) == 12)
        #expect(JC.z(12, factor: 1.6) == 19)          // 19.2
        #expect(JC.z(8, factor: 0.85) == 7)           // 6.8
        #expect(JC.z(760, factor: 1.6, round: 1) == 1216)
        #expect(JC.z(13, factor: 1.1) == 14.5)        // 14.3
    }

    @Test func tokensReadTheSharedZoom() {
        let f = UIScale.shared.factor
        #expect(JC.Space.m == JC.z(12, factor: f))
        #expect(JC.Width.reading == JC.z(760, factor: f, round: 1))
    }
}

/// An agent's terminal with its attention card, the Overview and a side panel at 85%, 100%, 130% and
/// 160%. Runs only when JOINER_SNAPSHOT_DIR is set: it changes the shared zoom, which other suites
/// render with, so run it on its own (`--filter ZoomSnapshots`).
@MainActor
@Suite(.serialized) struct ZoomSnapshots {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    @Test func zoomLevels() async throws {
        guard W.dir != nil else { return }
        let shared = UIScale.shared
        let before = shared.factor
        defer { shared.preview(before) }
        for f in [0.85, 1, 1.3, 1.6] as [CGFloat] {
            shared.preview(f)
            let pct = Int((f * 100).rounded())
            try await W.shoot(await W.host(.project(F.bible.id), width: 1440, height: 900, agent: "b-reader",
                                           attention: [W.question]), "zoom-\(pct)-agent")
            try await W.shoot(await W.host(.overview, width: 1440, height: 900), "zoom-\(pct)-overview")
            try await W.shoot(await W.host(.project(F.bible.id), width: 1440, height: 900, agent: "b-reader",
                                           system: W.oneDevice()) { m in
                m.panels[F.bible.id] = .board
            }, "zoom-\(pct)-panel")
        }
    }
}
