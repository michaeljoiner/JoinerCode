import Foundation

/// The app's own knobs on top of `TerminalStyle`: how much glass shows through and the zoomed font
/// size. Applied to every live surface at once. The rest of the look (font, spacing, colors) is the
/// style the person picked (`TerminalStyleStore`).
public struct TerminalTheme: Sendable, Hashable {
    /// 0...1, what the Glass slider asks for. Styles with their own opacity (Classic, OLED) ignore it.
    public var backgroundAlpha: Double
    /// Points. `nil` keeps the style's own size.
    public var fontSize: Float?

    public init(backgroundAlpha: Double = 0.92, fontSize: Float? = nil) {
        self.backgroundAlpha = backgroundAlpha
        self.fontSize = fontSize
    }

    public static let `default` = TerminalTheme()

    /// The active style's font size, before the app's zoom.
    @MainActor public static var baseFontSize: Float { TerminalEngine.style.fontSize }

    /// The theme currently applied to all surfaces.
    @MainActor public static var current: TerminalTheme { TerminalEngine.theme }

    /// Applies the theme to every live surface and to surfaces created later.
    @MainActor public static func apply(_ theme: TerminalTheme) {
        TerminalEngine.apply(theme)
    }
}
