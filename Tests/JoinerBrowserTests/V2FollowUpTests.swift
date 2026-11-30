import Foundation
import Testing
@testable import JoinerBrowser

@Test func tabsJSONCarriesEveryTab() throws {
    let json = try #require(BrowserEngine.tabsJSON([(id: 1, url: "http://localhost:3000", title: "App", active: true),
                                                    (id: 2, url: "about:blank", title: "", active: false)]))
    let obj = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let tabs = try #require(obj["tabs"] as? [[String: Any]])
    #expect(tabs.count == 2)
    #expect(tabs[0]["active"] as? Bool == true)
    #expect(tabs[1]["id"] as? Int == 2)
}

@Test func snapshotDetailFullRaisesLimits() {
    #expect(SnapshotOptions.defaultMaxChars(full: false) == 15_000)
    #expect(SnapshotOptions.defaultMaxChars(full: true) == 60_000)
    #expect(SnapshotOptions(full: true).textLimit > SnapshotOptions().textLimit)
}

@Test func screencastNoticeCarriesSteps() {
    let data = ScreencastNotice.encode(["steps", "tabs"], steps: ["browser_click e6", "browser_open /"])
    #expect(ScreencastNotice.steps(data) == ["browser_click e6", "browser_open /"])
    #expect(ScreencastNotice.decode(data) == ["steps", "tabs"])
    // A plain notice has no steps, and an old pane still reads `changed`.
    #expect(ScreencastNotice.steps(ScreencastNotice.encode(["tabs"])) == nil)
}

@Test func dragSendsHeldButtonAndHoverDoesNot() {
    #expect(BrowserContext.buttonsMask(type: "mouseMoved", button: "left") == 1)
    #expect(BrowserContext.buttonsMask(type: "mouseMoved", button: "none") == 0)
    #expect(BrowserContext.buttonsMask(type: "mouseReleased", button: "left") == 0)
    let move = BrowserContext.normalizedMouse(type: "mouseMoved", button: "bogus", clickCount: 5)
    #expect(move.button == "left" && move.clickCount == 0)
    #expect(BrowserContext.normalizedMouse(type: "mouseMoved", button: "none", clickCount: 0).button == "none")
    #expect(BrowserContext.normalizedMouse(type: "mousePressed", button: "left", clickCount: 0).clickCount == 1)
}
