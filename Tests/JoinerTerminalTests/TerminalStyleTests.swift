import AppKit
import Foundation
import Testing
@testable import JoinerTerminal

// MARK: Presets and encoding

@Test func styleChoiceRoundTrips() throws {
    let c = TerminalStyleChoice(preset: .oled, fontFamily: "Menlo", fontSize: 15)
    let data = try #require(c.encoded)
    #expect(TerminalStyleChoice.decode(data) == c)
}

@Test func styleChoiceSurvivesUnknownAndBadValues() {
    let json = #"{"preset":"neon","fontSize":-3,"fontFamily":"Menlo"}"#.data(using: .utf8)
    let c = TerminalStyleChoice.decode(json)
    #expect(c.preset == TerminalStyle.defaultPreset)
    #expect(c.fontSize == nil)
    #expect(c.fontFamily == "Menlo")
    #expect(TerminalStyleChoice.decode(nil) == TerminalStyleChoice())
    #expect(TerminalStyleChoice.decode(Data("junk".utf8)) == TerminalStyleChoice())
}

@Test func choiceOverridesThePresetFontAndClampsSize() {
    let s = TerminalStyleChoice(preset: .oled, fontFamily: "Menlo", fontSize: 99).style(seeds: .standard)
    #expect(s.fontFamily == "Menlo")
    #expect(s.fontSize == TerminalStyleChoice.sizeRange.upperBound)
    #expect(s.paddingX == TerminalStyle.preset(.oled).paddingX)
}

@Test func fullStyleRoundTripsThroughCodable() throws {
    for p in TerminalStyle.Preset.allCases {
        let s = TerminalStyle.preset(p)
        let back = try JSONDecoder().decode(TerminalStyle.self, from: JSONEncoder().encode(s))
        #expect(back == s, "\(p)")
    }
}

@Test func presetsHaveTheirCharacter() {
    let classic = TerminalStyle.preset(.classic)
    let oled = TerminalStyle.preset(.oled)
    let glass = TerminalStyle.preset(.glass)
    #expect(oled.dark.background == .black)
    // Clear: the column paints the black under it, following the Glass slider.
    #expect(oled.backgroundOpacity == 0)
    #expect(oled.paddingX > classic.paddingX && oled.lineHeight > classic.lineHeight)
    #expect(oled.fontSize > classic.fontSize)
    // Softer than pure white on true black.
    #expect(oled.dark.foreground != .white && oled.dark.foreground.contrast(with: .black) > 12)
    #expect(glass.backgroundOpacity == nil)
    #expect(classic.dark.background.hex == "#282c34")
}

@Test func configurationRendersEveryKnob() {
    let s = TerminalStyle.preset(.oled)
    let text = s.configuration(fontSize: 17, glassOpacity: 0.3, defaultFamily: "SF Mono").rendered
    #expect(text.contains("font-family = \"\"\nfont-family = SF Mono"))
    #expect(text.contains("font-size = 17"))
    #expect(text.contains("adjust-cell-height = 22%"))
    #expect(text.contains("window-padding-x = 22"))
    #expect(text.contains("cursor-style = bar"))
    #expect(text.contains("background-opacity = 0\n") || text.hasSuffix("background-opacity = 0"))
    // Glass follows the slider; no family leaves the user's or Ghostty's font alone.
    let glass = TerminalStyle.preset(.glass).configuration(fontSize: 13, glassOpacity: 0.3, defaultFamily: nil).rendered
    #expect(glass.contains("background-opacity = 0.3"))
    #expect(!glass.contains("font-family"))
}

@Test func paletteRendersAllSixteenColors() {
    let lines = TerminalStyle.preset(.oled).dark.configuration.rendered.split(separator: "\n")
    #expect(lines.filter { $0.hasPrefix("palette = ") }.count == 16)
    #expect(lines.contains("background = #000000"))
}

// MARK: Palette generation

