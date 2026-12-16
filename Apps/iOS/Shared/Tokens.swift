import SwiftUI
import UIKit

/// Quiet Inbox design tokens, shared by the app and the widget
/// extension. The only place in the iPhone app that spells a color value; `JC` in `Palette.swift`
/// aliases these.
///
/// Colors are dynamic: one value serves light and dark. The app is pinned dark for now, so it reads
/// the dark column. Type and metrics are the phone column.
enum QI {
    /// A light and a dark sRGB value, as 0xRRGGBB.
    struct Pair: Sendable, Equatable {
        let light: UInt32
        let dark: UInt32
        init(_ light: UInt32, _ dark: UInt32) { self.light = light; self.dark = dark }
    }

    /// The hex values of 5.1.1.
    enum Hex {
        static let bg = Pair(0xFFFFFF, 0x1C1C1E)
        static let sidebar = Pair(0xF5F5F7, 0x161618)
        static let panel = Pair(0xFAFAFB, 0x232325)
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
        static let selection = Pair(0xE8E8ED, 0x2C2C2E)
        static let inset = Pair(0xF0F0F3, 0x141416)
        static let coordinator = Pair(0x7A5AF8, 0xA78BFA)
    }

    /// Opacities of the derived fills (light, dark).
    enum Alpha {
        static let hover: (light: CGFloat, dark: CGFloat) = (0.05, 0.06)
        static let control: (light: CGFloat, dark: CGFloat) = (0.07, 0.08)
        static let attentionHalo: CGFloat = 0.25
        static let diffBg: CGFloat = 0.14
    }

    // MARK: Colors (5.1.1)

    /// Content background, Reader.
    static let bg = dyn(Hex.bg)
    /// The tab bar and the list background.
    static let sidebar = dyn(Hex.sidebar)
    /// Cards, composer, code blocks, popovers.
    static let panel = dyn(Hex.panel)
    /// Hairlines and 1 px borders.
    static let separator = dyn(Hex.separator)
    /// Primary text.
    static let text = dyn(Hex.text)
    /// Secondary text, icons, the done check.
    static let textMuted = dyn(Hex.textMuted)
    /// The single accent: selection, focus, links, the working spinner, the selected tab, primary
    /// buttons that don't answer something.
    static let accent = dyn(Hex.accent)
    /// Text on an accent fill.
    static let onAccent = dyn(Hex.onAccent)
    /// Needs you: dot, badge, chip border, the primary button on a card.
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
    static let selection = dyn(Hex.selection)
    /// Row hover or press: `text` at 5% (light) or 6% (dark).
    static let hover = dyn(Hex.text, alpha: Alpha.hover)
    /// Resting fill of quiet buttons and fields: `text` at 7% or 8%.
    static let control = dyn(Hex.text, alpha: Alpha.control)
    /// Wells: input wells inside a panel.
    static let inset = dyn(Hex.inset)
    /// The 3 pt ring around the needs-you dot.
    static let attentionHalo = dyn(Hex.attention, alpha: (Alpha.attentionHalo, Alpha.attentionHalo))
    /// Added lines in Changes.
    static let diffAddBg = dyn(Hex.done, alpha: (Alpha.diffBg, Alpha.diffBg))
    /// Removed lines in Changes.
    static let diffRemoveBg = dyn(Hex.error, alpha: (Alpha.diffBg, Alpha.diffBg))
    /// The coordinator's glyph. Identity, not status.
    static let coordinator = dyn(Hex.coordinator)

