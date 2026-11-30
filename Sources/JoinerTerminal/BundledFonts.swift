import CoreText
import Foundation

/// A monospaced family that ships inside the app (`Resources/Fonts/<folder>`, regular, italic, bold
/// and bold italic, with its OFL license beside it).
public struct BundledFont: Hashable, Sendable, Identifiable {
    /// The family name CoreText reports, which is what Ghostty's `font-family` asks for.
    public let family: String
    /// The name shown in Settings.
    public let title: String
    /// The folder under `Fonts` holding its files.
    public let folder: String
    /// OpenType features Ghostty turns on whenever this family is the terminal's font.
    public let features: [String]

    public var id: String { family }
}

/// The fonts bundled with the app, registered for this process only at launch, so Ghostty (which
/// looks fonts up through CoreText by family name) and SwiftUI both find them without installing
/// anything for the user.
public enum BundledFonts {
    public static let monaspaceNeon = BundledFont(
        family: "Monaspace Neon", title: "Monaspace Neon", folder: "MonaspaceNeon",
        // Texture healing (`calt`), repeated-character spacing (`liga`) and the code ligature sets,
        // as the Monaspace README recommends.
        features: ["calt", "liga", "ss01", "ss02", "ss03", "ss04", "ss05", "ss06", "ss07", "ss08", "ss09"])

    public static let all: [BundledFont] = [
        monaspaceNeon,
        BundledFont(family: "Geist Mono", title: "Geist Mono", folder: "GeistMono", features: []),
        BundledFont(family: "CommitMono", title: "Commit Mono", folder: "CommitMono", features: []),
        BundledFont(family: "iA Writer Mono S", title: "iA Writer Mono", folder: "iAWriterMono", features: []),
    ]

    public static func font(family: String?) -> BundledFont? {
        guard let family else { return nil }
        return all.first { $0.family == family }
    }

    /// The features a family brings with it; empty for anything not bundled.
    public static func features(for family: String?) -> [String] { font(family: family)?.features ?? [] }

    static let fontExtensions: Set<String> = ["otf", "ttf"]

    /// Where the app keeps them: `Contents/Resources/Fonts` (project.yml copies `Resources/Fonts`).
    public static var appFolder: URL? { Bundle.main.resourceURL?.appendingPathComponent("Fonts", isDirectory: true) }

    /// Font files of each bundled family under `folder`.
    static func files(in folder: URL) -> [URL] {
        let fm = FileManager.default
        return all.flatMap { font -> [URL] in
            let dir = folder.appendingPathComponent(font.folder, isDirectory: true)
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            return names.sorted()
                .filter { fontExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
                .map { dir.appendingPathComponent($0) }
        }
    }

    /// Registers every bundled file under `folder` for this process. Returns the families CoreText
    /// finds afterwards. A file already registered (a second call, or the same font installed for
    /// the user) is not an error: the family still resolves.
    @discardableResult
    public static func register(from folder: URL) -> [String] {
        for url in files(in: folder) {
            var error: Unmanaged<CFError>?
            if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                // Already registered or a duplicate name: the family is there either way.
                error?.release()
            }
        }
        return all.map(\.family).filter(isAvailable)
    }

    /// Whether CoreText finds the family (installed, or registered for this process).
    public static func isAvailable(_ family: String) -> Bool {
        let d = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        return (CTFontDescriptorCreateMatchingFontDescriptors(d, nil) as? [CTFontDescriptor])?.isEmpty == false
    }

    /// Registers the app's copies once per process. Safe to call from anywhere, any number of times.
    @MainActor
    public static func registerAppFonts() {
        guard !registered else { return }
        registered = true
        if let folder = appFolder { register(from: folder) }
    }

    @MainActor private static var registered = false
}

extension TerminalStyle {
    /// The style's own features, then those a bundled `family` brings (Monaspace's texture healing),
    /// each once.
    func features(family: String?) -> [String] {
        var out = fontFeatures
        for f in BundledFonts.features(for: family) where !out.contains(f) { out.append(f) }
        return out
    }
}
