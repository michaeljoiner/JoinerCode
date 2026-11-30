import Foundation

/// How JoinerCode dresses the Claude Code sessions it starts: a theme per terminal style and
/// appearance, the one the app shows now, and whether the image pane is on.
///
/// The Mac app writes it to `HarnessPaths.claudeLookURL` when the person changes the terminal style,
/// the appearance or the setting; each launch reads it. Claude Code 2.1.326 reads plugin themes and the
/// `theme` setting once at startup (rewriting either in a running session changes nothing, tested
/// live), so a change shows in sessions started or resumed after it.
public struct ClaudeLook: Codable, Hashable, Sendable {
    /// The terminal style preset: `oled`, `classic` or `glass`.
    public var style: String
    /// Whether the app is in dark appearance.
    public var dark: Bool
    /// Show the newest picture of the session in a pane beside the conversation.
    public var imagePane: Bool
    /// The app's colors per theme slug (`oled-dark`, `classic-light`, ...). Missing ones use `defaults`.
    public var palettes: [String: ClaudeThemePalette]

    public init(style: String = "oled", dark: Bool = true, imagePane: Bool = true, palettes: [String: ClaudeThemePalette] = [:]) {
        self.style = style; self.dark = dark; self.imagePane = imagePane; self.palettes = palettes
    }

    /// Every field is optional on disk, so an older or partial file still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        style = try c.decodeIfPresent(String.self, forKey: .style) ?? "oled"
        dark = try c.decodeIfPresent(Bool.self, forKey: .dark) ?? true
        imagePane = try c.decodeIfPresent(Bool.self, forKey: .imagePane) ?? true
        palettes = try c.decodeIfPresent([String: ClaudeThemePalette].self, forKey: .palettes) ?? [:]
    }

    public static let styles = ["oled", "classic", "glass"]
    static let titles = ["oled": "OLED", "classic": "Classic", "glass": "Glass"]

    public static func slug(style: String, dark: Bool) -> String { "\(style)-\(dark ? "dark" : "light")" }

    /// The theme this launch selects, or the default style's when `style` is unknown.
    public var activeSlug: String {
        Self.slug(style: Self.styles.contains(style) ? style : "oled", dark: dark)
    }

    /// The `theme` setting value that selects `activeSlug` from the JoinerCode plugin.
    public var themeSetting: String { "custom:\(SessionIntegration.claudePluginName):\(activeSlug)" }

    /// One theme per style and appearance, from the app's palettes or the built-in ones.
    public var themes: [ClaudeTheme] {
        Self.styles.flatMap { style in
            [true, false].compactMap { dark -> ClaudeTheme? in
                let slug = Self.slug(style: style, dark: dark)
                guard let palette = palettes[slug] ?? Self.defaults[slug] else { return nil }
                let name = "JoinerCode \(Self.titles[style] ?? style) \(dark ? "Dark" : "Light")"
                return ClaudeThemeBuilder.theme(slug: slug, name: name, palette: palette)
            }
        }
    }

    /// The saved look, or the defaults (OLED, dark, image pane on) when there is none or it is unreadable.
    public static func load(from url: URL) -> ClaudeLook {
        guard let data = try? Data(contentsOf: url), let look = try? JSONDecoder().decode(ClaudeLook.self, from: data) else {
            return ClaudeLook()
        }
        return look
    }

    public func save(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(self).write(to: url, options: .atomic)
    }

    /// The terminal presets' colors before the app hands over its own: the same seeds
    /// `TerminalThemeSeeds.standard` and the Classic palettes use. Order: background, foreground,
    /// accent, red, green, yellow, blue, magenta, cyan.
    static let defaults: [String: ClaudeThemePalette] = {
        let hues = ["#ff453a", "#30d158", "#ffb340", "#0a84ff", "#bf5af2", "#64d2ff"]
        let table: [String: [String]] = [
            "oled-dark": ["#000000", "#d6d6db", "#64d2ff"] + hues,
            "oled-light": ["#ffffff", "#1d1d1f", "#64d2ff"] + hues,
            "glass-dark": ["#0a0b10", "#d6d6db", "#64d2ff"] + hues,
            "glass-light": ["#f5f5f7", "#1d1d1f", "#64d2ff"] + hues,
            "classic-dark": ["#282c34", "#ffffff", "#d77757", "#cc6666", "#b5bd68", "#f0c674", "#81a2be", "#b294bb", "#8abeb7"],
            "classic-light": ["#ffffff", "#1d1f21", "#d77757", "#c82829", "#718c00", "#b58900", "#4271ae", "#8959a8", "#3e999f"],
        ]
        return table.compactMapValues(ClaudeThemePalette.init)
    }()
}
