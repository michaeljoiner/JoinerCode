import Foundation
import Testing
@testable import JoinerAppDev

let axeFixture = """
[{"type":"Application","AXLabel":"Demo","frame":{"x":0,"y":0,"width":393,"height":852},"enabled":true,"children":[
  {"type":"StaticText","AXLabel":"Welcome back","frame":{"x":20,"y":100,"width":200,"height":30},"children":[]},
  {"type":"TextField","AXLabel":"Email","AXUniqueId":"email_field","AXValue":"me@x.com","frame":{"x":20,"y":150,"width":353,"height":44},"enabled":true,"children":[]},
  {"type":"Button","AXLabel":"Sign in","AXUniqueId":"sign_in","frame":{"x":20,"y":220,"width":353,"height":50},"enabled":true,"children":[]},
  {"type":"Button","AXLabel":"Forgot","AXUniqueId":"forgot","frame":{"x":20,"y":280,"width":100,"height":0},"enabled":false,"children":[]},
  {"type":"Other","frame":{"x":0,"y":0,"width":10,"height":10},"children":[]}
]}]
"""

let uiaFixture = """
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<hierarchy rotation="0">
<node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.demo" content-desc="" clickable="false" enabled="true" bounds="[0,0][1080,2400]">
 <node index="0" text="Welcome back" resource-id="com.demo:id/title" class="android.widget.TextView" package="com.demo" content-desc="" clickable="false" enabled="true" bounds="[40,200][600,260]"/>
 <node index="1" text="" resource-id="com.demo:id/menu" class="android.widget.ImageButton" package="com.demo" content-desc="Open menu" clickable="true" enabled="true" bounds="[900,100][1040,240]"/>
 <node index="2" text="Sign in" resource-id="com.demo:id/sign_in" class="android.widget.Button" package="com.demo" content-desc="" clickable="true" enabled="true" bounds="[40,1000][1040,1160]"/>
 <node index="3" text="" resource-id="" class="android.view.View" package="com.demo" content-desc="" clickable="false" enabled="true" bounds="[0,0][5,5]"/>
</node>
</hierarchy>
UI hierarchy dumped to: /dev/tty
"""

func iosSnap(interactive: Bool = true) throws -> UISnapshot {
    UITreeBuilder.build(ios: try SimulatorUI.parseDescribeUI(Data(axeFixture.utf8)), device: "UDID1", interactiveOnly: interactive)
}
func androidSnap(interactive: Bool = true) throws -> UISnapshot {
    UITreeBuilder.build(android: try UIAutomatorParser.parse(uiaFixture), device: "emulator-5554", interactiveOnly: interactive)
}

@Suite struct UITreeTests {
    @Test func iosInteractiveOnlyKeepsControlsWithRefsInOrder() throws {
        let s = try iosSnap()
        #expect(s.elements.map(\.label) == ["Email", "Sign in", "Forgot"])
        #expect(s.elements.map(\.ref) == ["e1", "e2", "e3"])
        #expect(s.element(ref: "e2")?.identifier == "sign_in")
    }

    @Test func iosFullTreeKeepsNamedStaticText() throws {
        let s = try iosSnap(interactive: false)
        #expect(s.elements.map(\.label).contains("Welcome back"))
        #expect(!s.elements.contains { $0.role == "Other" })  // unnamed, not interactive
    }

    @Test func lineFormatMatchesSpec() throws {
        let s = try iosSnap()
        let out = s.render(maxNodes: 150).split(separator: "\n").map(String.init)
        #expect(out[0].hasPrefix("UI ios UDID1 snapshot v"))
        #expect(out[2] == "- Button \"Sign in\" [id=sign_in] [ref=e2] (20,220,353,50)")
        #expect(out[1].contains("[value=\"me@x.com\"]"))
        #expect(out[3].contains("(disabled)"))
    }

    @Test func androidParsesBoundsLabelsAndIds() throws {
        let s = try androidSnap()
        #expect(s.elements.map(\.label) == ["Open menu", "Sign in"])
        let menu = try #require(s.elements.first)
        #expect(menu.frame == UIFrame(x: 900, y: 100, width: 140, height: 140))
        #expect(menu.center.x == 970 && menu.center.y == 170)
        #expect(UISnapshot.line(menu) == "- ImageButton \"Open menu\" [id=menu] [ref=e1] (900,100,140,140)")
    }

    @Test func androidFullTreeUsesTextThenContentDesc() throws {
        let s = try androidSnap(interactive: false)
        #expect(s.elements.map(\.label) == ["Welcome back", "Open menu", "Sign in"])
    }

    @Test func maxNodesTruncatesAndSaysSo() throws {
        let out = try iosSnap(interactive: false).render(maxNodes: 2)
        #expect(out.contains("showing 2"))
        #expect(out.contains("more elements omitted"))
        #expect(out.split(separator: "\n").filter { $0.hasPrefix("- ") }.count == 2)
    }

    @Test func versionStableForSameScreenAndChangesWithContent() throws {
        #expect(try iosSnap().version == iosSnap().version)
        #expect(try iosSnap().version != iosSnap(interactive: false).version)
    }

    @Test func queryMatchingByRefIdAndLabel() throws {
        let s = try androidSnap()
        #expect(s.matches(UIQuery(ref: "e2")).first?.label == "Sign in")
        #expect(s.matches(UIQuery(id: "sign_in")).count == 1)            // suffix of com.demo:id/sign_in
        #expect(s.matches(UIQuery(id: "com.demo:id/sign_in")).count == 1)
        #expect(s.matches(UIQuery(label: "sign IN")).count == 1)          // case-insensitive
        #expect(s.matches(UIQuery(label: "menu")).first?.label == "Open menu")  // contains
        #expect(s.matches(UIQuery(label: "Nope")).isEmpty)
    }

