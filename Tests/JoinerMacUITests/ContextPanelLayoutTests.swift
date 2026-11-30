import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The Context panel fits its card at the narrowest and default widths: nothing spills past the card's
/// edges (which also covered the resize handle and swallowed drags).
@MainActor
@Suite struct ContextPanelLayoutTests {
    private typealias F = OverviewFixtures

    private func model() -> (AppModel, Session) {
        var claude = HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "c", colorHex: "#D97757",
                                 installed: true, statusStrategy: .hooks, supportsAccounts: true)
        claude.models = [ModelChoice(id: "opus", label: "Opus"), ModelChoice(id: "sonnet", label: "Sonnet")]
        claude.effortLevels = ["low", "medium", "high"]
        var s = F.session("ctx", F.bible, "Coordinator", .done, coordinator: true)
        s.metrics = SessionMetrics(model: "Opus 5.5", effort: "medium", contextPercent: 11, contextTokens: 112_000,
                                   contextWindow: 1_000_000, cacheHitPercent: 99, lastRequestAt: .now, cacheTTLSeconds: 3600,
                                   costUSD: 0.62)
        let m = AppModel(offline: ())
        m.store.apply(.snapshot(FullState(projects: [F.bible], accounts: F.accounts, sessions: [s], harnesses: [claude])))
        return (m, s)
    }

    /// Lays the panel out in a window-backed hosting view and returns how wide its content ended up.
    private func laidOut(width: CGFloat) throws -> NSHostingView<some View> {
        let (m, s) = model()
        let host = NSHostingView(rootView: ContextInspector(session: s).environment(m)
            .frame(width: width, height: 900).background(Color.black))
        // In a dark window, so AppKit controls (the pickers) lay out and draw as they do in the app.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    @Test(arguments: [320.0, 380.0])
    func contentStaysInsideThePanel(width: Double) throws {
        let host = try laidOut(width: width)
        // Every subview (the scroll view and what it hosts) sits within the panel's bounds.
        func check(_ v: NSView) {
            let r = v.convert(v.bounds, to: host)
            #expect(r.minX >= -0.5 && r.maxX <= host.bounds.width + 0.5, "\(type(of: v)) spans \(r.minX)...\(r.maxX)")
            v.subviews.forEach(check)
        }
        host.subviews.forEach(check)
        guard let dir = ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("context-panel-\(Int(width)).png"))
    }
}
