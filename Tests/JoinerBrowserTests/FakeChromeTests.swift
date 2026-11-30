import Foundation
import Testing
@testable import JoinerBrowser

/// A stand-in for Chrome: a script that speaks just enough CDP on fds 3 and 4 (the debugging pipe) for the
/// engine to launch it, open tabs and navigate. It lets the browser tool paths run in every test run, with
/// no real Chrome, so an actor-isolation mistake (Nov 3: "Incorrect actor executor assumption; expected
/// JoinerBrowser.BrowserContext executor" killed joinerd on browser_open) fails here instead of in the daemon.
private let fakeChromeSource = #"""
#!/usr/bin/python3
import os, sys, json
rd, wr = os.fdopen(3, 'rb', 0), os.fdopen(4, 'wb', 0)
urls, n = {}, 0
def send(o): wr.write(json.dumps(o).encode() + b'\0')
buf = b''
while True:
    chunk = rd.read(65536)
    if not chunk: break
    buf += chunk
    while b'\0' in buf:
        raw, buf = buf.split(b'\0', 1)
        if not raw: continue
        m = json.loads(raw); mid = m['id']; method = m['method']; p = m.get('params', {}); sid = m.get('sessionId')
        res = {}
        if method == 'Target.getTargets': res = {'targetInfos': []}
        elif method == 'Target.createBrowserContext': n += 1; res = {'browserContextId': 'ctx%d' % n}
        elif method == 'Target.createTarget': n += 1; res = {'targetId': 'T%d' % n}
        elif method == 'Target.attachToTarget': res = {'sessionId': 'S' + p['targetId']}
        elif method == 'Page.navigate':
            urls[sid] = p['url']; res = {'frameId': 'F', 'loaderId': 'L%d' % n}
        elif method == 'Runtime.evaluate' and 'location.href' in p.get('expression', ''):
            res = {'result': {'type': 'object', 'value': [urls.get(sid, 'about:blank'), 'Fake page']}}
        send({'id': mid, 'result': res})
        if method in ('Page.navigate', 'Page.reload'):
            send({'method': 'Page.loadEventFired', 'sessionId': sid, 'params': {'timestamp': 1}})
        if method == 'Browser.close': sys.exit(0)
"""#

@Suite(.serialized) struct FakeChromeTests {
    func makeEngine() throws -> (BrowserEngine, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("joiner-fake-chrome-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent("fake-chrome")
        try fakeChromeSource.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        return (BrowserEngine(baseDir: dir.appendingPathComponent("data"), idleLimit: .seconds(60), executable: exe), dir)
    }

    func text(_ r: BrowserToolResult) -> String {
        r.blocks.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// Opens pages from several sessions at once, in new tabs and the same tab, reloads and lists tabs.
    /// Every call hops between the engine, the context, the CDP connection and its reader; none may crash
    /// the process or fail.
    @Test func browserToolsHopActorsWithoutCrashing() async throws {
        let (engine, dir) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = await engine.call(name: "browser_open", args: ["url": "data:text/html,<title>x</title>"], session: "s0", projectRoot: nil)
        #expect(first.ok, "\(text(first))")
        #expect(text(first).contains("Opened."), "\(text(first))")

        await withTaskGroup(of: (String, BrowserToolResult).self) { group in
            for i in 0..<4 {
                group.addTask {
                    let s = "s\(i)"
                    let a = await engine.call(name: "browser_open", args: ["url": "data:text/html,page\(i)"], session: s, projectRoot: nil)
                    let b = await engine.call(name: "browser_open", args: ["url": "data:text/html,second\(i)", "newTab": true], session: s, projectRoot: nil)
                    let c = await engine.call(name: "browser_tabs", args: [:], session: s, projectRoot: nil)
                    return (s, a.ok && b.ok && c.ok ? c : BrowserToolResult.fail("\(s): \(a.blocks) \(b.blocks) \(c.blocks)"))
                }
            }
            for await (s, r) in group { #expect(r.ok, "\(s): \(text(r))") }
        }
        let reload = await engine.call(name: "browser_reload", args: [:], session: "s1", projectRoot: nil)
        #expect(reload.ok, "\(text(reload))")
        #expect(await engine.contextIDs().count == 4)
        await engine.endSession("s1")
        #expect(await engine.contextIDs().count == 3)
        await engine.shutdown()
    }

    @Test func blockedOriginFailsCleanlyAndEngineKeepsWorking() async throws {
        let (engine, dir) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocked = await engine.call(name: "browser_open", args: ["url": "https://example.com"], session: "a", projectRoot: nil)
        #expect(!blocked.ok && text(blocked).contains("not an allowed origin"), "\(text(blocked))")
        let ok = await engine.call(name: "browser_open", args: ["url": "data:text/html,hi"], session: "a", projectRoot: nil)
        #expect(ok.ok, "\(text(ok))")
        await engine.shutdown()
    }
}
