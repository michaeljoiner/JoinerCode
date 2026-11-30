import Foundation
import GhosttyTerminal

/// An sRGB color with 8-bit channels, as Ghostty's config takes it.
public struct TerminalRGB: Codable, Hashable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red; self.green = green; self.blue = blue
    }

    /// "#RRGGBB" or "RRGGBB"; nil for anything else.
    public init?(hex: String) {
        var s = Substring(hex.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("#") { s = s.dropFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: UInt8((v >> 16) & 0xFF), green: UInt8((v >> 8) & 0xFF), blue: UInt8(v & 0xFF))
    }

    /// From 0...1 components (clamped).
    public init(unitRed red: Double, green: Double, blue: Double) {
        func byte(_ v: Double) -> UInt8 { UInt8((min(1, max(0, v)) * 255).rounded()) }
        self.init(red: byte(red), green: byte(green), blue: byte(blue))
    }

    /// "#rrggbb".
    public var hex: String { String(format: "#%02x%02x%02x", red, green, blue) }

    /// Moves `amount` (0...1) of the way to `other`.
    public func mixed(with other: TerminalRGB, _ amount: Double) -> TerminalRGB {
        let t = min(1, max(0, amount))
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Double(a) + (Double(b) - Double(a)) * t).rounded()) }
        return TerminalRGB(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    /// WCAG relative luminance, 0 (black) to 1 (white).
    public var luminance: Double {
        func lin(_ c: UInt8) -> Double {
            let v = Double(c) / 255
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)
    }

    /// WCAG contrast ratio against `other`, 1 to 21.
    public func contrast(with other: TerminalRGB) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    public static let black = TerminalRGB(red: 0, green: 0, blue: 0)
    public static let white = TerminalRGB(red: 255, green: 255, blue: 255)
}

/// Every color a terminal draws with: the 16 ANSI colors plus the surface's own.
public struct TerminalPalette: Codable, Hashable, Sendable {
    public var background: TerminalRGB
    public var foreground: TerminalRGB
    public var cursor: TerminalRGB
    public var selectionBackground: TerminalRGB
    public var selectionForeground: TerminalRGB?
    /// ANSI 0...15: black, red, green, yellow, blue, magenta, cyan, white, then the bright ones.
    public var ansi: [TerminalRGB]

    public init(background: TerminalRGB, foreground: TerminalRGB, cursor: TerminalRGB,
                selectionBackground: TerminalRGB, selectionForeground: TerminalRGB? = nil, ansi: [TerminalRGB]) {
        self.background = background; self.foreground = foreground; self.cursor = cursor
        self.selectionBackground = selectionBackground; self.selectionForeground = selectionForeground
        self.ansi = ansi
    }

    public var isDark: Bool { background.luminance < 0.2 }

    /// The palette as Ghostty config lines.
    public var configuration: TerminalConfiguration {
        TerminalConfiguration { b in
            b.withBackground(background.hex)
            b.withForeground(foreground.hex)
            b.withCursorColor(cursor.hex)
            b.withCursorText(background.hex)
            b.withSelectionBackground(selectionBackground.hex)
            if let selectionForeground { b.withSelectionForeground(selectionForeground.hex) }
            for (i, c) in ansi.prefix(16).enumerated() { b.withPalette(i, color: c.hex) }
        }
    }
}

/// The handful of colors a palette is grown from: a surface and the six hues. The app builds one
/// from its Theme tokens; `palette(dark:)` derives the rest so every hue stays readable on the
/// background it lands on.
public struct TerminalPaletteSeed: Hashable, Sendable {
    public var background: TerminalRGB
    public var foreground: TerminalRGB
    public var red: TerminalRGB
    public var green: TerminalRGB
    public var yellow: TerminalRGB
    public var blue: TerminalRGB
    public var magenta: TerminalRGB
    public var cyan: TerminalRGB
    /// The cursor and selection tint.
    public var accent: TerminalRGB

    public init(background: TerminalRGB, foreground: TerminalRGB, red: TerminalRGB, green: TerminalRGB,
                yellow: TerminalRGB, blue: TerminalRGB, magenta: TerminalRGB, cyan: TerminalRGB, accent: TerminalRGB) {
        self.background = background; self.foreground = foreground
        self.red = red; self.green = green; self.yellow = yellow; self.blue = blue
        self.magenta = magenta; self.cyan = cyan; self.accent = accent
    }

    var hues: [TerminalRGB] { [red, green, yellow, blue, magenta, cyan] }

    /// Smallest contrast a generated hue keeps against the background (WCAG AA for body text).
    static let minimumContrast = 4.5

    /// The full palette. Dark: hues a touch calmer than the seed and brights lifted toward white,
    /// so nothing glares on black. Light (the seed's background and foreground are swapped in by
    /// the caller): hues pulled toward black until they read on paper.
    public func palette(dark: Bool) -> TerminalPalette {
        let bg = background, fg = foreground
        let normal: [TerminalRGB]
        let bright: [TerminalRGB]
        if dark {
            normal = hues.map { readable($0.mixed(with: bg, 0.12), on: bg, toward: .white) }
            bright = hues.map { readable($0.mixed(with: .white, 0.22), on: bg, toward: .white) }
        } else {
            normal = hues.map { readable($0.mixed(with: .black, 0.32), on: bg, toward: .black) }
            bright = hues.map { readable($0.mixed(with: .black, 0.18), on: bg, toward: .black) }
        }
        // Black and white are the surface's own neutrals, so `ls` and Claude Code's dim gray (bright
        // black) sit in the same family as the text instead of xterm's pure grays.
        let black = dark ? bg.mixed(with: fg, 0.16) : fg.mixed(with: bg, 0.08)
        let white = dark ? fg.mixed(with: bg, 0.12) : bg.mixed(with: fg, 0.18)
        let brightBlack = readable(fg.mixed(with: bg, dark ? 0.48 : 0.45), on: bg, toward: dark ? .white : .black, minimum: 3)
        let brightWhite = dark ? fg.mixed(with: .white, 0.5) : bg.mixed(with: fg, 0.06)
        return TerminalPalette(
            background: bg, foreground: fg,
            cursor: accent,
            selectionBackground: accent.mixed(with: bg, dark ? 0.62 : 0.72),
            selectionForeground: nil,
            ansi: [black] + normal + [white, brightBlack] + bright + [brightWhite]
        )
    }

    /// `color`, moved toward `target` in small steps until it reaches `minimum` contrast on `bg`.
    func readable(_ color: TerminalRGB, on bg: TerminalRGB, toward target: TerminalRGB,
                  minimum: Double = TerminalPaletteSeed.minimumContrast) -> TerminalRGB {
        var c = color
        var steps = 0
        while c.contrast(with: bg) < minimum, steps < 20 {
            c = c.mixed(with: target, 0.1)
            steps += 1
        }
        return c
    }

    /// The same seed for a light surface: `paper` behind, `ink` for text.
    public func onLight(paper: TerminalRGB, ink: TerminalRGB) -> TerminalPaletteSeed {
        var s = self
        s.background = paper; s.foreground = ink
        return s
    }
}