    /// A color that follows the trait collection it is drawn in.
    static func dyn(_ pair: Pair, alpha: (light: CGFloat, dark: CGFloat) = (1, 1)) -> Color {
        let light = srgb(pair.light, alpha: alpha.light)
        let dark = srgb(pair.dark, alpha: alpha.dark)
        return Color(uiColor: UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light })
    }

    static func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    // MARK: Type (5.1.2, iOS)

    /// SF Pro and SF Mono. Titles use the system navigation bar's.
    enum Typo {
        /// Point sizes at the default Dynamic Type size.
        enum Size {
            static let row: CGFloat = 16
            static let rowStrong: CGFloat = 16
            static let secondary: CGFloat = 13
            static let section: CGFloat = 12
            static let readerBody: CGFloat = 15
            static let code: CGFloat = 12
            static let chip: CGFloat = 12
            static let button: CGFloat = 16
            static let badge: CGFloat = 11
        }

        static var row: Font { .system(size: Size.row) }
        /// Project names, card titles.
        static var rowStrong: Font { .system(size: Size.rowStrong, weight: .semibold) }
        /// Subtitles and meta.
        static var secondary: Font { .system(size: Size.secondary) }
        /// List section labels. Written in sentence case; apply `.textCase(.uppercase)`.
        static var section: Font { .system(size: Size.section, weight: .semibold) }
        /// Reader prose, scaled by Dynamic Type, in SF Pro or New York (Settings > Reading).
        /// Line height `readerLineHeight`.
        static func readerBody(serif: Bool = false) -> Font {
            scaled(Size.readerBody, design: serif ? .serif : .default, style: .body)
        }
        static let readerLineHeight: CGFloat = 1.5
        /// Code blocks, tool lines, diffs, scaled by Dynamic Type.
        static var code: Font { scaled(Size.code, design: .monospaced, style: .body) }
        /// Chips, with tabular figures.
        static var chip: Font { .system(size: Size.chip).monospacedDigit() }
        static var button: Font { .system(size: Size.button, weight: .semibold) }
        static var badge: Font { .system(size: Size.badge, weight: .bold) }

        /// A system font of `size` at the default Dynamic Type size, scaled like `style`.
        static func scaled(_ size: CGFloat, design: UIFontDescriptor.SystemDesign, style: UIFont.TextStyle) -> Font {
            let base = UIFont.systemFont(ofSize: size)
            let font = base.fontDescriptor.withDesign(design).map { UIFont(descriptor: $0, size: size) } ?? base
            return Font(UIFontMetrics(forTextStyle: style).scaledFont(for: font))
        }
    }

    // MARK: Metrics (5.1.3, phone)

    enum Metric {
        static let rowHeight: CGFloat = 56
        /// Full-width rows with hairline separators.
        static let radiusRow: CGFloat = 0
        static let radiusButton: CGFloat = 10
        static let radiusCard: CGFloat = 12
        static let radiusComposer: CGFloat = 12
        /// The project icon.
        static let radiusTile: CGFloat = 6
        /// Chips and badges.
        static let radiusPill: CGFloat = 999
        static let space1: CGFloat = 4
        static let space2: CGFloat = 8
        static let space3: CGFloat = 12
        static let space4: CGFloat = 16
        static let space5: CGFloat = 24
        /// The project icon.
        static let tile: CGFloat = 22
        /// Harness and coordinator glyphs.
        static let glyph: CGFloat = 18
        static let markDot: CGFloat = 8
        /// The ring around the dot when it means needs you.
        static let markHalo: CGFloat = 3
        static let markSpinner: CGFloat = 12
        static let markSpinnerStroke: CGFloat = 1.6
        /// The spinner's track is `accent` at this opacity; its head is `accent`.
        static let markSpinnerTrackOpacity: CGFloat = 0.3
        /// A done row, whole.
        static let doneOpacity: CGFloat = 0.62
        static let buttonHeight: CGFloat = 44
        /// The Reader runs full width with this side padding.
        static let readerSidePadding: CGFloat = 16
        static let cardPaddingVertical: CGFloat = 12
        static let cardPaddingHorizontal: CGFloat = 14

        /// One device pixel at `scale` (read `displayScale` from the environment).
        static func hairline(scale: CGFloat) -> CGFloat { 1 / max(scale, 1) }
    }
}
