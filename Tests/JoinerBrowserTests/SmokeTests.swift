import Foundation
import Testing
@testable import JoinerBrowser

/// Runs a real headless Chrome. Off by default; set JOINER_BROWSER_SMOKE=1 to run it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_BROWSER_SMOKE"] == "1"))
func realChromeSmoke() async throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("joiner-browser-smoke-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = BrowserEngine(baseDir: dir, idleLimit: .seconds(30))
    let page = "data:text/html,<title>Smoke</title><h1>Hello</h1><label>Name <input id=n></label><button onclick=\"document.title='clicked';console.error('boom')\">Go</button><p style='opacity:0'>ghost</p>"
    let t0 = Date()
    func call(_ name: String, _ args: JSONObject = [:]) async -> String {
        let r = await engine.call(name: name, args: args, session: "smoke", projectRoot: nil)
        return r.blocks.map { b -> String in if case .text(let t) = b { return t } else { return "<image>" } }.joined(separator: "\n")
    }
    let open = await call("browser_open", ["url": page])
    print("OPEN:", open)
    #expect(open.contains("Smoke"))
    let snap = await call("browser_snapshot")
    print("SNAP:", snap)
    #expect(snap.contains("button \"Go\""))
    #expect(!snap.contains("text \"ghost\""))
    let fill = await call("browser_fill", ["label": "Name", "value": "Ada"])
    print("FILL:", fill)
    let click = await call("browser_click", ["text": "Go"])
    print("CLICK:", click)
    #expect(click.contains("clicked"))
    #expect(click.contains("boom"))
    let delta = await call("browser_snapshot", ["delta": true])
    print("DELTA:", delta)
    let shot = await engine.call(name: "browser_screenshot", args: [:], session: "smoke", projectRoot: nil)
    #expect(shot.blocks.contains { if case .image = $0 { return true } else { return false } })
    let same = await call("browser_screenshot", ["ifChanged": true])
    print("SHOT2:", same)
    let blocked = await call("browser_open", ["url": "https://example.com"])
    print("BLOCKED:", blocked)
    #expect(blocked.contains("not an allowed origin"))
    let mem = await call("browser_tabs", ["action": "memory"])
    print("MEMORY:", mem)
    print("ELAPSED:", Date().timeIntervalSince(t0))
    await engine.shutdown()
}
