import Foundation
import GhosttyTerminal

/// How every terminal looks: font, spacing, cursor, a palette for light and one for dark, and how
/// much of the window shows through. A value type built from a `Preset` plus the person's font
/// choices; the engine renders it into Ghostty config and applies it to every surface at once.
public struct TerminalStyle: Codable, Hashable, Sendable {
    public enum Preset: String, Codable, CaseIterable, Identifiable, Sendable {
        /// A traditional terminal: Ghostty's own colors, standard spacing.
        case classic
        /// True black, generous spacing, softer text, the app's accents.
        case oled
        /// The app's palette over the window's glass.
        case glass

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .classic: "Classic"
            case .oled: "OLED"
            case .glass: "Glass"
            }
        }

        public var summary: String {
            switch self {
            case .classic: "Ghostty's colors on a solid background, standard spacing."
            case .oled: "True black, roomy lines and the app's colors. Calm for long reads."
            case .glass: "The app's colors over the window glass. Follows the Glass slider."
            }
        }
    }

    public enum Cursor: String, Codable, CaseIterable, Sendable {
        case block, bar, underline
        var ghostty: TerminalCursorStyle {
            switch self {
            case .block: .block
            case .bar: .bar
            case .underline: .underline
            }
        }
    }

    public var preset: Preset
    /// A font family name; nil uses `TerminalFonts.defaultFamily` (SF Mono where installed).
    public var fontFamily: String?
    public var fontSize: Float
    /// OpenType features, Ghostty syntax (`-calt`, `ss01`).
    public var fontFeatures: [String]
    /// Extra line height in percent of the font's own (0 keeps the font's).
    public var lineHeight: Int
    public var paddingX: Int
    public var paddingY: Int
    public var cursor: Cursor
    public var cursorBlink: Bool
    public var light: TerminalPalette
    public var dark: TerminalPalette
    /// 0...1. Nil follows the window's Glass slider.
    public var backgroundOpacity: Double?

    public init(preset: Preset, fontFamily: String? = nil, fontSize: Float, fontFeatures: [String] = [],
                lineHeight: Int = 0, paddingX: Int, paddingY: Int, cursor: Cursor = .block, cursorBlink: Bool = true,
                light: TerminalPalette, dark: TerminalPalette, backgroundOpacity: Double?) {
        self.preset = preset; self.fontFamily = fontFamily; self.fontSize = fontSize; self.fontFeatures = fontFeatures
        self.lineHeight = lineHeight; self.paddingX = paddingX; self.paddingY = paddingY
        self.cursor = cursor; self.cursorBlink = cursorBlink
        self.light = light; self.dark = dark; self.backgroundOpacity = backgroundOpacity
    }

    public func palette(dark isDark: Bool) -> TerminalPalette { isDark ? dark : light }

    // MARK: Ghostty config

    /// Font, spacing, cursor and opacity as Ghostty config. `fontSize` is the size after the app's
    /// zoom; `glassOpacity` is what the Glass slider asks for, used when the style follows it.
    public func configuration(fontSize size: Float, glassOpacity: Double, defaultFamily: String?) -> TerminalConfiguration {
        TerminalConfiguration { b in
            // Both lists are repeatable in Ghostty: an empty value drops what the user's config set.
            let family = fontFamily ?? defaultFamily
            if let family {
                b.withCustom("font-family", "\"\"")
                b.withFontFamily(family)
            }
            b.withCustom("font-feature", "\"\"")
            for f in features(family: family) { b.withCustom("font-feature", f) }
            b.withFontSize(size)
            b.withCustom("adjust-cell-height", "\(lineHeight)%")
            b.withWindowPaddingX(paddingX)
            b.withWindowPaddingY(paddingY)
            b.withCustom("window-padding-balance", preset == .classic ? "false" : "true")
            b.withCursorStyle(cursor.ghostty)
            b.withCursorStyleBlink(cursorBlink)
            b.withBackgroundOpacity(min(1, max(0, backgroundOpacity ?? glassOpacity)))
        }
    }

    /// The colors, light and dark, for the controller's color-scheme switch.
    public var theme: GhosttyTerminal.TerminalTheme {
        GhosttyTerminal.TerminalTheme(light: light.configuration, dark: dark.configuration)
    }

    // MARK: Presets

    /// The preset with its own defaults, colored from `seeds`.
    public static func preset(_ p: Preset, seeds: TerminalThemeSeeds = .standard) -> TerminalStyle {
        switch p {
        case .classic:
            TerminalStyle(preset: .classic, fontSize: 13, paddingX: 6, paddingY: 4,
                          light: .classicLight, dark: .classicDark, backgroundOpacity: 1)
        case .oled:
            TerminalStyle(preset: .oled, fontSize: 14, lineHeight: 22, paddingX: 22, paddingY: 16,
                          cursor: .bar, cursorBlink: false,
                          light: seeds.paper.palette(dark: false), dark: seeds.oled.palette(dark: true),
                          // Clear: the window paints the black under it, at the Glass slider's
                          // opacity, so terminal, header, message box and sidebar match.
                          backgroundOpacity: 0)
        case .glass:
            TerminalStyle(preset: .glass, fontSize: 13.5, lineHeight: 12, paddingX: 14, paddingY: 10,
                          cursor: .bar, cursorBlink: false,
                          light: seeds.glassLight.palette(dark: false), dark: seeds.glass.palette(dark: true),
                          backgroundOpacity: nil)
        }
    }

    /// The one style the app offers. Classic and Glass remain only so older saved choices decode.
    public static let defaultPreset: Preset = .oled
}

