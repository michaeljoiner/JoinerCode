import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// Pins the Quiet Inbox palette and the `JC` aliases.
@Suite struct TokensTests {
    @Test func paletteHexValues() {
        let expected: [(String, QI.Pair, UInt32, UInt32)] = [
            ("bg", QI.Hex.bg, 0xFFFFFF, 0x000000),
            ("sidebar", QI.Hex.sidebar, 0xF5F5F7, 0x000000),
            ("panel", QI.Hex.panel, 0xFAFAFB, 0x161618),
            ("separator", QI.Hex.separator, 0xE5E5EA, 0x2C2C2E),
            ("text", QI.Hex.text, 0x1D1D1F, 0xF5F5F7),
            ("textMuted", QI.Hex.textMuted, 0x6E6E73, 0x98989D),
            ("accent", QI.Hex.accent, 0x0A7AFF, 0x4DA3FF),
            ("onAccent", QI.Hex.onAccent, 0xFFFFFF, 0x0B0B0F),
            ("attention", QI.Hex.attention, 0xFF9F0A, 0xFFB340),
            ("onAttention", QI.Hex.onAttention, 0x1D1D1F, 0x1D1D1F),
            ("attentionText", QI.Hex.attentionText, 0xA85A00, 0xFFB340),
            ("error", QI.Hex.error, 0xE5484D, 0xFF6369),
            ("errorText", QI.Hex.errorText, 0xC62A2F, 0xFF6369),
            ("done", QI.Hex.done, 0x30A46C, 0x4CC38A),
            ("inset", QI.Hex.inset, 0xF0F0F3, 0x0E0E10),
            ("coordinator", QI.Hex.coordinator, 0x7A5AF8, 0xA78BFA),
        ]
        for (name, pair, light, dark) in expected {
            #expect(pair.light == light, "\(name) light")
            #expect(pair.dark == dark, "\(name) dark")
        }
        #expect(QI.Alpha.hover.light == 0.05 && QI.Alpha.hover.dark == 0.06)
        #expect(QI.Alpha.control.light == 0.07 && QI.Alpha.control.dark == 0.08)
        // See-through, so a selected row lets the glass window show like the rest of the sidebar.
        #expect(QI.Alpha.selection.light == 0.10 && QI.Alpha.selection.dark == 0.14)
        #expect(QI.Alpha.attentionHalo == 0.25)
        #expect(QI.Alpha.diffBg == 0.14)
    }

    /// The dynamic colors resolve to the right column in each appearance.
    @MainActor @Test func dynamicColorsFollowAppearance() throws {
        let color = QI.nsColor(QI.Hex.accent)
        #expect(try rgb(color, .darkAqua) == 0x4DA3FF)
        #expect(try rgb(color, .aqua) == 0x0A7AFF)
        let hover = QI.nsColor(QI.Hex.text, alpha: QI.Alpha.hover)
        #expect(try alpha(hover, .darkAqua) == 0.06)
        #expect(try alpha(hover, .aqua) == 0.05)
    }

    @Test func metricsAndType() {
        #expect(QI.Metric.rowHeight == 28)
        #expect(QI.Metric.headerHeight == 44)
        #expect(QI.Metric.sidebarWidth == 240)
        #expect([QI.Metric.radiusRow, QI.Metric.radiusButton, QI.Metric.radiusCard, QI.Metric.radiusComposer,
                 QI.Metric.radiusTile, QI.Metric.radiusSheet] == [6, 7, 8, 12, 5, 12])
        #expect([QI.Metric.space1, QI.Metric.space2, QI.Metric.space3, QI.Metric.space4, QI.Metric.space5]
            == [4, 8, 12, 16, 24])
        #expect(QI.Metric.buttonHeight == 26)
        #expect(QI.Metric.readerMaxWidth == 640)
        #expect(QI.Metric.hairline(scale: 2) == 0.5)
        #expect(QI.Typo.Size.row == 13)
        #expect(QI.Typo.Size.readerBody == 15)
        #expect(JC.Size.reading == 15)
    }

    @Test func sessionStateColorsKeepTheBudget() {
        #expect(SessionState.needsInput.color == QI.attention)
        #expect(SessionState.error.color == QI.error)
        #expect(SessionState.working.color == QI.accent)
        #expect(SessionState.starting.color == QI.accent)
        for quiet in [SessionState.done, .ready, .rateLimited, .waitingForResources, .parked, .exited] {
            #expect(quiet.color == QI.textMuted, "\(quiet)")
        }
    }

    @Test func jcAliasesPointAtTokens() {
        #expect(JC.amber == QI.attention)
        #expect(JC.blue == QI.accent)
        #expect(JC.green == QI.done)
        #expect(JC.red == QI.error)
        #expect(JC.redText == QI.errorText)
        #expect(JC.secondary == QI.textMuted)
        #expect(JC.surface == QI.bg)
        #expect(JC.Fill.card == QI.panel)
        #expect(JC.Fill.hairline == QI.separator)
        #expect(JC.coordinatorTint == QI.coordinator)
        #expect(JC.orange == QI.attention)
    }

    private func resolved(_ color: NSColor, _ name: NSAppearance.Name) throws -> NSColor {
        let appearance = try #require(NSAppearance(named: name))
        var out: NSColor?
        appearance.performAsCurrentDrawingAppearance { out = color.usingColorSpace(.sRGB) }
        return try #require(out)
    }

    private func rgb(_ color: NSColor, _ name: NSAppearance.Name) throws -> UInt32 {
        let c = try resolved(color, name)
        func byte(_ v: CGFloat) -> UInt32 { UInt32((v * 255).rounded()) }
        return byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent)
    }

    private func alpha(_ color: NSColor, _ name: NSAppearance.Name) throws -> Double {
        (Double(try resolved(color, name).alphaComponent) * 100).rounded() / 100
    }
}
