import SwiftUI
import AppKit

/// Quiet Inbox design tokens. The only place in JoinerMacUI
/// that spells a color value; `JC` in `Theme.swift` aliases these.
///
/// Colors are dynamic: one value serves light and dark. Nothing switches the appearance yet, so the
/// app (pinned dark) reads the dark column; the light values are here for a later light-mode pass.
/// Type and metric values are the desktop column, in points before the app's zoom: fonts go through
/// `JC.ui` and `JC.mono`, layout figures through `JC.z`.
enum QI {
    /// A light and a dark sRGB value, as 0xRRGGBB.
    struct Pair: Sendable, Equatable {
        let light: UInt32
        let dark: UInt32
        init(_ light: UInt32, _ dark: UInt32) { self.light = light; self.dark = dark }
    }

    /// The hex values of 5.1.1. Pinned by `TokensTests`. Dark mode is one pure black surface: `bg`
    /// and `sidebar` are black (the window paints it, at the Glass slider's opacity), and cards,
    /// fields and selected rows are small lifts on it.
    enum Hex {
        static let bg = Pair(0xFFFFFF, 0x000000)
        static let sidebar = Pair(0xF5F5F7, 0x000000)
        static let panel = Pair(0xFAFAFB, 0x161618)
        static let separator = Pair(0xE5E5EA, 0x2C2C2E)
        static let text = Pair(0x1D1D1F, 0xF5F5F7)
        static let textMuted = Pair(0x6E6E73, 0x98989D)
        static let accent = Pair(0x0A7AFF, 0x4DA3FF)
        static let onAccent = Pair(0xFFFFFF, 0x0B0B0F)
        static let attention = Pair(0xFF9F0A, 0xFFB340)
        static let onAttention = Pair(0x1D1D1F, 0x1D1D1F)
        static let attentionText = Pair(0xA85A00, 0xFFB340)
        static let error = Pair(0xE5484D, 0xFF6369)
        static let errorText = Pair(0xC62A2F, 0xFF6369)
        static let done = Pair(0x30A46C, 0x4CC38A)
        static let inset = Pair(0xF0F0F3, 0x0E0E10)
        static let coordinator = Pair(0x7A5AF8, 0xA78BFA)
        /// Your messages in the Reader: the system blue of a sent iMessage.
        static let ownerBubble = Pair(0x007AFF, 0x0A84FF)
        static let onOwnerBubble = Pair(0xFFFFFF, 0xFFFFFF)
    }

    /// Opacities of the derived fills (light, dark).
    enum Alpha {
        static let hover: (light: CGFloat, dark: CGFloat) = (0.05, 0.06)
        static let control: (light: CGFloat, dark: CGFloat) = (0.07, 0.08)
        /// Selected rows: see-through, so they follow the Glass slider; a solid fill stood out as a slab.
        static let selection: (light: CGFloat, dark: CGFloat) = (0.10, 0.14)
        static let attentionHalo: CGFloat = 0.25
        static let diffBg: CGFloat = 0.14
    }

    // MARK: Colors (5.1.1)

    /// Content background, Reader.
    static let bg = dyn(Hex.bg)
    /// Sidebar.
    static let sidebar = dyn(Hex.sidebar)
    /// Cards, composer, code blocks, popovers.
    static let panel = dyn(Hex.panel)
    /// Hairlines and 1 px borders.
    static let separator = dyn(Hex.separator)
    /// Primary text.
    static let text = dyn(Hex.text)
    /// Secondary text, icons, the done check.
    static let textMuted = dyn(Hex.textMuted)
    /// The single accent: selection, focus, links, the working spinner, primary buttons that don't answer.
    static let accent = dyn(Hex.accent)
    /// Text on an accent fill.
    static let onAccent = dyn(Hex.onAccent)
    /// Needs you: dot, badge, header chip border, the primary button on a card.
    static let attention = dyn(Hex.attention)
    /// Text on an attention fill.
    static let onAttention = dyn(Hex.onAttention)
    /// Attention-colored text on `bg`.
    static let attentionText = dyn(Hex.attentionText)
    /// Failures: dot, failed chip, failing PR, destructive items.
    static let error = dyn(Hex.error)
    /// Error-colored text on `bg`.
    static let errorText = dyn(Hex.errorText)
    /// Passed marks inside tool lines, diff additions. Not used in lists.
    static let done = dyn(Hex.done)
    /// Selected row background.
    static let selection = dyn(Hex.text, alpha: Alpha.selection)
    /// Row hover: `text` at 5% (light) or 6% (dark).
    static let hover = dyn(Hex.text, alpha: Alpha.hover)
    /// Resting fill of quiet buttons and fields: `text` at 7% or 8%.
    static let control = dyn(Hex.text, alpha: Alpha.control)
    /// Wells: the terminal gutter, input wells inside a panel.
    static let inset = dyn(Hex.inset)
    /// The 3 px ring around the needs-you dot.
    static let attentionHalo = dyn(Hex.attention, alpha: (Alpha.attentionHalo, Alpha.attentionHalo))
    /// Added lines in Changes.
    static let diffAddBg = dyn(Hex.done, alpha: (Alpha.diffBg, Alpha.diffBg))
    /// Removed lines in Changes.
    static let diffRemoveBg = dyn(Hex.error, alpha: (Alpha.diffBg, Alpha.diffBg))
    /// The coordinator's glyph. Identity, not status.
    static let coordinator = dyn(Hex.coordinator)
    /// Fill of your messages in the Reader, and the text on it.
    static let ownerBubble = dyn(Hex.ownerBubble)
    static let onOwnerBubble = dyn(Hex.onOwnerBubble)

