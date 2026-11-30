import AppKit
import CoreText
import Foundation
import Testing
@testable import JoinerTerminal

/// The fonts in `Resources/Fonts` register for the process and resolve by family name, the way
/// Ghostty's CoreText discovery asks for them.
@MainActor
@Suite struct BundledFontsTests {
    /// The repo's copy (the app's is `Contents/Resources/Fonts`).
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Fonts", isDirectory: true)

    @Test func everyFamilyShipsFourStylesAndItsLicense() throws {
        let files = BundledFonts.files(in: Self.folder)
        for font in BundledFonts.all {
            let dir = Self.folder.appendingPathComponent(font.folder)
            #expect(files.filter { $0.deletingLastPathComponent().lastPathComponent == font.folder }.count == 4, "\(font.title)")
            let license = try String(contentsOf: dir.appendingPathComponent("OFL.txt"), encoding: .utf8)
            #expect(license.contains("SIL Open Font License"), "\(font.title) license")
        }
        // Small: four styles each, no variable or extra weights.
        let bytes = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        #expect(bytes < 5_000_000)
    }

    @Test func registersAndResolvesByFamilyName() throws {
        let found = BundledFonts.register(from: Self.folder)
        #expect(Set(found) == Set(BundledFonts.all.map(\.family)))
        // A second registration is harmless.
        #expect(Set(BundledFonts.register(from: Self.folder)) == Set(found))
        for font in BundledFonts.all {
            #expect(TerminalFonts.isInstalled(font.family), "\(font.family)")
            // CoreText's own family lookup (what Ghostty calls) gives back that family, fixed pitch,
            // with bold and italic faces.
            let ct = CTFontCreateWithName(font.family as CFString, 14, nil)
            #expect(CTFontCopyFamilyName(ct) as String == font.family)
            // Fixed pitch by measure (not every one sets the monospace flag): "i" as wide as "W".
            var chars: [UniChar] = Array("iW".utf16)
            var glyphs = [CGGlyph](repeating: 0, count: 2)
            #expect(CTFontGetGlyphsForCharacters(ct, &chars, &glyphs, 2))
            var advances = [CGSize](repeating: .zero, count: 2)
            CTFontGetAdvancesForGlyphs(ct, .horizontal, glyphs, &advances, 2)
            #expect(advances[0].width == advances[1].width && advances[0].width > 0, "\(font.family)")
            let styles = Set((CTFontDescriptorCreateMatchingFontDescriptors(
                CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: font.family] as CFDictionary), nil
            ) as? [CTFontDescriptor] ?? []).compactMap { CTFontDescriptorCopyAttribute($0, kCTFontStyleNameAttribute) as? String })
            #expect(styles.isSuperset(of: ["Regular", "Italic", "Bold", "Bold Italic"]), "\(font.family): \(styles)")
            #expect(NSFont(name: font.family, size: 12) != nil || NSFontManager.shared.font(withFamily: font.family, traits: [], weight: 5, size: 12) != nil)
        }
    }

    @Test func monaspaceTurnsOnTextureHealing() {
        #expect(BundledFonts.features(for: "Monaspace Neon").first == "calt")
        #expect(BundledFonts.features(for: "Menlo").isEmpty)
        #expect(BundledFonts.features(for: nil).isEmpty)
        var s = TerminalStyle.preset(.classic)
        s.fontFeatures = ["calt", "-dlig"]
        s.fontFamily = "Monaspace Neon"
        let f = s.features(family: s.fontFamily)
        #expect(f.prefix(2) == ["calt", "-dlig"])
        #expect(f.filter { $0 == "calt" }.count == 1)
        #expect(f.contains("ss01") && f.contains("liga"))
        #expect(s.features(family: "Geist Mono") == ["calt", "-dlig"])
    }
}
