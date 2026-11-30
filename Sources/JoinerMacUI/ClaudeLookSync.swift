import AppKit
import Foundation
import Observation
import JoinerTerminal

/// What the Mac app tells new and resumed Claude Code sessions about the look: the terminal style,
/// light or dark, whether the image pane is on, and the app's palette for each style and appearance.
/// Written to `<supportRoot>/claude-look.json`, which `JoinerHarness.ClaudeLook` reads at each launch.
///
/// JoinerMacUI doesn't link JoinerHarness, so this mirrors `ClaudeLook`'s file format (same keys;
/// a color is `{"red","green","blue"}` like `ThemeColor`). `ClaudeLookFileTests` pins the shape.
struct ClaudeLookFile: Codable, Hashable, Sendable {
    struct Color: Codable, Hashable, Sendable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8
        init(_ c: TerminalRGB) { red = c.red; green = c.green; blue = c.blue }
    }

    /// `ClaudeThemePalette`: accent is the palette's cursor, the hues are ANSI 1 to 6.
    struct Palette: Codable, Hashable, Sendable {
        var background, foreground, accent, red, green, yellow, blue, magenta, cyan: Color

        init(_ p: TerminalPalette) {
            func ansi(_ i: Int) -> Color { Color(p.ansi.indices.contains(i) ? p.ansi[i] : p.foreground) }
            background = Color(p.background); foreground = Color(p.foreground); accent = Color(p.cursor)
            red = ansi(1); green = ansi(2); yellow = ansi(3); blue = ansi(4); magenta = ansi(5); cyan = ansi(6)
        }
    }

    var style: String
    var dark: Bool
    var imagePane: Bool
    var palettes: [String: Palette]

    /// The look for this choice of style and appearance, with every style's palettes from `seeds`.
    static func make(preset: TerminalStyle.Preset, dark: Bool, imagePane: Bool, seeds: TerminalThemeSeeds) -> ClaudeLookFile {
        var palettes: [String: Palette] = [:]
        for p in TerminalStyle.Preset.allCases {
            let style = TerminalStyle.preset(p, seeds: seeds)
            for d in [true, false] { palettes["\(p.rawValue)-\(d ? "dark" : "light")"] = Palette(style.palette(dark: d)) }
        }
        return ClaudeLookFile(style: preset.rawValue, dark: dark, imagePane: imagePane, palettes: palettes)
    }

    var encoded: Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? e.encode(self)
    }

    /// Writes atomically, and only when the file doesn't already hold this look. True when it wrote.
    @discardableResult
    func write(to url: URL) -> Bool {
        guard let data = encoded else { return false }
        if let old = try? Data(contentsOf: url), let held = try? JSONDecoder().decode(ClaudeLookFile.self, from: old), held == self {
            return false
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

/// Keeps `claude-look.json` in step with the terminal style, the app's appearance and the image pane
/// setting. Event driven: observation of the style store, a defaults observer for the setting, and
/// key-value observation of the app's appearance. Each change rewrites the file only if it differs.
@MainActor
final class ClaudeLookSync {
    static let shared = ClaudeLookSync()

    /// Settings › Terminal › "Show images beside the agent". On unless turned off.
    nonisolated static let imagePaneKey = "claudeImagePane"
    /// `HarnessPaths.claudeLookURL`.
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/JoinerCode/claude-look.json")
    }

    static func imagePane(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: imagePaneKey) as? Bool ?? true
    }

    private var started = false
    private var defaultsObserver: DefaultsKeysObserver?
    private var appearanceObserver: NSKeyValueObservation?

    func start() {
        guard !started else { return }
        started = true
        defaultsObserver = DefaultsKeysObserver(keys: [Self.imagePaneKey]) { [weak self] in self?.sync() }
        appearanceObserver = NSApp.observe(\.effectiveAppearance) { _, _ in
            Task { @MainActor in ClaudeLookSync.shared.sync() }
        }
        followStyle()
    }

    /// Re-registers after each change to the style or the palettes it is built from.
    private func followStyle() {
        let store = TerminalStyleStore.shared
        withObservationTracking {
            _ = store.choice.preset
            _ = store.seeds
        } onChange: {
            Task { @MainActor in
                ClaudeLookSync.shared.followStyle()
                ClaudeLookSync.shared.sync()
            }
        }
        sync()
    }

    private func sync() {
        let store = TerminalStyleStore.shared
        // What the terminals show: the main window's appearance (the app sets it), else the system's.
        let appearance = (NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible })?.effectiveAppearance ?? NSApp.effectiveAppearance
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) != .aqua
        ClaudeLookFile.make(preset: store.choice.preset, dark: dark, imagePane: Self.imagePane(), seeds: store.seeds)
            .write(to: Self.url)
    }
}
