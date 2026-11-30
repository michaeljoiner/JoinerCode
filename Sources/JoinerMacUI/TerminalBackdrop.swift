import SwiftUI
import JoinerTerminal

/// The color behind an agent's column (the header, the terminal and the message box), so the
/// terminal runs to the column's edges instead of sitting in it as a card: OLED's black, Classic's
/// own background. Glass shows the window through it, so it paints nothing and the column keeps the
/// main pane's shade (the color Glass is drawn in).
enum TerminalBackdrop {
    /// The backdrop for the style in effect; reading it in a body follows style changes.
    @MainActor static var current: Color? { color(for: TerminalStyleStore.shared.style) }

    /// The style's dark background when the style is opaque; nil when it shows the window.
    static func color(for style: TerminalStyle) -> Color? {
        guard let opacity = style.backgroundOpacity, opacity >= 1 else { return nil }
        let bg = style.dark.background
        return Color(.sRGB, red: Double(bg.red) / 255, green: Double(bg.green) / 255, blue: Double(bg.blue) / 255)
    }

    /// Whether a selection shows an agent's column (a project on its Agents page), the only page
    /// drawn on the terminal's color.
    static func showsColumn(_ selection: Selection, page: ProjectPage?) -> Bool {
        guard case .project = selection else { return false }
        return (page ?? .agents) == .agents
    }
}