    @Test func tapPrefersVisibleEnabledElement() throws {
        let s = try iosSnap()
        // "Forgot" is disabled with zero height, so a label that only it has still resolves but ranks last.
        let hit = try #require(s.best(UIQuery(label: "Forgot")))
        #expect(hit.element.ref == "e3" && hit.candidates == 1)
        #expect(!s.isVisible(UIQuery(label: "Forgot")))
        #expect(s.isVisible(UIQuery(label: "Sign in")))
    }

    @Test func emptyOrBadInputErrors() {
        #expect(throws: (any Error).self) { try SimulatorUI.parseDescribeUI(Data("nope".utf8)) }
        #expect(throws: (any Error).self) { try UIAutomatorParser.parse("ERROR: null root node returned by UiTestAutomationBridge.") }
    }
}

final class Counter: @unchecked Sendable {
    private let l = NSLock(); private var n = 0
    func next() -> Int { l.withLock { n += 1; return n } }
}

final class FakeClock: UIClock, @unchecked Sendable {
    private let l = NSLock(); private var t = 0.0; private(set) var sleeps: [Double] = []
    func now() -> Double { l.withLock { t } }
    func sleep(seconds: Double) async throws { l.withLock { t += seconds; sleeps.append(seconds) } }
}

@Suite struct UIDriverTests {
    @Test func emptyTreeIsRetriedOnceAfter300ms() async throws {
        let c = Counter(), clock = FakeClock()
        let runner = FakeRunner { _ in c.next() == 1 ? CommandResult(out: "[]") : CommandResult(out: axeFixture) }
        let s = try await UIDriver(runner: runner, clock: clock).snapshot(.ios, device: "U")
        #expect(!s.elements.isEmpty)
        #expect(runner.calls.count == 2)
        #expect(clock.sleeps == [0.3])
        #expect(runner.calls[0].executable == "axe" && runner.calls[0].arguments == ["describe-ui", "--udid", "U"])
    }

    @Test func stillEmptyAfterRetryReturnsEmptySnapshot() async throws {
        let runner = FakeRunner { _ in CommandResult(out: "[]") }
        let s = try await UIDriver(runner: runner, clock: FakeClock()).snapshot(.ios, device: "U")
        #expect(s.elements.isEmpty)
        #expect(runner.calls.count == 2)
    }

    @Test func androidUsesExecOutUiautomatorDump() async throws {
        let runner = FakeRunner { _ in CommandResult(out: uiaFixture) }
        let s = try await UIDriver(runner: runner, clock: FakeClock()).snapshot(.android, device: "emulator-5554", interactiveOnly: false)
        #expect(s.elements.count == 3)
        #expect(runner.calls[0].arguments == ["-s", "emulator-5554", "exec-out", "uiautomator", "dump", "/dev/tty"])
    }

    @Test func tapUsesElementCenterOnBothPlatforms() async throws {
        let runner = FakeRunner()
        let d = UIDriver(runner: runner, clock: FakeClock())
        try await d.tap(try #require(iosSnap().element(ref: "e2")), platform: .ios, device: "U")
        #expect(runner.calls[0].arguments == ["tap", "-x", "196", "-y", "245", "--udid", "U"] || runner.calls[0].arguments.contains("196.5"))
        try await d.tap(try #require(androidSnap().element(ref: "e2")), platform: .android, device: "S")
        #expect(runner.calls[1].arguments == ["-s", "S", "shell", "input", "tap", "540", "1080"])
    }

    @Test func waitForSucceedsWhenElementAppearsAndBacksOff() async throws {
        let c = Counter(), clock = FakeClock()
        let runner = FakeRunner { _ in c.next() < 4 ? CommandResult(out: "[{\"type\":\"Other\",\"AXLabel\":\"Loading\",\"frame\":{\"x\":0,\"y\":0,\"width\":5,\"height\":5}}]") : CommandResult(out: axeFixture) }
        let out = try await UIDriver(runner: runner, clock: clock).waitFor(UIQuery(label: "Sign in"), gone: false, timeout: 10, platform: .ios, device: "U")
        #expect(out.satisfied && out.polls == 4)
        #expect(clock.sleeps == [0.25, 0.375, 0.5625])
    }

    @Test func waitTimesOutAtDeadlineWithoutOversleeping() async throws {
        let clock = FakeClock()
        let out = try await UIWaiter.wait(query: UIQuery(label: "x"), gone: false, timeout: 2, clock: clock) { .empty }
        #expect(!out.satisfied)
        #expect(clock.now() == 2.0)
        #expect(clock.sleeps.allSatisfy { $0 <= 1.0 && $0 > 0 })
        #expect(out.polls >= 3)
    }

    @Test func waitGoneSatisfiedOnceElementDisappears() async throws {
        let c = Counter()
        let full = try iosSnap()
        let out = try await UIWaiter.wait(query: UIQuery(label: "Sign in"), gone: true, timeout: 5, clock: FakeClock()) {
            c.next() < 3 ? full : .empty
        }
        #expect(out.satisfied && out.polls == 3)
    }

    @Test func failedFetchNeverCountsAsGone() async throws {
        await #expect(throws: (any Error).self) {
            _ = try await UIWaiter.wait(query: UIQuery(label: "x"), gone: true, timeout: 1, clock: FakeClock()) {
                throw AppDevError.parse("boom")
            }
        }
    }

    @Test func backoffCurveStaysWithin250msAnd1s() {
        let d = (0..<10).map { UIWaiter.delay(afterPoll: $0) }
        #expect(d.first == 0.25 && d.max() == 1.0)
        #expect(zip(d, d.dropFirst()).allSatisfy { $0 <= $1 })
    }
}
