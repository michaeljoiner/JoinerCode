import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct ScreenHeuristicsTests {
    let h = ScreenHeuristics(sessionID: "s1")

    @Test func numberedPermissionMenu() throws {
        let screen = [
            "  Run shell command?", "", "  git push origin main", "",
            "  Do you want to proceed?", "  ❯ 1. Yes", "    2. Yes, and don't ask again", "    3. No, tell the agent why",
        ]
        let o = try #require(h.evaluate(screenLines: screen, quietFor: 1.5))
        #expect(o.newState == .needsInput)
        #expect(o.attention?.kind == .permission)
        #expect(o.attention?.options.map(\.keystrokes) == ["1", "2", "3"])
        #expect(o.attention?.options.map(\.label) == ["Yes", "Yes, and don't ask again", "No, tell the agent why"])
        #expect(o.attention?.title == "Do you want to proceed?")
    }

    @Test func menuWaitsForQuiet() {
        let screen = ["Pick one", "❯ 1. A", "  2. B"]
        #expect(h.evaluate(screenLines: screen, quietFor: 0.1) == nil)
        #expect(h.evaluate(screenLines: screen, quietFor: 2) != nil)
    }

    @Test func plainNumberedListIsNotAMenu() {
        let screen = ["Steps I took:", "1. Edited a file", "2. Ran the tests", "", "Anything else?"]
        #expect(h.evaluate(screenLines: screen, quietFor: 2) == nil)
    }

    @Test func yesNoPrompt() throws {
        let o = try #require(h.evaluate(screenLines: ["Overwrite config.json? [y/n]"], quietFor: 1.2))
        #expect(o.attention?.options.map(\.keystrokes) == ["y\r", "n\r"])
    }

    @Test func rateLimit() throws {
        let o = try #require(h.evaluate(screenLines: ["Error: usage limit reached, resets at 5pm"], quietFor: 0))
        #expect(o.newState == .rateLimited)
        #expect(o.attention?.kind == .limit)
    }

    @Test func readyPromptAfterQuiet() throws {
        let screen = ["Done. I updated three files.", "", "╭────────╮", "│ >      │", "╰────────╯"]
        #expect(h.evaluate(screenLines: screen, quietFor: 1.5) == nil)
        let o = try #require(h.evaluate(screenLines: screen, quietFor: 4))
        #expect(o.newState == .done)
    }

    @Test func emptyScreen() {
        #expect(h.evaluate(screenLines: ["", " "], quietFor: 10) == nil)
    }
}