/// The seeds the app's Theme hands over, one per surface the presets draw on.
public struct TerminalThemeSeeds: Hashable, Sendable {
    /// OLED dark: true black.
    public var oled: TerminalPaletteSeed
    /// OLED light: plain paper.
    public var paper: TerminalPaletteSeed
    /// Glass dark: the content pane's tone, shown through by the slider.
    public var glass: TerminalPaletteSeed
    public var glassLight: TerminalPaletteSeed

    public init(oled: TerminalPaletteSeed, paper: TerminalPaletteSeed, glass: TerminalPaletteSeed, glassLight: TerminalPaletteSeed) {
        self.oled = oled; self.paper = paper; self.glass = glass; self.glassLight = glassLight
    }

    /// Used until the app installs its own (`TerminalStyleStore.install(seeds:)`): Apple's dark
    /// system colors, which the app's Theme tokens are built on.
    public static let standard: TerminalThemeSeeds = {
        func c(_ hex: String) -> TerminalRGB { TerminalRGB(hex: hex) ?? .white }
        let dark = TerminalPaletteSeed(
            background: c("#000000"), foreground: c("#d6d6db"),
            red: c("#ff453a"), green: c("#30d158"), yellow: c("#ffb340"), blue: c("#0a84ff"),
            magenta: c("#bf5af2"), cyan: c("#64d2ff"), accent: c("#64d2ff"))
        return from(dark: dark, glassBackground: c("#0a0b10"))
    }()

    /// Builds all four from one dark seed: OLED on black, paper for light, Glass on `glassBackground`.
    public static func from(dark: TerminalPaletteSeed, glassBackground: TerminalRGB) -> TerminalThemeSeeds {
        var glass = dark
        glass.background = glassBackground
        let paper = dark.onLight(paper: TerminalRGB(hex: "#ffffff") ?? .white, ink: TerminalRGB(hex: "#1d1d1f") ?? .black)
        let glassLight = dark.onLight(paper: TerminalRGB(hex: "#f5f5f7") ?? .white, ink: TerminalRGB(hex: "#1d1d1f") ?? .black)
        return TerminalThemeSeeds(oled: dark, paper: paper, glass: glass, glassLight: glassLight)
    }
}

extension TerminalPalette {
    private static func rgb(_ hexes: [String]) -> [TerminalRGB] { hexes.map { TerminalRGB(hex: $0) ?? .white } }

    /// Ghostty's default dark look (its built-in background with the Tomorrow Night colors).
    static let classicDark = TerminalPalette(
        background: TerminalRGB(hex: "#282c34") ?? .black, foreground: TerminalRGB(hex: "#ffffff") ?? .white,
        cursor: TerminalRGB(hex: "#c5c8c6") ?? .white, selectionBackground: TerminalRGB(hex: "#4f5b66") ?? .black,
        ansi: rgb(["#1d1f21", "#cc6666", "#b5bd68", "#f0c674", "#81a2be", "#b294bb", "#8abeb7", "#c5c8c6",
                   "#666666", "#d54e53", "#b9ca4a", "#e7c547", "#7aa6da", "#c397d8", "#70c0b1", "#eaeaea"]))

    /// The light twin (Tomorrow).
    static let classicLight = TerminalPalette(
        background: TerminalRGB(hex: "#ffffff") ?? .white, foreground: TerminalRGB(hex: "#1d1f21") ?? .black,
        cursor: TerminalRGB(hex: "#4d4d4c") ?? .black, selectionBackground: TerminalRGB(hex: "#d6d6d6") ?? .white,
        ansi: rgb(["#1d1f21", "#c82829", "#718c00", "#b58900", "#4271ae", "#8959a8", "#3e999f", "#8e908c",
                   "#4d4d4c", "#d7262e", "#5f7500", "#9c7700", "#2f5f9e", "#7a4d99", "#2f878c", "#6e706c"]))
}
