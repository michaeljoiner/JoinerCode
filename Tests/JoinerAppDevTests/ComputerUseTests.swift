import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SQLite3
import Testing
import JoinerProtocol
@testable import JoinerAppDev

/// Background computer use: tree text, coordinate mapping, approvals and leases, the sentinel list, keys,
/// and a live run against TextEdit when this process has Accessibility.
@Suite struct ComputerUseTests {
    // MARK: Tree text

    @Test func treeFoldsEmptyContainersAndShowsRefsAndState() {
        let field = CUNode(ref: "a4", role: "AXTextField", label: "Name", value: "Ada", focused: true,
                           frame: CGRect(x: 10, y: 20, width: 200, height: 22), actions: ["AXConfirm"])
        let save = CUNode(ref: "a5", role: "AXButton", label: "Save", enabled: false, actions: ["AXPress"])
        let spacer = CUNode(ref: "a6", role: "AXGroup")
        let wrapper = CUNode(ref: "a3", role: "AXGroup", children: [CUNode(ref: "a7", role: "AXGroup", children: [field, save, spacer])])
        let root = CUNode(ref: "a1", role: "AXWindow", label: "Untitled", children: [wrapper])
        let text = CUTreeText.render(root)
        #expect(text == """
        - window "Untitled" [a1]
          - group [a7]
            - textfield "Name" [a4] = "Ada" @10,20 200x22 focused actions:Confirm
            - button "Save" [a5] disabled
        """)
    }

    @Test func treeCapsLinesAndCountsTheRest() {
        let kids = (0..<10).map { CUNode(ref: "b\($0)", role: "AXButton", label: "B\($0)", actions: ["AXPress"]) }
        let text = CUTreeText.render(CUNode(ref: "r", role: "AXWindow", label: "W", children: kids), maxLines: 4)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 5)
        #expect(lines.last == "(7 more elements not shown: snapshot a ref to see its subtree)")
    }

    @Test func treeTextIsOneLineAndClipped() {
        #expect(CUTreeText.clip("a\nb \"c\"") == "a b 'c'")
        #expect(CUTreeText.clip(String(repeating: "x", count: 200)).count == CUTreeText.maxText)
        #expect(CUTreeText.roleName("AXStaticText") == "text")
        #expect(CUTreeText.roleName("AXSomethingNew") == "somethingNew")
        let secure = CUNode(ref: "a9", role: "AXTextField", subrole: "AXSecureTextField", label: "Password")
        #expect(CUTreeText.line(secure) == "- textfield(secure) \"Password\" [a9]")
    }

    // MARK: Coordinates

    @Test func screenshotPixelsMapBackToScreenPoints() throws {
        // A 1600x1000 pt window on a Retina display: 3200 px native, sent at 1280 px.
        let map = CUImageMap(windowFrame: CGRect(x: 100, y: 50, width: 1600, height: 1000), pixelScale: 2)
        #expect(map.imageWidth == 1280 && map.imageHeight == 800)
        let p = try #require(map.screenPoint(imageX: 640, imageY: 400))
        #expect(p == CGPoint(x: 900, y: 550))
        #expect(map.screenPoint(imageX: 0, imageY: 0) == CGPoint(x: 100, y: 50))
        #expect(map.screenPoint(imageX: 1281, imageY: 10) == nil)
        #expect(map.screenPoint(imageX: -1, imageY: 10) == nil)
        #expect(map.imageRect(screenRect: CGRect(x: 100, y: 50, width: 1600, height: 1000)) == CGRect(x: 0, y: 0, width: 1280, height: 800))
    }

    @Test func smallWindowsAreNotUpscaled() {
        let map = CUImageMap(windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300), pixelScale: 2)
        #expect(map.imageWidth == 800 && map.imageHeight == 600)
        #expect(map.scaleX == 0.5)
        #expect(map.screenPoint(windowX: 10, windowY: 10) == CGPoint(x: 10, y: 10))
        #expect(map.screenPoint(windowX: 500, windowY: 10) == nil)
    }

    // MARK: Approvals and leases

    @Test func approvalsArePerSessionAndApp() {
        var c = CUControl()
        #expect(c.decision(session: "s1", app: "com.apple.TextEdit") == .unasked)
        #expect(c.acquire(session: "s1", app: "com.apple.TextEdit", appName: "TextEdit") == .notApproved)
        c.record(session: "s1", app: "com.apple.TextEdit", allowed: true)
        c.record(session: "s2", app: "com.apple.TextEdit", allowed: true)
        c.record(session: "s1", app: "com.apple.Notes", allowed: false)
        #expect(c.decision(session: "s1", app: "com.apple.Notes") == .denied)
        #expect(c.decision(session: "s2", app: "com.apple.Notes") == .unasked)
        #expect(c.acquire(session: "s1", app: "com.apple.TextEdit", appName: "TextEdit") == .acquired(fresh: true))
        #expect(c.acquire(session: "s1", app: "com.apple.TextEdit", appName: "TextEdit") == .acquired(fresh: false))
        #expect(c.acquire(session: "s2", app: "com.apple.TextEdit", appName: "TextEdit") == .heldBy(session: "s1"))
        // Release keeps the approval, so s1 can take it again without asking; s2 gets it once free.
        #expect(c.release(session: "s1").map(\.app) == ["com.apple.TextEdit"])
        #expect(c.decision(session: "s1", app: "com.apple.TextEdit") == .allowed)
        #expect(c.acquire(session: "s2", app: "com.apple.TextEdit", appName: "TextEdit") == .acquired(fresh: true))
    }

    @Test func ownerStopTakesLeaseAndApproval() {
        var c = CUControl()
        for s in ["s1", "s2"] { c.record(session: s, app: "a.\(s)", allowed: true) }
        _ = c.acquire(session: "s1", app: "a.s1", appName: "A")
        _ = c.acquire(session: "s2", app: "a.s2", appName: "B")
        c.setCard("card-1", app: "a.s1")
        #expect(c.lease(app: "a.s1")?.cardID == "card-1")
        let stopped = c.stop(app: "a.s1")
        #expect(stopped.map(\.cardID) == ["card-1"])
        #expect(c.decision(session: "s1", app: "a.s1") == .unasked)
        #expect(c.lease(app: "a.s2") != nil)
        #expect(c.stop().count == 1)
        #expect(c.leases.isEmpty)
    }

    @Test func sessionEndForgetsEverything() {
        var c = CUControl()
        c.record(session: "s1", app: "x", allowed: true)
        _ = c.acquire(session: "s1", app: "x", appName: "X")
        #expect(c.sessionEnded("s1").count == 1)
        #expect(c.decision(session: "s1", app: "x") == .unasked)
    }

    // MARK: Policy

    @Test func sentinelsAndRefusals() {
        #expect(CUPolicy.sentinel(bundleID: "com.apple.Terminal") == .shell)
        #expect(CUPolicy.sentinel(bundleID: "com.googlecode.iterm2") == .shell)
        #expect(CUPolicy.sentinel(bundleID: "com.mitchellh.ghostty") == .shell)
        #expect(CUPolicy.sentinel(bundleID: "com.apple.finder") == .files)
        #expect(CUPolicy.sentinel(bundleID: "com.apple.systempreferences") == .settings)
        #expect(CUPolicy.sentinel(bundleID: "com.apple.keychainaccess") == .secrets)
        #expect(CUPolicy.sentinel(bundleID: "com.1password.1password") == .secrets)
        #expect(CUPolicy.sentinel(bundleID: "com.example.SomeBitwardenFork") == .secrets)
        #expect(CUPolicy.sentinel(bundleID: "com.apple.TextEdit") == nil)
        #expect(CUPolicy.sentinel(bundleID: nil) == nil)
        #expect(CUPolicy.refusal(bundleID: "com.joinercode.mac", pid: 1, ownPID: 2) != nil)
        #expect(CUPolicy.refusal(bundleID: "com.joinercode.anything", pid: 1, ownPID: 2) != nil)
        #expect(CUPolicy.refusal(bundleID: "com.apple.TextEdit", pid: 7, ownPID: 7) != nil)
        #expect(CUPolicy.refusal(bundleID: "com.apple.TextEdit", pid: 1, ownPID: 2) == nil)
        for s in [CUPolicy.Sentinel.shell, .files, .settings, .secrets] { #expect(!s.warning.contains("\u{2014}")) }
    }

    // MARK: Keys

    @Test func keyCombosParse() throws {
        let save = try CUKeyCombo.parse("cmd+shift+s").get()
        #expect(save.keyCode == 1 && save.flags == [.maskCommand, .maskShift])
        #expect(try CUKeyCombo.parse("Return").get() == CUKeyCombo(keyCode: 36, flags: []))
        #expect(try CUKeyCombo.parse("ctrl-alt-f5").get() == CUKeyCombo(keyCode: 96, flags: [.maskControl, .maskAlternate]))
        #expect(try CUKeyCombo.parse("cmd++").get() == CUKeyCombo(keyCode: 24, flags: .maskCommand))
        if case .failure(let e) = CUKeyCombo.parse("hyper+x") { #expect(e.message.contains("hyper")) } else { Issue.record("parsed hyper") }
        if case .failure = CUKeyCombo.parse("cmd+nosuchkey") {} else { Issue.record("parsed an unknown key") }
    }

    @Test func menuTitlesMatchLoosely() {
        #expect(CUAX.menuTitle("Save As…") == CUAX.menuTitle("save as"))
        #expect(CUAX.menuTitle("Open...") == "open")
    }

    // MARK: Engine policy (no Accessibility needed)

    actor Cards {
        var asked: [(session: String, app: String, warning: String?)] = []
        var shown: [String] = []
        var ended: [String] = []
        var answer = true
        func ask(_ s: String, _ a: String, _ w: String?) -> Bool { asked.append((s, a, w)); return answer }
        func show(_ app: String) -> String { shown.append(app); return "card-\(shown.count)" }
        func end(_ id: String) { ended.append(id) }
        func set(answer: Bool) { self.answer = answer }
    }

    func engine(_ cards: Cards) async -> CUEngine {
        let e = CUEngine(requireAccessibility: false)
        await e.setHost(CUHost(approve: { await cards.ask($0, $1, $2) },
                               showControl: { _, app, _ in await cards.show(app) },
                               endCard: { id in Task { await cards.end(id) } },
                               sessionLabel: { "agent \($0)" }))
        return e
    }

    /// Finder is always running, so it stands in for "an app" here. Nothing is clicked or typed.
    @Test func engineAsksOnceWarnsAndLeasesOneAgentPerApp() async throws {
        let cards = Cards()
        let e = await engine(cards)
        let a = await e.launch(session: "s1", app: "com.apple.finder", documentPath: nil)
        #expect(a.ok, "\(a.text)")
        let b = await e.launch(session: "s1", app: "Finder", documentPath: nil)
        #expect(b.ok)
        let asked = await cards.asked
        #expect(asked.count == 1)
        #expect(asked.first?.warning == CUPolicy.Sentinel.files.warning)
        #expect(await cards.shown == ["Finder"])
        let other = await e.launch(session: "s2", app: "Finder", documentPath: nil)
        #expect(!other.ok && other.text.contains("agent s1"))
        let released = await e.release(session: "s1", app: "Finder")
        #expect(released.ok && released.text.contains("Released Finder"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await cards.ended == ["card-1"])
        let now = await e.launch(session: "s2", app: "Finder", documentPath: nil)
        #expect(now.ok)
        #expect(await e.stopAll() == 1)
        #expect(await e.holders().isEmpty)
    }

    @Test func engineRemembersADenial() async {
        let cards = Cards()
        await cards.set(answer: false)
        let e = await engine(cards)
        let first = await e.launch(session: "s1", app: "Finder", documentPath: nil)
        #expect(!first.ok && first.text.contains("didn't allow"))
        let second = await e.snapshot(session: "s1", app: "Finder", window: nil, ref: nil, scope: nil, maxLines: nil)
        #expect(!second.ok && second.text.contains("denied"))
        #expect(await cards.asked.count == 1)
    }

    @Test func engineRefusesWithoutSessionOrApp() async {
        let e = CUEngine(requireAccessibility: false)
        #expect(await e.snapshot(session: nil, app: "Finder", window: nil, ref: nil, scope: nil, maxLines: nil).text.contains("agent session"))
        #expect(await e.click(session: "s", app: "No Such App 123", ref: "a1", x: nil, y: nil, space: nil, button: nil, count: nil,
                              window: nil, foreground: false).text.contains("No running app"))
    }

    @Test func missingAccessibilityIsAClearError() async {
        guard !AXIsProcessTrusted() else { return }
        let r = await CUEngine().snapshot(session: "s", app: "Finder", window: nil, ref: nil, scope: nil, maxLines: nil)
        #expect(!r.ok && r.text.contains(DaemonAccess.Panes.control) && r.text.contains("owner"))
    }

    // MARK: Live (TextEdit)

    /// Needs Accessibility for the test process (and TextEdit not already open, so no real document is
    /// touched). Creates an untitled document, types, chooses a menu item, reads the text back, empties
    /// and closes it, and checks the pointer and the front app never changed.
    @Test(.enabled(if: AXIsProcessTrusted() && NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty,
                   "Skipped: needs Accessibility for the test runner and TextEdit closed"))
    func liveTextEditInTheBackground() async throws {
        let cards = Cards()
        let e = await engine(cards)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let mouse = NSEvent.mouseLocation

        // No window restoration: only the document made here is ever open.
        let launch = await e.launch(session: "live", app: "TextEdit", documentPath: nil, arguments: ["-ApplePersistenceIgnoreState", "YES"])
        #expect(launch.ok, "\(launch.text)")
        let new = await e.menu(session: "live", app: "TextEdit", path: ["File", "New"])
        #expect(new.ok, "\(new.text)")
        let typed = await e.type(session: "live", app: "TextEdit", text: "hello from joiner", ref: nil, replace: false, submit: false)
        #expect(typed.ok && typed.text.contains("accessibility"), "\(typed.text)")
        let wait = await e.waitFor(session: "live", app: "TextEdit", text: "hello from joiner", ref: nil, gone: false, timeout: 5)
        #expect(wait.ok, "\(wait.text)")
        let snap = await e.snapshot(session: "live", app: "TextEdit", window: nil, ref: nil, scope: nil, maxLines: nil)
        #expect(snap.text.contains("textarea [a") && snap.text.contains("= \"hello from joiner\""), "\(snap.text)")
        // A ref click: the toolbar's bold checkbox, pressed through accessibility, reports its new value.
        let boldLine = snap.text.split(separator: "\n").first { $0.contains("checkbox \"bold\"") }
        let boldRef = boldLine.flatMap { l in l.range(of: "[a").flatMap { s in l[s.upperBound...].firstIndex(of: "]").map { "a" + l[s.upperBound..<$0] } } }
        let bold = await e.click(session: "live", app: "TextEdit", ref: boldRef, x: nil, y: nil, space: nil, button: nil, count: nil,
                                 window: nil, foreground: false)
        #expect(bold.ok && bold.text.contains("AXPress") && bold.text.contains("checkbox \"bold\""), "\(bold.text)")
        // A coordinate click in window points on the same checkbox: found by hit-testing, pressed through AX.
        if let l = boldLine, let m = l.firstMatch(of: /@(-?\d+),(-?\d+) (\d+)x(\d+)/),
           let x = Double(m.1), let y = Double(m.2), let w = Double(m.3), let h = Double(m.4) {
            let at = await e.click(session: "live", app: "TextEdit", ref: nil, x: x + w / 2, y: y + h / 2, space: "window",
                                   button: nil, count: nil, window: nil, foreground: false)
            #expect(at.ok && at.text.contains("Pressed") && at.text.contains("checkbox \"bold\""), "\(at.text)")
        } else { Issue.record("no bold checkbox frame in \(snap.text)") }
        if CGPreflightScreenCaptureAccess() {
            let shot = await e.screenshot(session: "live", app: "TextEdit", window: nil)
            #expect(shot.ok && (shot.jpeg?.count ?? 0) > 1_000, "\(shot.text)")
        }
        await discardAndQuit(e)

        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
        #expect(NSEvent.mouseLocation == mouse)
        #expect(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty)
        _ = await e.release(session: "live", app: nil)
    }

    /// Closes the scratch document with its window's close button (a background app has no key window, so
    /// File > Close would go nowhere), discards it with "Delete" on TextEdit's keep-or-delete sheet, and quits.
    func discardAndQuit(_ e: CUEngine) async { await discardAndQuitAs(e, session: "live") }

    func discardAndQuitAs(_ e: CUEngine, session: String) async {
        func press(_ marker: String) async -> Bool {
            let tree = await e.snapshot(session: session, app: "TextEdit", window: nil, ref: nil, scope: "app", maxLines: 400)
            guard let line = tree.text.split(separator: "\n").first(where: { $0.contains(marker) }),
                  let s = line.range(of: "[a"), let end = line[s.upperBound...].firstIndex(of: "]") else { return false }
            return await e.click(session: session, app: "TextEdit", ref: "a" + line[s.upperBound..<end], x: nil, y: nil, space: nil,
                                 button: nil, count: nil, window: nil, foreground: false).ok
        }
        _ = await press("button(close)")
        _ = await e.waitFor(session: session, app: "TextEdit", text: "Delete", ref: nil, gone: false, timeout: 3)
        _ = await press("button \"Delete\"")
        _ = await e.menu(session: session, app: "TextEdit", path: ["TextEdit", "Quit TextEdit"])
        for _ in 0..<30 where !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Old path rows for joinerd (`CULeftoverGrants`), read from a TCC-shaped database.
struct LeftoverGrantTests {
    @Test func findsOnlyJoinerdPathRows() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tcc-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER);
        INSERT INTO access VALUES ('kTCCServiceAccessibility', '/Apps/JoinerCode.app/Contents/Helpers/joinerd', 1);
        INSERT INTO access VALUES ('kTCCServiceScreenCapture', '/repo/.build/release/joinerd', 1);
        INSERT INTO access VALUES ('kTCCServiceAccessibility', 'com.joinercode.joinerd', 0);
        INSERT INTO access VALUES ('kTCCServiceAccessibility', '/usr/local/bin/other', 1);
        INSERT INTO access VALUES ('kTCCServiceCamera', '/x/joinerd', 1);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let rows = try #require(CULeftoverGrants.read(url.path))
        #expect(rows.map(\.service).sorted() == [DaemonAccess.Panes.control, DaemonAccess.Panes.screen].sorted())
        #expect(CULeftoverGrants.note(rows)?.contains(DaemonAccess.Panes.control) == true)
        #expect(CULeftoverGrants.note([]) == nil && CULeftoverGrants.note(nil) == nil)
    }
}
