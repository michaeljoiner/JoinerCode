import Foundation
import CoreGraphics
import Testing
import SwiftUI
import AppKit
import JoinerTerminal
@testable import JoinerMacUI

@Suite struct PaneLayoutTests {
    @Test func minimumsFitTheWindowAtEveryZoom() {
        for scale: CGFloat in [0.85, 1, 1.16, 1.35] {
            let window = PaneLayout.windowMinWidth(scale: scale)
            #expect(PaneLayout.sidebarRange.lowerBound * scale + PaneLayout.mainMin <= window)
            // In the narrowest window the sidebar can't be widened past the main pane's minimum.
            #expect(PaneLayout.sidebarMax(window: window, scale: scale) + PaneLayout.mainMin <= window + 0.001)
        }
        #expect(PaneLayout.windowMinWidth(scale: 1) == 1000)
    }

    @Test func sidebarSnapsToRailAndBack() {
        let w: CGFloat = 1400
        // The full sidebar goes down to 150 before it gives way to the rail, halfway to the rail's 60.
        #expect(PaneLayout.sidebarRange.lowerBound == 150)
        #expect(PaneLayout.snapPoint == 105)
        #expect(PaneLayout.sidebarDrag(104, window: w, scale: 1) == .rail)
        #expect(PaneLayout.sidebarDrag(60, window: w, scale: 1) == .rail)
        // Past the snap point it's the full sidebar, at least its minimum, and follows the pointer above it.
        #expect(PaneLayout.sidebarDrag(105, window: w, scale: 1) == .full(150))
        #expect(PaneLayout.sidebarDrag(151, window: w, scale: 1) == .full(151))
        #expect(PaneLayout.sidebarDrag(300, window: w, scale: 1) == .full(300))
        #expect(PaneLayout.sidebarDrag(900, window: w, scale: 1) == .full(420))
        // Zoomed, everything scales.
        #expect(PaneLayout.sidebarDrag(131, window: 2000, scale: 1.25) == .rail)
        #expect(PaneLayout.sidebarDrag(140, window: 2000, scale: 1.25) == .full(187.5))
    }

    @Test func sidebarLeavesTheMainPaneItsMinimum() {
        // The main pane keeps the edge to edge terminal and a side panel at their minimums: 360 + 20 + 320 + 20.
        #expect(PaneLayout.mainMin == 720)
        // 1000 wide: 280 left for the sidebar.
        #expect(PaneLayout.sidebarMax(window: 1000, scale: 1) == 280)
        #expect(PaneLayout.sidebarWidth(stored: 420, window: 1000, scale: 1) == 280)
        #expect(PaneLayout.sidebarDrag(400, window: 1000, scale: 1) == .full(280))
        // Unknown window width: only the range applies.
        #expect(PaneLayout.sidebarWidth(stored: 420, window: 0, scale: 1) == 420)
    }

    @Test func aResizablePaneGivesWayToTheContent() {
        let range: ClosedRange<CGFloat> = 240...620
        #expect(PaneLayout.paneWidth(1200, range: range, room: 500) == 500)
        #expect(PaneLayout.dragRange(range, room: 500) == 240...500)
        #expect(PaneLayout.paneWidth(300, range: range, room: 500) == 300)
        // Too little room: the pane gives way rather than pushing the content.
        #expect(PaneLayout.paneWidth(300, range: range, room: 200) == 200)
        #expect(PaneLayout.dragRange(range, room: 200) == 240...240)
        #expect(PaneLayout.paneWidth(300, range: range, room: nil) == 300)
    }
}

/// The side panel's width: dragged between its minimum and 60% of the window, never squeezing the
/// terminal under its minimum, kept per panel kind across launches.
@Suite struct SidePanelWidthTests {
    @Test func clampsBetweenMinimumAndSixtyPercent() {
        // A 1800 pt window with a 1540 pt row: 60% (1080) is the cap, room would be 1540-360-20-20 = 1140.
        let r = PaneLayout.sidePanelRange(min: 300, row: 1540, window: 1800)
        #expect(r == 300...1080)
        #expect(PaneLayout.sidePanelWidth(stored: 2000, ideal: 372, range: r) == 1080)
        #expect(PaneLayout.sidePanelWidth(stored: 100, ideal: 372, range: r) == 300)
        #expect(PaneLayout.sidePanelWidth(stored: nil, ideal: 372, range: r) == 372)
        #expect(PaneLayout.sidePanelWidth(stored: 640, ideal: 372, range: r) == 640)
    }

