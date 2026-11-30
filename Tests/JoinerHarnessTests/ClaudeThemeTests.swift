import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct ClaudeThemeTests {
    func color(_ hex: String?) throws -> ThemeColor { try #require(hex.flatMap(ThemeColor.init(hex:))) }

    @Test func sixThemesOneDarkAndOneLightPerStyle() {
        let themes = ClaudeLook().themes
        #expect(themes.map(\.slug).sorted() == ["classic-dark", "classic-light", "glass-dark", "glass-light", "oled-dark", "oled-light"])
        for t in themes { #expect(t.base == (t.slug.hasSuffix("-dark") ? "dark" : "light"), "\(t.slug)") }
        #expect(themes.first { $0.slug == "oled-dark" }?.name == "JoinerCode OLED Dark")
    }

    @Test func everyOverrideIsATokenClaudeCodeReads() {
        for t in ClaudeLook().themes {
            let unknown = Set(t.overrides.keys).subtracting(ClaudeThemeBuilder.knownTokens)
            #expect(unknown.isEmpty, "\(t.slug): \(unknown.sorted())")
            for (k, v) in t.overrides { #expect(ThemeColor(hex: v) != nil, "\(t.slug).\(k) = \(v)") }
        }
    }

    @Test func textReadsOnTheSurfaceAndOnEveryTint() throws {
        for t in ClaudeLook().themes {
            let bg = try color(ClaudeLook.defaults[t.slug]?.background.hex)
            for (token, minimum) in ClaudeThemeBuilder.textTokens {
                let c = try color(t.overrides[token])
                #expect(c.contrast(with: bg) >= minimum, "\(t.slug).\(token) \(c.hex) on \(bg.hex)")
            }
            let fg = try color(t.overrides["text"])
            for token in ClaudeThemeBuilder.backgroundTokens {
                let tint = try color(t.overrides[token])
                #expect(fg.contrast(with: tint) >= ClaudeThemeBuilder.textContrast, "\(t.slug) text on \(token)")
                #expect(tint != bg, "\(t.slug).\(token) should differ from the surface")
            }
        }
    }

    @Test func oledIsTrueBlackWithTheAppAccent() throws {
        let t = try #require(ClaudeLook().themes.first { $0.slug == "oled-dark" })
        #expect(t.overrides["clawd_background"] == "#000000")
        #expect(t.overrides["inverseText"] == "#000000")
        #expect(t.overrides["claude"] == "#64d2ff")
        #expect(t.overrides["text"] == "#d6d6db")
    }

    @Test func peerMessagesGetTheirOwnSoftTint() throws {
        for t in ClaudeLook().themes {
            let peer = try color(t.overrides["cyan_FOR_SUBAGENTS_ONLY"])
            for other in ["text", "claude", "inactive", "blue_FOR_SUBAGENTS_ONLY", "green_FOR_SUBAGENTS_ONLY"] {
                #expect(peer != (try color(t.overrides[other])), "\(t.slug): peer tint equals \(other)")
            }
            #expect(peer.distance(to: try color(t.overrides["claude"])) >= 60, "\(t.slug): peer tint too close to the accent")
        }
        // An app accent that is itself lavender moves the peer tint to cyan.
        var palette = try #require(ClaudeLook.defaults["oled-dark"])
        palette.accent = try color("#d3a6f0")
        let t = ClaudeThemeBuilder.theme(slug: "x", name: "x", palette: palette)
        let peer = try color(t.overrides["cyan_FOR_SUBAGENTS_ONLY"])
        #expect(peer.distance(to: try color(t.overrides["claude"])) >= 60)
    }

    @Test func appPalettesReplaceTheDefaults() throws {
        var palette = try #require(ClaudeLook.defaults["oled-dark"])
        palette.accent = try color("#ff9f0a")
        let look = ClaudeLook(style: "oled", dark: true, palettes: ["oled-dark": palette])
        let t = try #require(look.themes.first { $0.slug == "oled-dark" })
        #expect(t.overrides["claude"] == "#ff9f0a")
        #expect(look.themes.first { $0.slug == "glass-dark" }?.overrides["claude"] == "#64d2ff")
    }

    @Test func lightAccentIsDarkenedUntilItReads() throws {
        let t = try #require(ClaudeLook().themes.first { $0.slug == "oled-light" })
        let accent = try color(t.overrides["claude"])
        #expect(accent != (try color("#64d2ff")))
        #expect(accent.contrast(with: .white) >= 4.5)
    }

    @Test func lookLoadsPartialFilesAndFallsBack() throws {
        let dir = tempDir("look")
        let url = dir.appending(path: "claude-look.json")
        #expect(ClaudeLook.load(from: url) == ClaudeLook())
        try Data(#"{"style":"glass","dark":false}"#.utf8).write(to: url)
        let look = ClaudeLook.load(from: url)
        #expect(look.activeSlug == "glass-light")
        #expect(look.imagePane)
        #expect(look.themeSetting == "custom:joinercode:glass-light")
        try Data(#"{"style":"neon"}"#.utf8).write(to: url)
        #expect(ClaudeLook.load(from: url).activeSlug == "oled-dark")
        try Data("not json".utf8).write(to: url)
        #expect(ClaudeLook.load(from: url) == ClaudeLook())
        var saved = ClaudeLook(style: "classic", dark: true, imagePane: false)
        saved.palettes["classic-dark"] = ClaudeLook.defaults["classic-dark"]
        try saved.save(to: url)
        #expect(ClaudeLook.load(from: url) == saved)
    }

    @Test func themeFileIsTheDocumentedShape() throws {
        let t = try #require(ClaudeLook().themes.first)
        let obj = try #require(JSONSerialization.jsonObject(with: t.json) as? [String: Any])
        #expect(Set(obj.keys) == ["name", "base", "overrides"])
        #expect((obj["overrides"] as? [String: String])?["claude"] != nil)
    }
}

@Suite struct ClaudeLookLaunchTests {
    func registry(_ root: URL) -> HarnessRegistry {
        HarnessRegistry(paths: HarnessPaths(supportRoot: root), searchDirs: [fakeBin(["claude"])], loadUserManifests: false)
    }

    func settings(_ spec: LaunchSpec) throws -> [String: Any] {
        let path = try #require(spec.arguments.firstIndex(of: "--settings").map { spec.arguments[$0 + 1] })
        return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
    }

    func plugin(_ spec: LaunchSpec) throws -> String {
        try #require(spec.arguments.firstIndex(of: "--plugin-dir").map { spec.arguments[$0 + 1] })
    }

    @Test func settingsCarryTheThemeOnlyWhenGiven() {
        #expect(HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S")["theme"] == nil)
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S", theme: "custom:joinercode:oled-dark")
        #expect(s["theme"] as? String == "custom:joinercode:oled-dark")
    }

    @Test func defaultLaunchShipsThemesAndTheImagePane() throws {
        let root = tempDir("look")
        let r = registry(root)
        let spec = try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(try settings(spec)["theme"] as? String == "custom:joinercode:oled-dark")
        let dir = try plugin(spec)
        let themes = try FileManager.default.contentsOfDirectory(atPath: dir + "/themes").sorted()
        #expect(themes.count == 6 && themes.contains("oled-dark.json"))
        let hooks = try String(contentsOfFile: dir + "/hooks/hooks.json", encoding: .utf8)
        #expect(hooks.contains("./images.tsx"))
        let module = try String(contentsOfFile: dir + "/hooks/images.tsx", encoding: .utf8)
        #expect(module.contains("const ATTACHMENTS = \"\(r.paths.attachmentsDir.path)\""))
        #expect(!module.contains("__ATTACHMENTS__"))
        // The pictures are only drawn where Claude Code believes the terminal can: forced per session.
        #expect((try settings(spec)["env"] as? [String: String])?["CLAUDE_CODE_FORCE_TERMINAL_IMAGES"] == "1")
    }

    @Test func savedLookPicksTheThemeAndCanTurnThePaneOff() throws {
        let root = tempDir("look")
        let r = registry(root)
        let s = makeSession()
        _ = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        try ClaudeLook(style: "glass", dark: false, imagePane: false).save(to: r.paths.claudeLookURL)
        let spec = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(try settings(spec)["theme"] as? String == "custom:joinercode:glass-light")
        let dir = try plugin(spec)
        #expect(!FileManager.default.fileExists(atPath: dir + "/hooks"))
        #expect(FileManager.default.fileExists(atPath: dir + "/themes/glass-light.json"))
    }

    @Test func attachmentsPathIsAJavaScriptStringWhateverItHolds() {
        let module = ClaudeImagePane.module(attachmentsDir: "/a \"b\"/c\\d")
        #expect(module.contains(#"const ATTACHMENTS = "/a \"b\"/c\\d""#))
    }

    @Test func otherHarnessesGetNoLook() throws {
        let root = tempDir("look")
        let r = HarnessRegistry(paths: HarnessPaths(supportRoot: root), searchDirs: [fakeBin(["codex"])], loadUserManifests: false)
        let spec = try r.launchSpec(session: makeSession(harness: "codex"), project: makeProject(), account: nil,
                                    initialPrompt: nil, joinerCLIPath: "/j")
        #expect(!spec.arguments.contains { $0.contains("custom:joinercode") })
        #expect(!FileManager.default.fileExists(atPath: r.paths.sessionDir(makeSession().id).appending(path: "claude-plugin").path))
    }
}