@Test func generatedHuesStayReadableOnTheirBackground() {
    let seeds = TerminalThemeSeeds.standard
    for (seed, dark) in [(seeds.oled, true), (seeds.paper, false), (seeds.glass, true), (seeds.glassLight, false)] {
        let p = seed.palette(dark: dark)
        #expect(p.ansi.count == 16)
        for i in [1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14] {
            #expect(p.ansi[i].contrast(with: p.background) >= TerminalPaletteSeed.minimumContrast,
                    "color \(i) \(p.ansi[i].hex) on \(p.background.hex)")
        }
        // Claude Code's dim text (bright black) still reads.
        #expect(p.ansi[8].contrast(with: p.background) >= 3)
        #expect(p.isDark == dark)
    }
}

@Test func lightPalettesDarkenTheSeedHues() {
    let seeds = TerminalThemeSeeds.standard
    let light = seeds.paper.palette(dark: false)
    let dark = seeds.oled.palette(dark: true)
    #expect(light.ansi[1].luminance < dark.ansi[1].luminance)
    #expect(light.background == .white)
}

@Test func rgbHexAndMixing() {
    #expect(TerminalRGB(hex: "#FF8000")?.hex == "#ff8000")
    #expect(TerminalRGB(hex: "ff8000") == TerminalRGB(red: 255, green: 128, blue: 0))
    #expect(TerminalRGB(hex: "#fff") == nil)
    #expect(TerminalRGB.black.mixed(with: .white, 0.5) == TerminalRGB(red: 128, green: 128, blue: 128))
    #expect(abs(TerminalRGB.black.contrast(with: .white) - 21) < 0.01)
    #expect(TerminalRGB(unitRed: 1, green: 0.5, blue: 2) == TerminalRGB(red: 255, green: 128, blue: 255))
}

// MARK: Zoom

@MainActor @Test func zoomFollowsTheStyleSize() {
    // The app's zoom is a ratio of the style's size, so it survives a style change.
    #expect(TerminalTheme.baseFontSize == TerminalEngine.style.fontSize)
}

// MARK: Turn markers

@Test func turnsStartOnANewIdOrAnIdleToWorkingEdge() {
    typealias C = JoinerTerminal.TerminalView.Coordinator
    #expect(C.startsTurn(last: (nil, nil), start: "p1", active: nil))
    #expect(!C.startsTurn(last: ("p1", nil), start: "p1", active: true))
    #expect(C.startsTurn(last: ("p1", nil), start: "p2", active: nil))
    // Without ids: idle to working marks, working to working (a permission prompt in between) doesn't.
    #expect(C.startsTurn(last: (nil, false), start: nil, active: true))
    #expect(!C.startsTurn(last: (nil, true), start: nil, active: true))
    #expect(!C.startsTurn(last: (nil, nil), start: nil, active: true))
    // Once ids arrive, the state edge is ignored.
    #expect(!C.startsTurn(last: ("p1", false), start: nil, active: true))
}

@Test func markersStaySortedAndMergeNeighbors() {
    var m = TurnMarkers()
    m.add(50); m.add(10); m.add(51); m.add(30)
    #expect(m.rows == [10, 30, 50])
}

@Test func markerJumpsSkipToTheTurnBeforeOrAfter() {
    let m = TurnMarkers(rows: [10, 100, 200])
    // Targets leave `context` rows above the turn.
    #expect(TurnMarkers.target(100) == 94)
    #expect(TurnMarkers.target(3) == 0)
    #expect(m.previous(before: 194) == 94)
    #expect(m.previous(before: 95) == 94)
    #expect(m.previous(before: 4) == nil)
    #expect(m.next(after: 94) == 194)
    #expect(m.next(after: 194) == nil)
}

@Test func markerFractionsAndClamp() {
    var m = TurnMarkers(rows: [0, 50, 150])
    #expect(m.fractions(total: 40, visible: 40) == [])
    #expect(m.fractions(total: 100, visible: 40) == [0, 0.5])
    m.clamp(total: 100)
    #expect(m.rows == [0, 50])
}