    @Test func keepsTheTerminalMinimum() {
        // A 1100 pt window with an 840 pt row: room is 840-360-20-20 = 440, under 60% (660).
        let r = PaneLayout.sidePanelRange(min: 300, row: 840, window: 1100)
        #expect(r == 300...440)
        let terminal = 840 - r.upperBound - PaneLayout.sidePanelHandle - PaneLayout.sidePanelTrailing
        #expect(terminal >= PaneLayout.terminalMin)
        // Too crowded for more than the panel's minimum: it stays at its minimum.
        #expect(PaneLayout.sidePanelRange(min: 380, row: 700, window: 960) == 380...380)
        // Not measured yet: only the minimum applies.
        #expect(PaneLayout.sidePanelRange(min: 300, row: 0, window: 0).upperBound == .infinity)
    }

    @Test func widthsPersistPerPanelKind() throws {
        let defaults = try #require(UserDefaults(suiteName: "SidePanelWidthTests-\(UUID().uuidString)"))
        var w = PanelWidths.load(defaults)
        #expect(w[.board] == nil)
        w[.board] = 520
        w[.devices] = 610
        w.save(defaults)
        let back = PanelWidths.load(defaults)
        #expect(back[.board] == 520 && back[.devices] == 610 && back[.context] == nil)
        // Double-click resets one kind only.
        var reset = back
        reset[.board] = nil
        reset.save(defaults)
        #expect(PanelWidths.load(defaults)[.board] == nil && PanelWidths.load(defaults)[.devices] == 610)
    }
}

/// The agent's column on the terminal style's color, edge to edge, and the hairlines between side
/// by side terminals.
@MainActor
@Suite struct EdgeToEdgeTests {
    @Test func windowIsOneBlackOnOneCurve() {
        // Solid (the default) is opaque pure black; toward Clear the black fades on one straight line.
        #expect(GlassSettings.defaultValue == 0)
        #expect(GlassSettings.blackAlpha(for: 0) == 1)
        #expect(GlassSettings.blackAlpha(for: 1) == 0.75)
        #expect(abs(GlassSettings.blackAlpha(for: 0.5) - 0.875) < 1e-9)
        #expect(GlassSettings.blackAlpha(for: -1) == 1 && GlassSettings.blackAlpha(for: 2) == 0.75)
        // The main pane adds nothing over the window's black, so it matches the sidebar at every setting.
        for t in stride(from: 0.0, through: 1.0, by: 0.1) {
            let content = GlassParams(role: .content, intensity: t)
            #expect(content.baseAlpha == 0 && content.lift == 0 && content.kind == .none)
        }
        // The terminal is clear over that black.
        let oled = TerminalStyle.preset(.oled, seeds: TerminalStyleTheme.seeds)
        #expect(oled.backgroundOpacity == 0)
        // A saved Classic or Glass choice loads as the one style.
        let saved = try? JSONEncoder().encode(["preset": "glass", "fontFamily": "Menlo"])
        let choice = TerminalStyleChoice.decode(saved)
        #expect(choice.preset == .oled && choice.fontFamily == "Menlo")
    }

    @Test func baseTokensArePureBlackAndLiftsStayNearBlack() throws {
        func dark(_ c: NSColor) throws -> (Double, Double, Double) {
            var out: (Double, Double, Double) = (0, 0, 0)
            NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                if let s = c.usingColorSpace(.sRGB) { out = (s.redComponent, s.greenComponent, s.blueComponent) }
            }
            return out
        }
        for pair in [QI.Hex.bg, QI.Hex.sidebar] { #expect(pair.dark == 0x000000) }
        // Lifts on black: visible, but well short of mid-gray.
        for pair in [QI.Hex.panel, QI.Hex.inset] {
            let (r, g, b) = try dark(QI.nsColor(pair))
            #expect(max(r, g, b) > 0.03 && max(r, g, b) < 0.16)
        }
        // Text keeps its contrast on black.
        let (r, _, _) = try dark(QI.nsColor(QI.Hex.textMuted))
        #expect(r > 0.55)
    }

    @Test func splitTerminalsAreDividedByHairlines() {
        let size = CGSize(width: 900, height: 600)
        #expect(SplitTerminals.dividers(1, in: size).isEmpty)
        let two = SplitTerminals.dividers(2, in: size)
        #expect(two.count == 1 && two[0].from == CGPoint(x: 450, y: 0) && two[0].to == CGPoint(x: 450, y: 600))
        #expect(SplitTerminals.dividers(3, in: size).map(\.from.x) == [300, 600])
        // Four: a 2x2 grid, one vertical and one horizontal line.
        let four = SplitTerminals.dividers(4, in: size)
        #expect(four.count == 2 && four[1].from == CGPoint(x: 0, y: 300) && four[1].to == CGPoint(x: 900, y: 300))
    }
}
