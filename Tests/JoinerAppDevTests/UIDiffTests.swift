import Foundation
import ImageIO
import Testing
@testable import JoinerAppDev

private func el(_ role: String, _ label: String, id: String = "", value: String = "", y: Double = 0, x: Double = 0, w: Double = 100, h: Double = 40,
                interactive: Bool = true, secure: Bool = false) -> UIElement {
    UIElement(ref: "", role: role, label: label, identifier: id, value: value, frame: UIFrame(x: x, y: y, width: w, height: h),
              enabled: true, interactive: interactive, secure: secure)
}
private func screen(_ e: [UIElement], platform: DevicePlatform = .ios) -> UISnapshot {
    UITreeBuilder.finish(e, platform: platform, device: "D", interactiveOnly: false)
}

@Suite struct UIDiffTests {
    @Test func reportsOnlyWhatChanged() {
        let a = screen([el("StaticText", "2 items", id: "count", interactive: false), el("Button", "Add", y: 50), el("Button", "Edit", y: 100), el("Button", "Old", y: 150)])
        let b = screen([el("StaticText", "3 items", id: "count", interactive: false), el("Button", "Add", y: 50), el("Button", "Edit", y: 140), el("Button", "Undo", y: 200)])
            .carryingRefs(from: a)
        let d = UIDiff(from: a, to: b)
        #expect(d.added.map(\.label) == ["Undo"] && d.removed.map(\.label) == ["Old"] && d.changed.count == 1 && d.moved == 1 && d.same == 1)
        let t = d.render()
        #expect(t.contains("+ Button \"Undo\" [ref=e5]"), "\(t)")
        #expect(t.contains("~ StaticText \"3 items\" [id=count] [ref=e1]") && t.contains("was \"2 items\""), "\(t)")
        #expect(t.contains("Gone: \"Old\"") && !t.contains("Add"))
        #expect(UIDiff(from: b, to: b).render() == "Nothing changed on screen.")
    }

    @Test func refsStayWithTheirElementAndAreNeverReused() {
        let a = screen([el("Button", "A"), el("Button", "B", y: 50), el("Button", "C", y: 100)])
        let b = screen([el("Button", "C", y: 60), el("Button", "New")]).carryingRefs(from: a)
        #expect(b.elements.map(\.ref) == ["e3", "e4"])
        // "New" goes and another comes: e4 must not now mean something else.
        let c = screen([el("Button", "C", y: 60), el("Button", "Other")]).carryingRefs(from: b)
        #expect(c.elements.map(\.ref) == ["e3", "e5"])
        #expect(c.element(ref: "e1") == nil && c.element(ref: "e4") == nil)
    }

    @Test func aRepeatedButtonThatMovedLosesItsRef() {
        let a = screen((0..<3).map { el("Button", "Delete", y: Double($0) * 50) })
        let b = screen((0..<3).map { el("Button", "Delete", y: Double($0) * 50 + 25) }).carryingRefs(from: a)
        #expect(b.elements.map(\.ref) == ["e4", "e5", "e6"])
        #expect(!UIDiff(from: a, to: b).render().contains("Gone"))
    }

    @Test func aNewScreenAndTheKeyboardStayShort() {
        let a = screen([el("Button", "Sign in"), el("TextField", "Email", y: 60)])
        let home = screen((0..<80).map { el("Cell", "Row \($0)", y: Double($0) * 10) })
        let t = UIDiff(from: a, to: home).render()
        #expect(t.hasPrefix("New screen:") && t.contains("... 30 more") && t.split(separator: "\n").count == 52)
        let keys = "qwertyuiopasdfghjklzxcvbnm".enumerated().map { el("Button", String($1), y: 600 + Double($0)) }
        let typing = screen([el("Button", "Sign in"), el("TextField", "Email", value: "a", y: 60)] + keys)
        let k = UIDiff(from: a, to: typing).render()
        #expect(k.contains("The keyboard is up.") && k.split(separator: "\n").count == 3, "\(k)")
    }