@Test func markersKeepAtMostTheLimit() {
    var m = TurnMarkers()
    for i in 0..<(TurnMarkers.limit + 10) { m.add(UInt64(i * 3)) }
    #expect(m.rows.count == TurnMarkers.limit)
    #expect(m.rows.first == 30)
}

// MARK: Hints

@Test func hintLabelsArePrefixFree() {
    for n in [1, 5, 26, 27, 100, 676] {
        let labels = TerminalHints.labels(count: n)
        #expect(labels.count == n)
        #expect(Set(labels).count == n)
        for a in labels { for b in labels where a != b { #expect(!b.hasPrefix(a)) } }
    }
    #expect(TerminalHints.labels(count: 3) == ["a", "s", "d"])
    #expect(TerminalHints.labels(count: 27).first == "aa")
}

@Test func hintScanFindsLinksAndPaths() {
    let rows = [
        "⏺ Update(Sources/JoinerTerminal/TerminalView.swift:42:7)",
        "See https://ghostty.org/docs/config. Then open README.md, not v1.2.3 or e.g this.",
        "  ~/Desktop/shot.png and ./scripts/test.sh",
        "",
    ]
    let hints = TerminalHints.scan(rows)
    let texts = hints.map(\.text)
    #expect(texts == ["Sources/JoinerTerminal/TerminalView.swift:42:7", "https://ghostty.org/docs/config",
                      "README.md", "~/Desktop/shot.png", "./scripts/test.sh"])
    #expect(hints.map(\.kind) == [.path, .url, .path, .path, .path])
    #expect(hints.map(\.label) == ["a", "s", "d", "f", "j"])
    #expect(hints[0].row == 0 && hints[0].column == 9)
    #expect(hints[3].row == 2 && hints[3].column == 2 && hints[3].length == 18)
}

@Test func hintColumnsCountWideCharactersAsTwoCells() {
    let hints = TerminalHints.scan(["日本 a/b.txt", "🙂 x/y"])
    #expect(hints.map(\.column) == [5, 3])
}

@Test func hintMatchingNarrowsByTypedPrefix() {
    let hints = TerminalHints.scan((0..<30).map { "f\($0)/x.txt" })
    #expect(TerminalHints.matching(hints, typed: "a").count == 26)
    #expect(TerminalHints.matching(hints, typed: "as").count == 1)
    #expect(TerminalHints.matching(hints, typed: "").count == 30)
}

// MARK: Links

@Test func pathPositionsParse() {
    #expect(LinkOpener.splitPosition("a/b.swift:12") == ("a/b.swift", 12, nil))
    #expect(LinkOpener.splitPosition("a/b.swift:12:5") == ("a/b.swift", 12, 5))
    #expect(LinkOpener.splitPosition("a/b.swift:12:5:") == ("a/b.swift", 12, 5))
    #expect(LinkOpener.splitPosition("a/b.swift#L9-L20") == ("a/b.swift", 9, nil))
    #expect(LinkOpener.splitPosition("a/b.swift") == ("a/b.swift", nil, nil))
}

@Test func previewableFilesArePicturesAndPDFs() {
    #expect(TerminalLinkActions.isPreviewable(URL(fileURLWithPath: "/tmp/a.PNG")))
    #expect(TerminalLinkActions.isPreviewable(URL(fileURLWithPath: "/tmp/a.pdf")))
    #expect(!TerminalLinkActions.isPreviewable(URL(fileURLWithPath: "/tmp/a.swift")))
    #expect(!TerminalLinkActions.isPreviewable(URL(string: "https://x.com/a.png")!))
}

