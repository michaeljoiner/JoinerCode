import Foundation

/// An sRGB color as Claude Code's theme files take it (`#rrggbb`). A small twin of the terminal's
/// `TerminalRGB`: this module can't see JoinerTerminal, and only needs mixing and contrast.
public struct ThemeColor: Codable, Hashable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) { self.red = red; self.green = green; self.blue = blue }

    /// "#RRGGBB" or "RRGGBB"; nil for anything else.
    public init?(hex: String) {
        var s = Substring(hex.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("#") { s = s.dropFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: UInt8((v >> 16) & 0xFF), green: UInt8((v >> 8) & 0xFF), blue: UInt8(v & 0xFF))
    }

    public var hex: String { String(format: "#%02x%02x%02x", red, green, blue) }

    /// Moves `amount` (0...1) of the way to `other`.
    public func mixed(with other: ThemeColor, _ amount: Double) -> ThemeColor {
        let t = min(1, max(0, amount))
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Double(a) + (Double(b) - Double(a)) * t).rounded()) }
        return ThemeColor(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    /// Straight-line distance in RGB, 0 to about 441: a cheap "do these look alike" check.
    func distance(to other: ThemeColor) -> Double {
        let d = [Double(red) - Double(other.red), Double(green) - Double(other.green), Double(blue) - Double(other.blue)]
        return d.map { $0 * $0 }.reduce(0, +).squareRoot()
    }

    /// WCAG relative luminance.
    public var luminance: Double {
        func lin(_ c: UInt8) -> Double {
            let v = Double(c) / 255
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)
    }

    /// WCAG contrast ratio, 1 to 21.
    public func contrast(with other: ThemeColor) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// This color moved toward `target` in small steps until it has `minimum` contrast on `background`.
    func readable(on background: ThemeColor, toward target: ThemeColor, minimum: Double) -> ThemeColor {
        var c = self
        for _ in 0..<20 where c.contrast(with: background) < minimum { c = c.mixed(with: target, 0.1) }
        return c
    }

    public static let black = ThemeColor(red: 0, green: 0, blue: 0)
    public static let white = ThemeColor(red: 255, green: 255, blue: 255)
}

/// The colors one terminal style draws with, as the Mac app hands them over: the surface, the text,
/// the accent (the cursor) and the six ANSI hues. Everything else in a Claude Code theme grows from these.
public struct ClaudeThemePalette: Codable, Hashable, Sendable {
    public var background: ThemeColor
    public var foreground: ThemeColor
    public var accent: ThemeColor
    public var red: ThemeColor
    public var green: ThemeColor
    public var yellow: ThemeColor
    public var blue: ThemeColor
    public var magenta: ThemeColor
    public var cyan: ThemeColor

    public init(background: ThemeColor, foreground: ThemeColor, accent: ThemeColor, red: ThemeColor, green: ThemeColor,
                yellow: ThemeColor, blue: ThemeColor, magenta: ThemeColor, cyan: ThemeColor) {
        self.background = background; self.foreground = foreground; self.accent = accent
        self.red = red; self.green = green; self.yellow = yellow; self.blue = blue; self.magenta = magenta; self.cyan = cyan
    }

    public var isDark: Bool { background.luminance < 0.2 }

    /// From hex strings; nil when any is malformed. For the built-in defaults.
    init?(_ hexes: [String]) {
        let c = hexes.compactMap(ThemeColor.init(hex:))
        guard c.count == 9 else { return nil }
        self.init(background: c[0], foreground: c[1], accent: c[2], red: c[3], green: c[4], yellow: c[5],
                  blue: c[6], magenta: c[7], cyan: c[8])
    }
}

/// One Claude Code custom theme file: `themes/<slug>.json` in a plugin, `{ name, base, overrides }`.
public struct ClaudeTheme: Hashable, Sendable {
    public var slug: String
    public var name: String
    /// A built-in preset the tokens fall back to: `dark` or `light`.
    public var base: String
    /// Token name to `#rrggbb`.
    public var overrides: [String: String]

    public var json: Data {
        let object: [String: Any] = ["name": name, "base": base, "overrides": overrides]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}

/// Builds Claude Code themes from a terminal palette.
///
/// What 2.1.326 lets a theme color (token names from the binary and code.claude.com/docs terminal-config):
/// the spinner and assistant accent (`claude`), dialog borders (`permission`), the input box border
/// (`promptBorder`, `bashBorder`, `planMode`, `autoAccept`), text shades (`text`, `inactive`, `subtle`),
/// status (`success`, `error`, `warning`), diffs (six `diff*` tokens), the backgrounds behind your
/// messages, `!` and `#` entries, the usage meter, the You and Claude labels, and the eight subagent
/// colors. There is no token for tool names (bold default text), the status line (the command's own
/// colors) or messages from other sessions: their `@name` header is drawn in `cyan_FOR_SUBAGENTS_ONLY`
/// and the collapsed line is dim text. So the peer tint goes on that token, which cyan subagents share.
public enum ClaudeThemeBuilder {
    /// Readable text on the surface (WCAG AA).
    static let textContrast = 4.5
    /// Secondary text, borders and hints.
    static let quietContrast = 3.0