    @Test func settleWaitsForTwoEqualReadsAndGivesUpAtTheLimit() async throws {
        final class Clock: UIClock, @unchecked Sendable {
            var t = 0.0
            func now() -> Double { t }
            func sleep(seconds: Double) async throws { t += seconds }
        }
        @Sendable func json(_ label: String, x: Int = 0) -> String { "[{\"type\":\"Button\",\"AXLabel\":\"\(label)\",\"frame\":{\"x\":\(x),\"y\":0,\"width\":10,\"height\":10},\"children\":[]}]" }
        actor Script { var n = 0; func next() -> Int { n += 1; return n } }
        let s = Script()
        let before = UITreeBuilder.build(ios: try SimulatorUI.parseDescribeUI(Data(json("Old").utf8)), device: "D", interactiveOnly: false)
        let done = try await UIDriver(runner: DiffRunner { let n = await s.next(); return json(n < 3 ? "Moving" : "Done", x: min(n, 3)) }, clock: Clock())
            .settle(.ios, device: "D", before: before)
        #expect(done.settled && done.snapshot.elements.first?.label == "Done")
        let s2 = Script()
        let never = try await UIDriver(runner: DiffRunner { json("Spin", x: await s2.next()) }, clock: Clock()).settle(.ios, device: "D", before: before, limit: 2)
        #expect(!never.settled && never.elapsed >= 2)
        // A running clock doesn't count as change.
        let s3 = Script()
        let ticking = try await UIDriver(runner: DiffRunner { json("0:0\(await s3.next())") }, clock: Clock()).settle(.ios, device: "D", before: before)
        #expect(ticking.settled)
    }