@MainActor @Test func linkMenuOffersOpenRevealAndCopy() {
    let file = LinkOpener.Target(url: URL(fileURLWithPath: "/tmp/a.swift"), line: 3, column: nil)
    #expect(TerminalLinkActions.menu(for: file).items.map(\.title) == ["Open in Editor", "Reveal in Finder", "", "Copy Path"])
    let web = LinkOpener.Target(url: URL(string: "https://example.com")!, line: nil, column: nil)
    #expect(TerminalLinkActions.menu(for: web).items.map(\.title) == ["Open", "", "Copy Link"])
    #expect(TerminalLinkActions.menu(for: web, openInApp: { _ in }).items.map(\.title) == ["Open", "Open in JoinerCode", "", "Copy Link"])
    let page = LinkOpener.Target(url: URL(fileURLWithPath: "/tmp/a.html"))
    #expect(TerminalLinkActions.menu(for: page, openInApp: { _ in }).items.contains { $0.title == "Open in JoinerCode" })
    #expect(!TerminalLinkActions.menu(for: file, openInApp: { _ in }).items.contains { $0.title == "Open in JoinerCode" })
}

// MARK: Keys, find bar, progress

@Test func shortcutsMapToTerminalActions() {
    #expect(TerminalShortcut(key: "f", keyCode: 3, modifiers: .command) == .find)
    #expect(TerminalShortcut(key: "g", keyCode: 5, modifiers: .command) == .findNext)
    #expect(TerminalShortcut(key: "G", keyCode: 5, modifiers: [.command, .shift]) == .findPrevious)
    #expect(TerminalShortcut(key: "E", keyCode: 14, modifiers: [.command, .shift]) == .hints)
    #expect(TerminalShortcut(key: "\u{F700}", keyCode: 126, modifiers: [.command, .numericPad, .function]) == .previousTurn)
    #expect(TerminalShortcut(key: "\u{F701}", keyCode: 125, modifiers: [.command, .numericPad, .function]) == .nextTurn)
    #expect(TerminalShortcut(key: "f", keyCode: 3, modifiers: .control) == nil)
    #expect(TerminalShortcut(key: "\u{F700}", keyCode: 126, modifiers: [.command, .option]) == nil)
}

@Test func findBarCountText() {
    #expect(TerminalFindBar.countText(total: nil, selected: nil, needle: "x") == "")
    #expect(TerminalFindBar.countText(total: 0, selected: nil, needle: "x") == "No matches")
    #expect(TerminalFindBar.countText(total: 12, selected: 2, needle: "x") == "3 of 12")
    #expect(TerminalFindBar.countText(total: 12, selected: nil, needle: "x") == "12 matches")
    #expect(TerminalFindBar.countText(total: 12, selected: 2, needle: "") == "")
}

@Test func progressReportsMapToRingStates() {
    #expect(TerminalProgress(.remove, percent: nil) == nil)
    #expect(TerminalProgress(.set, percent: 140)?.fraction == 1)
    #expect(TerminalProgress(.indeterminate, percent: 40) == TerminalProgress(state: .indeterminate, fraction: nil))
    #expect(TerminalProgressRing.arc(TerminalProgress(state: .running, fraction: 0.5)) == 0.5)
    #expect(TerminalProgressRing.arc(TerminalProgress(state: .indeterminate, fraction: nil)) == 0.25)
    #expect(TerminalProgressRing.label(TerminalProgress(state: .running, fraction: 0.42)) == "Progress 42%")
}

@MainActor @Test func notificationsSkipAFocusedSession() {
    var got: [TerminalNotification] = []
    let activity = TerminalActivity.shared
    activity.onNotification = { got.append($0) }
    defer { activity.onNotification = nil }
    // No terminal shows "s" (and the test runner isn't frontmost), so it isn't focused.
    #expect(!activity.isFocused("s"))
    activity.notify(TerminalNotification(sessionID: "s", title: "t", body: "b"))
    #expect(got == [TerminalNotification(sessionID: "s", title: "t", body: "b")])
}