    public static func theme(slug: String, name: String, palette p: ClaudeThemePalette) -> ClaudeTheme {
        let dark = p.isDark
        let bg = p.background, fg = p.foreground
        let lift = dark ? ThemeColor.white : .black
        func text(_ c: ThemeColor) -> ThemeColor { c.readable(on: bg, toward: lift, minimum: textContrast) }
        func quiet(_ c: ThemeColor) -> ThemeColor { c.readable(on: bg, toward: lift, minimum: quietContrast) }
        /// A tint behind text: `c` washed into the surface, then pushed back until the text still reads on it.
        func wash(_ c: ThemeColor, _ amount: Double) -> ThemeColor {
            var w = c.mixed(with: bg, amount)
            for _ in 0..<10 where fg.contrast(with: w) < textContrast + 1 { w = w.mixed(with: bg, 0.25) }
            return w
        }
        func shimmer(_ c: ThemeColor) -> ThemeColor { c.mixed(with: .white, 0.3) }

        let accent = text(p.accent)
        let orange = text(p.red.mixed(with: p.yellow, 0.5))
        let pink = text(p.magenta.mixed(with: p.red, 0.35))
        // Messages from other agents: a soft lavender (or a soft cyan, whichever stands further from
        // the accent), pulled toward the text color so it reads calm but its own.
        let soft = dark ? 0.45 : 0.2
        let peer = [text(p.magenta.mixed(with: fg, soft)), text(p.cyan.mixed(with: fg, soft))]
            .max { $0.distance(to: accent) < $1.distance(to: accent) } ?? accent
        let inactive = quiet(fg.mixed(with: bg, 0.45))
        let border = quiet(fg.mixed(with: bg, 0.6))

        let o: [String: ThemeColor] = [
            "claude": accent, "claudeShimmer": shimmer(accent),
            "claudeBlue_FOR_SYSTEM_SPINNER": text(p.blue), "claudeBlueShimmer_FOR_SYSTEM_SPINNER": shimmer(text(p.blue)),
            "permission": accent, "permissionShimmer": shimmer(accent),
            "suggestion": accent, "remember": text(p.cyan),
            "planMode": text(p.cyan.mixed(with: p.green, 0.5)), "ide": text(p.blue),
            "autoAccept": text(p.magenta), "autoAcceptShimmer": shimmer(text(p.magenta)), "skill": text(p.magenta),
            "merged": text(p.magenta), "effortUltra": text(p.magenta),
            "bashBorder": text(pink),
            "promptBorder": border, "promptBorderShimmer": shimmer(border),
            "text": fg, "inverseText": bg,
            "inactive": inactive, "inactiveShimmer": inactive.mixed(with: fg, 0.4),
            "subtle": fg.mixed(with: bg, 0.75),
            "success": text(p.green), "error": text(p.red), "warning": text(p.yellow), "warningShimmer": shimmer(text(p.yellow)),
            "background": text(p.cyan),
            "diffAdded": wash(p.green, dark ? 0.78 : 0.8), "diffRemoved": wash(p.red, dark ? 0.78 : 0.8),
            "diffAddedDimmed": wash(p.green, 0.9), "diffRemovedDimmed": wash(p.red, 0.9),
            "diffAddedWord": wash(p.green, dark ? 0.55 : 0.6), "diffRemovedWord": wash(p.red, dark ? 0.55 : 0.6),
            // Your messages sit on a soft blue, like a sent chat bubble, kept dark enough that the text reads.
            "userMessageBackground": wash(p.blue, dark ? 0.8 : 0.86), "userMessageBackgroundHover": wash(p.blue, dark ? 0.76 : 0.82),
            "composerSidebarBackground": wash(fg, dark ? 0.93 : 0.96), "selectionBg": wash(accent, dark ? 0.62 : 0.72),
            "bashMessageBackgroundColor": wash(p.magenta, 0.88), "memoryBackgroundColor": wash(p.cyan, 0.88),
            "rate_limit_fill": accent, "rate_limit_empty": accent.mixed(with: bg, 0.75),
            "fastMode": orange, "fastModeShimmer": shimmer(orange),
            "briefLabelYou": text(p.blue), "briefLabelClaude": accent,
            "clawd_body": accent, "clawd_background": bg,
            "red_FOR_SUBAGENTS_ONLY": text(p.red), "blue_FOR_SUBAGENTS_ONLY": text(p.blue),
            "green_FOR_SUBAGENTS_ONLY": text(p.green), "yellow_FOR_SUBAGENTS_ONLY": text(p.yellow),
            "purple_FOR_SUBAGENTS_ONLY": text(p.magenta), "orange_FOR_SUBAGENTS_ONLY": orange,
            "pink_FOR_SUBAGENTS_ONLY": pink, "cyan_FOR_SUBAGENTS_ONLY": peer,
        ]
        return ClaudeTheme(slug: slug, name: name, base: dark ? "dark" : "light", overrides: o.mapValues(\.hex))
    }

