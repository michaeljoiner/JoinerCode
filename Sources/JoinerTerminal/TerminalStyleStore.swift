import AppKit
import CoreText
import Foundation
import Observation

/// What the person picked: a preset and, optionally, their own font and size on top of it. This is
/// all that's saved; the palettes are rebuilt from the app's Theme on every launch.
public struct TerminalStyleChoice: Codable, Hashable, Sendable {
    public var preset: TerminalStyle.Preset
    public var fontFamily: String?
    public var fontSize: Float?

    public init(preset: TerminalStyle.Preset = TerminalStyle.defaultPreset, fontFamily: String? = nil, fontSize: Float? = nil) {
        self.preset = preset; self.fontFamily = fontFamily; self.fontSize = fontSize
    }

    /// An unknown preset (saved by a newer build) falls back to the default instead of failing.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decodeIfPresent(String.self, forKey: .preset) ?? ""
        preset = TerminalStyle.Preset(rawValue: raw) ?? TerminalStyle.defaultPreset
        fontFamily = try c.decodeIfPresent(String.self, forKey: .fontFamily)
        fontSize = try c.decodeIfPresent(Float.self, forKey: .fontSize).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// The style this choice describes.
    public func style(seeds: TerminalThemeSeeds) -> TerminalStyle {
        var s = TerminalStyle.preset(preset, seeds: seeds)
        if let fontFamily, !fontFamily.isEmpty { s.fontFamily = fontFamily }
        if let fontSize { s.fontSize = TerminalStyleChoice.clampSize(fontSize) }
        return s
    }

    public static let sizeRange: ClosedRange<Float> = 9...28
    static func clampSize(_ v: Float) -> Float { min(sizeRange.upperBound, max(sizeRange.lowerBound, v.rounded())) }

    /// Reads a saved choice; anything missing or unreadable is the default.
    public static func decode(_ data: Data?) -> TerminalStyleChoice {
        guard let data, let c = try? JSONDecoder().decode(TerminalStyleChoice.self, from: data) else { return TerminalStyleChoice() }
        return c
    }

    public var encoded: Data? { try? JSONEncoder().encode(self) }
}

/// The terminal look every surface shares. Settings and the View menu change it here; each change
/// is saved and applied to every live surface at once.
@MainActor @Observable
public final class TerminalStyleStore {
    public static let shared = TerminalStyleStore()
    public nonisolated static let defaultsKey = "terminalStyle"

    public private(set) var choice: TerminalStyleChoice
    public private(set) var seeds: TerminalThemeSeeds = .standard
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        // Before any surface or font list asks for a family: the bundled fonts must already resolve.
        BundledFonts.registerAppFonts()
        self.defaults = defaults
        choice = TerminalStyleChoice.decode(defaults.data(forKey: Self.defaultsKey))
    }

    /// The style in effect.
    public var style: TerminalStyle { choice.style(seeds: seeds) }

    public func select(_ preset: TerminalStyle.Preset) {
        update { $0.preset = preset }
    }

    /// Nil goes back to the preset's font.
    public func setFontFamily(_ family: String?) {
        update { $0.fontFamily = family }
    }

    /// Nil goes back to the preset's size.
    public func setFontSize(_ size: Float?) {
        update { $0.fontSize = size.map(TerminalStyleChoice.clampSize) }
    }

    /// The app's Theme colors. Call once at launch, before or after the first terminal.
    public func install(seeds: TerminalThemeSeeds) {
        guard seeds != self.seeds else { return }
        self.seeds = seeds
        TerminalEngine.apply(style: style)
    }

    private func update(_ change: (inout TerminalStyleChoice) -> Void) {
        var next = choice
        change(&next)
        guard next != choice else { return }
        choice = next
        if let data = next.encoded { defaults.set(data, forKey: Self.defaultsKey) }
        TerminalEngine.apply(style: style)
    }
}

/// Installed fonts a terminal can use.
@MainActor
public enum TerminalFonts {
    /// SF Mono: the installed family when there is one (from Apple's developer fonts), otherwise
    /// the system's own copy under its hidden name. Nil leaves Ghostty's built-in JetBrains Mono.
    public static let defaultFamily: String? = ["SF Mono", systemMonospaced].first { isInstalled($0) }

    /// The family name the system's monospaced font (SF Mono) goes by.
    static let systemMonospaced = ".AppleSystemUIFontMonospaced"

    /// Whether CoreText (what Ghostty asks) finds a family by this name.
    public static func isInstalled(_ family: String) -> Bool {
        let d = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        return (CTFontDescriptorCreateMatchingFontDescriptors(d, nil) as? [CTFontDescriptor])?.isEmpty == false
    }

    /// Fixed-pitch families, sorted, without hidden system ones. Built once, on first use.
    public static var monospacedFamilies: [String] {
        if let cached { return cached }
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })
            .filter { !$0.hasPrefix(".") && !$0.isEmpty }
        let sorted = families.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        cached = sorted
        return sorted
    }

    private static var cached: [String]?
}