    @Test func passwordFieldsAreRead() throws {
        let ios = try SimulatorUI.parseDescribeUI(Data(#"[{"type":"TextField","subrole":"AXSecureTextField","AXLabel":"x","frame":{"x":0,"y":0,"width":9,"height":9},"children":[]}]"#.utf8))
        #expect(UITreeBuilder.build(ios: ios, device: "D", interactiveOnly: true).elements.first?.secure == true)
        let android = try UIAutomatorParser.parse(#"<?xml version='1.0'?><hierarchy><node class="android.widget.EditText" password="true" bounds="[0,0][9,9]"/></hierarchy>"#)
        #expect(UITreeBuilder.build(android: android, device: "D", interactiveOnly: true).elements.first?.secure == true)
    }
}

private struct DiffRunner: CommandRunner {
    let answer: @Sendable () async -> String
    func run(_ spec: CommandSpec) async throws -> CommandResult { CommandResult(out: await answer()) }
    func start(_ spec: CommandSpec) async throws -> any RunningCommand { throw AppDevError.invalid("no") }
    func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
}

@Suite struct FlowRecorderTests {
    @Test func recordsIdsThenLabelsThenIndexThenPoints() throws {
        var r = FlowRecorder(platform: .ios)
        let s = screen([el("Button", "Sign in (now)", id: "sign_in"), el("Button", "It's 5$", y: 50), el("Button", "Delete", y: 150), el("Button", "Delete", y: 100), el("Image", "", y: 300, interactive: false)])
        r.record(.launch("com.x.app", arguments: false), screen: nil)
        r.record(.tap(s.elements[0], x: 0, y: 0, hold: nil), screen: s)
        r.record(.tap(nil, x: 50, y: 70, hold: 1), screen: s)          // a point on "It's 5$"
        r.record(.tap(s.elements[2], x: 0, y: 0, hold: nil), screen: s)
        r.record(.tap(nil, x: 500, y: 700, hold: nil), screen: s)
        r.record(.swipe(direction: "up"), screen: nil)
        r.record(.wait(UIQuery(label: "home"), found: el("StaticText", "Home"), gone: false, timeout: 10), screen: s)
        r.record(.key("KEYCODE_BACK"), screen: nil)
        let f = try #require(r.flow(appID: nil))
        #expect(MaestroFlows.validate(f.yaml).isEmpty, "\(MaestroFlows.validate(f.yaml))")
        #expect(f.yaml == """
        appId: com.x.app
        ---
        - launchApp
        - tapOn:
            id: 'sign_in'
        - longPressOn:
            text: 'It''s 5\\$'
        - tapOn:
            text: 'Delete'
            index: 1
        - tapOn:
            point: '500,700'
        - swipe:
            direction: UP
        - extendedWaitUntil:
            visible:
              text: 'Home'
            timeout: 10000
        - back

        """, "\(f.yaml)")
        #expect(f.notes.contains { $0.hasPrefix("1 step(s) use coordinates") })
    }

    @Test func secretsNeverReachTheFile() throws {
        let email = el("TextField", "Email"), pass = el("TextField", "Contraseña", y: 50, secure: true), button = el("Button", "Go", y: 90)
        let s = screen([email, pass, button])
        var r = FlowRecorder(platform: .ios)
        r.record(.launch("a.b", arguments: false), screen: nil)
        r.record(.type("me@x.com", field: s.elements[0], pressReturn: true), screen: s)
        // Return may have moved the focus to the password field.
        r.record(.type("hunter2", field: nil, pressReturn: false), screen: s)
        r.record(.tap(s.elements[1], x: 0, y: 0, hold: nil), screen: s)
        r.record(.type("hunter2", field: nil, pressReturn: false), screen: s)
        r.record(.type("other-pw", field: s.elements[1], pressReturn: false), screen: s)
        // The field now shows it, as a "show password" field would.
        r.record(.tap(el("TextField", "hunter2", y: 50), x: 5, y: 60, hold: nil), screen: s)
        r.record(.type("no screen", field: nil, pressReturn: false), screen: nil)
        r.record(.open("app://login?code=abc123"), screen: nil)
        let f = try #require(r.flow(appID: nil))
        for secret in ["hunter2", "other-pw", "no screen", "abc123"] { #expect(!f.yaml.contains(secret), "\(secret)") }
        #expect(f.yaml.contains("- inputText: 'me@x.com'") && f.yaml.contains("${PASSWORD}") && f.yaml.contains("${PASSWORD_2}"))
        #expect(MaestroFlows.validate(f.yaml).isEmpty)
        // Fields named like a secret count too, and so does every field where the platform can't say.
        #expect(FlowRecorder.isSecret(el("EditText", "Card number")) && FlowRecorder.isSecret(el("EditText", "", id: "com.x:id/otp")) && !FlowRecorder.isSecret(email))
        var sim = FlowRecorder(platform: .android, marksSecureFields: false)
        sim.record(.type("plain", field: email, pressReturn: false), screen: s)
        #expect(sim.flow(appID: "a.b")?.yaml.contains("plain") == false)
        #expect(sim.flow(appID: nil) == nil)
    }

    @Test func checksAndEarlierStepsDontShowASecretEither() throws {
        let pass = el("TextField", "Password", id: "password_field", secure: true), s = screen([pass])
        var r = FlowRecorder(platform: .ios)
        r.record(.launch("a.b", arguments: false), screen: nil)
        r.record(.check(UIQuery(label: "it's me"), found: nil, visible: true), screen: s)   // before it was known
        r.record(.tap(s.elements[0], x: 0, y: 0, hold: nil), screen: s)
        r.record(.type("it's me", field: nil, pressReturn: false), screen: s)
        r.record(.check(UIQuery(label: "it's me"), found: nil, visible: true), screen: s)
        r.record(.wait(UIQuery(label: "it's me"), found: nil, gone: false, timeout: 1), screen: s)
        let f = try #require(r.flow(appID: nil))
        #expect(f.yaml == "appId: a.b\n---\n- launchApp\n- tapOn:\n    id: 'password_field'\n- inputText: ${PASSWORD}\n", "\(f.yaml)")
        #expect(!f.notes.joined().contains("me'") && f.notes.contains { $0.contains("left out because") })
    }

    @Test func flowRunPassesVariables() {
        let a = MaestroTool.testArguments(file: "f.yaml", platform: .ios, device: "D", junitPath: "j", debugDir: "d", env: ["PASSWORD=x"])
        #expect(Array(a.prefix(8)) == ["--platform", "ios", "--device", "D", "test", "-e", "PASSWORD=x", "f.yaml"])
    }
}

@Suite struct ContactSheetTests {
    @Test func drawsEveryKindOfCell() throws {
        let png = try #require(ContactSheet(title: "t", rows: ["a"], columns: ["b"], cells: [[.none]]).render(cellHeight: 300))   // any picture
        let rows = ["Home", "Settings"], columns = ["iPhone 17\ndark", "Pixel 9", "iPad"]
        let sheet = ContactSheet(title: "Proof sheet", rows: rows, columns: columns,
                                 cells: [[.picture(png), .failed("The app isn't running after launch."), .none], [.picture(png), .picture(Data([1])), .none]])
        let out = try #require(sheet.render(cellHeight: 400))
        let size = try #require(ScreenshotSpec.pngInfo(out)?.size)
        #expect(size.width > 600 && size.height > 900)
        if let to = ProcessInfo.processInfo.environment["JOINER_SHEET_OUT"] { try out.write(to: URL(fileURLWithPath: to)) }
        #expect(ContactSheet(title: "", rows: [], columns: [], cells: []).render() == nil)
        // Eight screens on one phone go across, not down.
        let tall = ContactSheet(title: "", rows: (0..<8).map(String.init), columns: ["x"], cells: (0..<8).map { _ in [.none] })
        #expect(tall.oriented.columns.count == 8)
    }
}