    /// Tokens a theme may draw text with, and the contrast each must keep on the surface.
    static let textTokens: [String: Double] = [
        "claude": textContrast, "permission": textContrast, "suggestion": textContrast, "text": textContrast,
        "success": textContrast, "error": textContrast, "warning": textContrast, "inactive": quietContrast,
        "promptBorder": quietContrast, "planMode": textContrast, "autoAccept": textContrast, "bashBorder": textContrast,
        "briefLabelYou": textContrast, "briefLabelClaude": textContrast, "cyan_FOR_SUBAGENTS_ONLY": textContrast,
        "red_FOR_SUBAGENTS_ONLY": textContrast, "blue_FOR_SUBAGENTS_ONLY": textContrast,
        "green_FOR_SUBAGENTS_ONLY": textContrast, "yellow_FOR_SUBAGENTS_ONLY": textContrast,
        "purple_FOR_SUBAGENTS_ONLY": textContrast, "orange_FOR_SUBAGENTS_ONLY": textContrast,
        "pink_FOR_SUBAGENTS_ONLY": textContrast,
    ]
    /// Backgrounds the default text is drawn on.
    static let backgroundTokens = ["userMessageBackground", "userMessageBackgroundHover", "diffAdded", "diffRemoved",
                                   "diffAddedDimmed", "diffRemovedDimmed", "diffAddedWord", "diffRemovedWord",
                                   "bashMessageBackgroundColor", "memoryBackgroundColor", "selectionBg",
                                   "composerSidebarBackground"]

    /// Every token Claude Code 2.1.326 reads from a theme's `overrides` (its dark preset's keys). Unknown
    /// keys are ignored there, so a test holds the builder to this list.
    public static let knownTokens: Set<String> = [
        "autoAccept", "autoAcceptShimmer", "skill", "bashBorder", "claude", "claudeShimmer",
        "claudeBlue_FOR_SYSTEM_SPINNER", "claudeBlueShimmer_FOR_SYSTEM_SPINNER", "permission", "permissionShimmer",
        "planMode", "ide", "promptBorder", "promptBorderShimmer", "text", "inverseText", "inactive", "inactiveShimmer",
        "subtle", "suggestion", "remember", "background", "success", "error", "warning", "merged", "warningShimmer",
        "diffAdded", "diffRemoved", "diffAddedDimmed", "diffRemovedDimmed", "diffAddedWord", "diffRemovedWord",
        "red_FOR_SUBAGENTS_ONLY", "blue_FOR_SUBAGENTS_ONLY", "green_FOR_SUBAGENTS_ONLY", "yellow_FOR_SUBAGENTS_ONLY",
        "purple_FOR_SUBAGENTS_ONLY", "orange_FOR_SUBAGENTS_ONLY", "pink_FOR_SUBAGENTS_ONLY", "cyan_FOR_SUBAGENTS_ONLY",
        "professionalBlue", "chromeYellow", "clawd_body", "clawd_background", "userMessageBackground",
        "userMessageBackgroundHover", "composerSidebarBackground", "selectionBg", "bashMessageBackgroundColor",
        "memoryBackgroundColor", "rate_limit_fill", "rate_limit_empty", "fastMode", "fastModeShimmer", "effortUltra",
        "briefLabelYou", "briefLabelClaude",
        "rainbow_red", "rainbow_orange", "rainbow_yellow", "rainbow_green", "rainbow_blue", "rainbow_indigo",
        "rainbow_violet", "rainbow_red_shimmer", "rainbow_orange_shimmer", "rainbow_yellow_shimmer",
        "rainbow_green_shimmer", "rainbow_blue_shimmer", "rainbow_indigo_shimmer", "rainbow_violet_shimmer",
    ]
}