    /// A color that follows the appearance it is drawn in.
    static func dyn(_ pair: Pair, alpha: (light: CGFloat, dark: CGFloat) = (1, 1)) -> Color {
        Color(nsColor: nsColor(pair, alpha: alpha))
    }

    static func nsColor(_ pair: Pair, alpha: (light: CGFloat, dark: CGFloat) = (1, 1)) -> NSColor {
        let light = srgb(pair.light, alpha: alpha.light)
        let dark = srgb(pair.dark, alpha: alpha.dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    static func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    // MARK: Type (5.1.2, desktop)

    enum Typo {
        /// Point sizes before the zoom.
        enum Size {
            static let row: CGFloat = 13
            static let rowStrong: CGFloat = 13
            static let secondary: CGFloat = 11.5
            static let section: CGFloat = 10.5
            static let readerBody: CGFloat = 15
            static let code: CGFloat = 12
            static let chip: CGFloat = 11
            static let button: CGFloat = 12
            static let badge: CGFloat = 10.5
            static let title: CGFloat = 15
        }

        /// Rows.
        @MainActor static var row: Font { JC.ui(Size.row) }
        /// Project names, the header title, card titles.
        @MainActor static var rowStrong: Font { JC.ui(Size.rowStrong, weight: .semibold) }
        /// Subtitles, footer, meta.
        @MainActor static var secondary: Font { JC.ui(Size.secondary) }
        /// List section labels. Written in sentence case; apply `.textCase(.uppercase)` and
        /// `.tracking(QI.Typo.sectionTracking)`.
        @MainActor static var section: Font { JC.ui(Size.section, weight: .semibold) }
        /// The section label's letter spacing: 0.07 em at the current zoom.
        @MainActor static var sectionTracking: CGFloat { Size.section * 0.07 * UIScale.shared.factor }
        /// Reader prose. Line height `readerLineHeight`, column at most `Metric.readerMaxWidth`.
        @MainActor static var readerBody: Font { JC.ui(Size.readerBody) }
        static let readerLineHeight: CGFloat = 1.55
        /// Code blocks, tool lines, diffs, key hints.
        @MainActor static var code: Font { JC.mono(Size.code) }
        /// Chips, with tabular figures.
        @MainActor static var chip: Font { JC.ui(Size.chip).monospacedDigit() }
        @MainActor static var button: Font { JC.ui(Size.button, weight: .semibold) }
        @MainActor static var badge: Font { JC.ui(Size.badge, weight: .bold) }
        /// Sheets and popovers.
        @MainActor static var title: Font { JC.ui(Size.title, weight: .semibold) }
    }

    // MARK: Metrics (5.1.3, desktop)

    /// Points before the zoom: pass through `JC.z`.
    enum Metric {
        static let rowHeight: CGFloat = 28
        static let headerHeight: CGFloat = 44
        static let sidebarWidth: CGFloat = 240
        static let radiusRow: CGFloat = 6
        static let radiusButton: CGFloat = 7
        static let radiusCard: CGFloat = 8
        static let radiusComposer: CGFloat = 12
        /// Your messages in the Reader.
        static let radiusBubble: CGFloat = 18
        /// The project icon.
        static let radiusTile: CGFloat = 5
        /// Popovers and sheets.
        static let radiusSheet: CGFloat = 12
        /// Chips and badges.
        static let radiusPill: CGFloat = 999
        static let space1: CGFloat = 4
        static let space2: CGFloat = 8
        static let space3: CGFloat = 12
        static let space4: CGFloat = 16
        static let space5: CGFloat = 24
        /// The project icon.
        static let tile: CGFloat = 18
        /// Harness and coordinator glyphs.
        static let glyph: CGFloat = 14
        static let markDot: CGFloat = 8
        /// The ring around the dot when it means needs you.
        static let markHalo: CGFloat = 3
        static let markSpinner: CGFloat = 11
        static let markSpinnerStroke: CGFloat = 1.6
        /// The spinner's track is `accent` at this opacity; its head is `accent`.
        static let markSpinnerTrackOpacity: CGFloat = 0.3
        /// A done row, whole.
        static let doneOpacity: CGFloat = 0.62
        static let buttonHeight: CGFloat = 26
        static let readerMaxWidth: CGFloat = 640
        static let cardPaddingVertical: CGFloat = 12
        static let cardPaddingHorizontal: CGFloat = 14

        /// One device pixel at `scale` (read `displayScale` from the environment in a view).
        static func hairline(scale: CGFloat) -> CGFloat { 1 / max(scale, 1) }
        /// One device pixel on the main screen.
        @MainActor static var hairline: CGFloat { hairline(scale: NSScreen.main?.backingScaleFactor ?? 2) }
    }
}
