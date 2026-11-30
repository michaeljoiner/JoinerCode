import AppKit
import SwiftUI
import Testing
import JoinerProtocol
import JoinerTerminal
@testable import JoinerMacUI

/// The agent's terminal edge to edge on OLED black at 1440 x 900 and 1100 x 760, with and without the
/// Devices panel, side by side terminals, the sidebar at its narrowest and the icon rail, plus Classic
/// for comparison. Writes `win-edge-*.png` only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct EdgeToEdgeSnapshots {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    private func shoot(_ name: String, width: CGFloat = 1440, height: CGFloat = 900, panel: SidePanel? = nil,
                       setup: @escaping (AppModel) -> Void = { _ in }) async throws {
        let h = await W.host(.project(F.bible.id), width: width, height: height, agent: "b-reader",
                             system: W.oneDevice()) { m in
            m.panels[F.bible.id] = panel
            setup(m)
        }
        try await W.shoot(h, "edge-" + name)
    }

    /// The side panel's handle (the rightmost resize strip) as if the pointer were over it.
    private func hoverPanelHandle(_ h: AppAtRestPerfTests.Hosted) async throws {
        func strips(_ v: NSView) -> [EdgeDragView.HandleNSView] {
            (v as? EdgeDragView.HandleNSView).map { [$0] } ?? v.subviews.flatMap(strips)
        }
        let root = try #require(h.window.contentView)
        let strip = try #require(strips(root).max { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })
        let event = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                                                         windowNumber: h.window.windowNumber, context: nil, eventNumber: 0,
                                                         trackingNumber: 0, userData: nil))
        strip.mouseEntered(with: event)
        await UIPump.pump(0.4)
    }

    @Test func edgeToEdge() async throws {
        guard W.dir != nil else { return }
        let d = UserDefaults.standard
        let keys = [TerminalStyleStore.defaultsKey, SidebarPrefs.widthKey, SidebarPrefs.slimKey, "panelWidths"]
        let saved = keys.map { d.object(forKey: $0) }
        let style = TerminalStyleStore.shared.choice.preset
        defer {
            TerminalStyleStore.shared.select(style)
            for (k, v) in zip(keys, saved) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
        }
        TerminalStyleStore.shared.select(.oled)
        d.set(false, forKey: SidebarPrefs.slimKey)
        d.set(Double(PaneLayout.sidebarDefault), forKey: SidebarPrefs.widthKey)
        d.removeObject(forKey: "panelWidths")
        // Nothing under the terminal: it runs to the window's bottom edge.

        try await shoot("terminal-1440")
        try await shoot("devices-1440", panel: .devices)
        let hovered = await W.host(.project(F.bible.id), width: 1440, height: 900, agent: "b-reader", system: W.oneDevice()) { m in
            m.panels[F.bible.id] = .devices
        }
        try await hoverPanelHandle(hovered)
        try await W.shoot(hovered, "edge-devices-handle-hover-1440")
        try await shoot("terminal-1100", width: 1100, height: 760)
        try await shoot("devices-1100", width: 1100, height: 760, panel: .devices)
        try await shoot("split-1440") { $0.splits[F.bible.id] = ["b-reader", "extra0"] }
        try await shoot("split-devices-1440", panel: .devices) { $0.splits[F.bible.id] = ["b-reader", "extra0"] }

        d.set(Double(PaneLayout.sidebarRange.lowerBound), forKey: SidebarPrefs.widthKey)
        try await shoot("sidebar-narrow-1440")
        d.set(true, forKey: SidebarPrefs.slimKey)
        try await shoot("rail-1440")
        d.set(false, forKey: SidebarPrefs.slimKey)
        d.set(Double(PaneLayout.sidebarDefault), forKey: SidebarPrefs.widthKey)

        TerminalStyleStore.shared.select(.classic)
        try await shoot("classic-devices-1440", panel: .devices)
        TerminalStyleStore.shared.select(.glass)
        try await shoot("glass-1440")
    }
}
