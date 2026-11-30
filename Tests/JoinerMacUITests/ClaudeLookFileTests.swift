import Foundation
import Testing
import JoinerTerminal
@testable import JoinerMacUI

/// `claude-look.json` as the Mac app writes it: `JoinerHarness.ClaudeLook`'s keys, every style's
/// palettes (accent from the cursor, hues from ANSI 1 to 6), and a write only when something changed.
@MainActor
@Suite struct ClaudeLookFileTests {
    @Test func shapeMatchesClaudeLook() throws {
        let look = ClaudeLookFile.make(preset: .classic, dark: false, imagePane: false, seeds: .standard)
        let data = try #require(look.encoded)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["style", "dark", "imagePane", "palettes"])
        #expect(json["style"] as? String == "classic" && json["dark"] as? Bool == false && json["imagePane"] as? Bool == false)
        let palettes = try #require(json["palettes"] as? [String: [String: [String: Int]]])
        #expect(Set(palettes.keys) == ["oled-dark", "oled-light", "classic-dark", "classic-light", "glass-dark", "glass-light"])
        let oled = try #require(palettes["oled-dark"])
        #expect(Set(oled.keys) == ["background", "foreground", "accent", "red", "green", "yellow", "blue", "magenta", "cyan"])
        #expect(oled["background"] == ["red": 0, "green": 0, "blue": 0])
        let source = TerminalStyle.preset(.oled).palette(dark: true)
        #expect(look.palettes["oled-dark"]?.accent == .init(source.cursor))
        #expect(look.palettes["oled-dark"]?.red == .init(source.ansi[1]))
        #expect(look.palettes["oled-dark"]?.cyan == .init(source.ansi[6]))
    }

    @Test func writesOnlyWhenTheLookChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeLookFileTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("claude-look.json")
        let oled = ClaudeLookFile.make(preset: .oled, dark: true, imagePane: true, seeds: .standard)
        #expect(oled.write(to: url))
        #expect(!oled.write(to: url))
        var off = oled
        off.imagePane = false
        #expect(off.write(to: url))
        let back = try JSONDecoder().decode(ClaudeLookFile.self, from: Data(contentsOf: url))
        #expect(back == off)
        #expect(ClaudeLookFile.make(preset: .glass, dark: true, imagePane: false, seeds: .standard).write(to: url))
    }

    @Test func imagePaneIsOnUnlessTurnedOff() throws {
        let defaults = try #require(UserDefaults(suiteName: "ClaudeLookFileTests-\(UUID().uuidString)"))
        #expect(ClaudeLookSync.imagePane(defaults))
        defaults.set(false, forKey: ClaudeLookSync.imagePaneKey)
        #expect(!ClaudeLookSync.imagePane(defaults))
    }
}
