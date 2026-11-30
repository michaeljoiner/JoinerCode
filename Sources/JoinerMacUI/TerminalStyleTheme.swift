import AppKit
import SwiftUI
import JoinerTerminal

/// The terminal palettes, grown from the app's Theme: JC's red, green, amber and blue, Apple's
/// system blue and purple for the two hues JC has no token for, JC's terminal text softened for
/// true black, and the content pane's tone for Glass. Installed once, when the terminal pool is
/// first used, so every surface shares the app's colors.
enum TerminalStyleTheme {
    @MainActor static func install() {
        TerminalStyleStore.shared.install(seeds: seeds)
    }

    @MainActor static var seeds: TerminalThemeSeeds {
        let dark = NSAppearance(named: .darkAqua)
        func system(_ c: NSColor) -> TerminalRGB {
            var out = TerminalRGB.white
            dark?.performAsCurrentDrawingAppearance { out = rgb(c) }
            return out
        }
        let seed = TerminalPaletteSeed(
            background: .black,
            // Softer than JC's terminal text, which was set for gray glass, not black.
            foreground: rgb(JC.termText).mixed(with: .black, 0.07),
            red: rgb(JC.red), green: rgb(JC.green), yellow: rgb(JC.amber),
            blue: system(.systemBlue), magenta: system(.systemPurple), cyan: rgb(JC.blue),
            accent: rgb(JC.blue))
        // The main pane's shade over the window glass (GlassParams `.content`).
        let pane = TerminalRGB(red: 10, green: 11, blue: 16)
        return .from(dark: seed, glassBackground: pane)
    }

    static func rgb(_ color: Color) -> TerminalRGB { rgb(NSColor(color)) }

    static func rgb(_ color: NSColor) -> TerminalRGB {
        guard let c = color.usingColorSpace(.sRGB) else { return .white }
        return TerminalRGB(unitRed: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent))
    }
}
