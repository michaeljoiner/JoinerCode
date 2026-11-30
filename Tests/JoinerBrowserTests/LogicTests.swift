import Foundation
import Testing
import Synchronization
@testable import JoinerBrowser

// MARK: framing and connection

@Test func frameDecoderSplitsOnNulAcrossChunks() {
    var d = CDPFrameDecoder()
    #expect(d.feed(Data(#"{"id":1}"#.utf8)).isEmpty)
    var chunk = Data([0])
    chunk.append(Data(#"{"id":2}"#.utf8))
    let first = d.feed(chunk)
    #expect(first.map { String(decoding: $0, as: UTF8.self) } == [#"{"id":1}"#])
    var tail = Data([0, 0])
    tail.append(Data(#"{"id":3}"#.utf8))
    tail.append(0)
    let rest = d.feed(tail)
    #expect(rest.map { String(decoding: $0, as: UTF8.self) } == [#"{"id":2}"#, #"{"id":3}"#])
}

@Test func frameEncodeEndsWithNul() throws {
    let data = try CDPFrameDecoder.encode(["id": 1, "method": "Browser.getVersion"])
    #expect(data.last == 0)
    #expect(data.dropLast().filter { $0 == 0 }.isEmpty)
}

@Test func connectionMatchesRepliesEventsAndErrors() async throws {
    var toConn: [Int32] = [0, 0]     // fake Chrome writes, connection reads
    var fromConn: [Int32] = [0, 0]   // connection writes, fake Chrome reads
    #expect(pipe(&toConn) == 0 && pipe(&fromConn) == 0)
    let conn = CDPConnection.make(readFD: toConn[0], writeFD: fromConn[1])
    let events = await conn.events()

    let fakeRead = fromConn[0], fakeWrite = toConn[1]
    let fake = Task.detached {
        var dec = CDPFrameDecoder()
        var buf = [UInt8](repeating: 0, count: 4096)
        var seen = 0
        while seen < 2 {
            let n = read(fakeRead, &buf, buf.count)
            if n <= 0 { break }
            for m in dec.feed(Data(buf[0..<n])) {
                guard let obj = (try? JSONSerialization.jsonObject(with: m)) as? [String: Any], let id = obj["id"] as? Int else { continue }
                seen += 1
                var reply: [String: Any] = ["id": id]
                if obj["method"] as? String == "Bad.method" { reply["error"] = ["code": -32601, "message": "not found"] }
                else { reply["result"] = ["echo": obj["method"] ?? "", "session": obj["sessionId"] ?? ""] }
                if id == 1 {
                    let ev = try CDPFrameDecoder.encode(["method": "Page.loadEventFired", "params": ["timestamp": 1.5], "sessionId": "S1"])
                    _ = ev.withUnsafeBytes { write(fakeWrite, $0.baseAddress, ev.count) }
                }
                let out = try CDPFrameDecoder.encode(reply)
                _ = out.withUnsafeBytes { write(fakeWrite, $0.baseAddress, out.count) }
            }
        }
    }

    let r = try await conn.send("Page.enable", sessionId: "S1")
    #expect(r.string("echo") == "Page.enable")
    #expect(r.string("session") == "S1")
    var it = events.makeAsyncIterator()
    let ev = await it.next()
    #expect(ev?.method == "Page.loadEventFired")
    #expect(ev?.sessionId == "S1")
    await #expect(throws: CDPError.self) { _ = try await conn.send("Bad.method") }
    try await fake.value
    await conn.terminate()
    close(fromConn[0]); close(toConn[1])
}

@Test func connectionTimesOutWhenChromeIsSilent() async throws {
    var a: [Int32] = [0, 0], b: [Int32] = [0, 0]
    #expect(pipe(&a) == 0 && pipe(&b) == 0)
    let conn = CDPConnection.make(readFD: a[0], writeFD: b[1])
    await #expect(throws: CDPError.self) { _ = try await conn.send("Never.answers", timeout: .milliseconds(100)) }
    await conn.terminate()
    close(a[1]); close(b[0])
}

// MARK: accessibility snapshot

private func ax(_ id: String, _ role: String, _ name: String = "", backend: Int? = nil, children: [String] = [],
                ignored: Bool = false, props: [String: Any] = [:], value: String? = nil) -> JSONObject {
    var d: [String: Any] = ["nodeId": id, "ignored": ignored, "role": ["type": "role", "value": role], "childIds": children]
    if !name.isEmpty { d["name"] = ["type": "computedString", "value": name] }
    if let value { d["value"] = ["type": "string", "value": value] }
    if let backend { d["backendDOMNodeId"] = backend }
    d["properties"] = props.map { ["name": $0.key, "value": ["type": "token", "value": $0.value]] as [String: Any] }
    return JSONObject(d)
}

private func sampleTree() -> [JSONObject] {
    [
        ax("1", "RootWebArea", "Shop", children: ["2", "3", "6", "9"]),
        ax("2", "generic", children: ["3"]),
        ax("3", "heading", "Cart", backend: 10, children: ["4"], props: ["level": 2]),
        ax("4", "StaticText", "Cart", backend: 11),
        ax("6", "button", "Pay now", backend: 12, children: ["7"], props: ["disabled": true]),
        ax("7", "StaticText", "Pay now", backend: 13),
        ax("9", "textbox", "Email", backend: 14, props: ["required": true], value: "a@b.co"),
    ]
}

@Test func axTreeRendersCompactLinesWithRefsAndStates() {
    var refs = RefTable()
    let lines = SnapshotRenderer.render(axNodes: sampleTree(), refs: &refs)
    #expect(lines.contains(#"- heading "Cart" [ref=e1] [level=2]"#))
    #expect(lines.contains(#"- button "Pay now" [ref=e2] [disabled]"#))
    #expect(lines.contains(#"- textbox "Email" [ref=e3] [required] [value="a@b.co"]"#))
    #expect(!lines.contains { $0.contains("text \"Cart\"") })      // repeats the heading name
    #expect(!lines.contains { $0.contains("text \"Pay now\"") })
}

@Test func interactiveOnlyKeepsControls() {
    var refs = RefTable()
    let lines = SnapshotRenderer.render(axNodes: sampleTree(), options: SnapshotOptions(interactiveOnly: true), refs: &refs)
    #expect(lines.count == 2)
    #expect(lines.allSatisfy { $0.hasPrefix("- ") })
}

@Test func scopeLimitsToSubtree() {
    var refs = RefTable()
    let lines = SnapshotRenderer.render(axNodes: sampleTree(), options: SnapshotOptions(scopeBackendNode: 12), refs: &refs)
    #expect(lines == [#"- button "Pay now" [ref=e1] [disabled]"#])
}

@Test func hiddenNodesAreExcluded() {
    var refs = RefTable()
    let tree = [
        ax("1", "RootWebArea", "p", children: ["2", "3", "4"]),
        ax("2", "StaticText", "visible text", backend: 20),
        ax("3", "StaticText", "secret offscreen text", backend: 21),
        ax("4", "generic", "faded", backend: 22, children: ["5"]),
        ax("5", "StaticText", "child of faded", backend: 23),
    ]
    let hidden = HiddenNodes(skip: [21], skipTree: [22])
    let lines = SnapshotRenderer.render(axNodes: tree, hidden: hidden, refs: &refs)
    #expect(lines == [#"- text "visible text""#])
}

@Test func domSnapshotFindsZeroSizeOffscreenAndTransparent() {
    let snap = JSONObject([
        "strings": ["1", "0"],
        "documents": [[
            "nodes": ["parentIndex": [-1, 0, 1, 1, 0], "backendNodeId": [100, 101, 102, 103, 104]],
            "layout": [
                "nodeIndex": [0, 1, 2, 3, 4],
                "bounds": [[0, 0, 800, 600], [0, 0, 0, 0], [-500, 0, 100, 20], [10, 10, 100, 20], [0, 0, 50, 50]],
                "styles": [[0], [0], [0], [0], [1]],
            ],
        ]],
    ])
    let h = HiddenNodes.from(domSnapshot: snap)
    #expect(h.skip == [101, 102])
    #expect(h.skipTree == [104])
}

@Test func deltaReportsOnlyChanges() {
    let old = ["- heading \"Cart\" [ref=e1]", "- button \"Pay\" [ref=e2]", "  - text \"Total 5\""]
    let new = ["- heading \"Cart\" [ref=e1]", "  - button \"Pay\" [ref=e2]", "  - text \"Total 7\""]
    let d = SnapshotDiff.delta(old: old, new: new)
    #expect(d.added == [#"- text "Total 7""#])
    #expect(d.removed == [#"- text "Total 5""#])
    #expect(SnapshotDiff.render(added: [], removed: [], total: 3, maxChars: 500).hasPrefix("No changes"))
    #expect(SnapshotDiff.render(added: d.added, removed: d.removed, total: 3, maxChars: 500).contains("+ - text \"Total 7\""))
}

@Test func cappedTruncatesWithHint() {
    let lines = (0..<100).map { "- link \"item \($0)\" [ref=e\($0)]" }
    let out = SnapshotRenderer.capped(lines, maxChars: 300)
    #expect(out.count < 500)
    #expect(out.contains("truncated"))
}

@Test func refsAreStableAndStaleAfterInvalidate() {
    var t = RefTable()
    let a = t.ref(for: 500), b = t.ref(for: 600)
    #expect(a == 1 && b == 2)
    #expect(t.ref(for: 500) == 1)
    #expect(t.node(forRef: "e2") == 600)
    #expect(t.node(forRef: "2") == 600)
    #expect(t.node(forRef: "[ref=e1]") == 500)
    #expect(t.node(forRef: "e9") == nil)
    t.invalidate()
    #expect(t.node(forRef: "e1") == nil)
    #expect(t.ref(for: 700) == 3)    // numbers are never reused
}

// MARK: launch.json

@Test func jsoncCommentsAndTrailingCommasAreStripped() throws {
    let text = """
    {
      // dev servers
      "version": "0.0.1",
      "configurations": [
        {
          "name": "web", /* inline */
          "runtimeExecutable": "npm",
          "runtimeArgs": ["run", "dev",],
          "port": 5173,
          "cwd": "${workspaceFolder}/apps/web",
          "env": { "API": "http://localhost:3000//v1", },
          "autoPort": true,
        },
      ],
    }
    """
    let configs = LaunchConfigLoader.parse(text, workspace: "/work/proj")
    #expect(configs.count == 1)
    let c = try #require(configs.first)
    #expect(c.name == "web" && c.port == 5173 && c.autoPort)
    #expect(c.runtimeArgs == ["run", "dev"])
    #expect(c.cwd == "/work/proj/apps/web")
    #expect(c.env["API"] == "http://localhost:3000//v1")
}

@Test func launchConfigDefaultsPortAndSkipsEntriesWithoutExecutable() {
    let configs = LaunchConfigLoader.parse(#"{"configurations":[{"name":"a","runtimeExecutable":"node"},{"name":"b"}]}"#, workspace: "/w")
    #expect(configs.count == 1)
    #expect(configs[0].port == 3000)
    #expect(configs[0].cwd == "/w")
}

private func detect(_ pkg: String, files: Set<String> = []) -> [LaunchConfiguration] {
    LaunchConfigLoader.detect(workspace: "/p", fileExists: { files.contains($0) }, read: { $0 == "/p/package.json" ? Data(pkg.utf8) : nil })
}

@Test func detectsViteWithPnpm() throws {
    let c = try #require(detect(#"{"name":"site","scripts":{"dev":"vite"},"devDependencies":{"vite":"^6"}}"#, files: ["/p/pnpm-lock.yaml"]).first)
    #expect(c.runtimeExecutable == "pnpm")
    #expect(c.runtimeArgs == ["dev", "--port", "5173"])
    #expect(c.port == 5173 && c.detected)
}

@Test func detectsNextWithNpmAndPortEnv() throws {
    let c = try #require(detect(#"{"scripts":{"dev":"next dev"},"dependencies":{"next":"15"}}"#).first)
    #expect(c.runtimeExecutable == "npm" && c.runtimeArgs == ["run", "dev"])
    #expect(c.port == 3000 && c.env["PORT"] == "3000")
}

@Test func detectsAstroAndFallsBackToStartScript() throws {
    let a = try #require(detect(#"{"scripts":{"dev":"astro dev"}}"#, files: ["/p/yarn.lock"]).first)
    #expect(a.port == 4321 && a.runtimeExecutable == "yarn")
    let s = try #require(detect(#"{"scripts":{"start":"node server.js"}}"#).first)
    #expect(s.runtimeArgs == ["run", "start"])
    #expect(detect(#"{"scripts":{"build":"tsc"}}"#).isEmpty)
}

@Test func findsLocalURLInServerLog() {
    let log = "  VITE v6  ready in 300 ms\n  \u{1B}[32m➜\u{1B}[0m  Local:   http://localhost:5174/\n  Network: use --host"
    #expect(LaunchConfigLoader.localURL(inLog: log)?.absoluteString == "http://localhost:5174/")
    #expect(LaunchConfigLoader.localURL(inLog: "nothing here") == nil)
}

@Test func replacesPortInArgs() {
    #expect(DevServerManager.replacingPort(in: ["run", "dev", "--", "--port", "5173"], old: 5173, new: 6000) == ["run", "dev", "--", "--port", "6000"])
    #expect(DevServerManager.shellQuote("a b") == "'a b'")
    #expect(DevServerManager.shellQuote("--port") == "--port")
}

// MARK: allowlist

@Test func defaultAllowlistCoversLocalhostOnly() {
    let a = OriginAllowlist()
    #expect(a.allows("http://localhost:3000/x"))
    #expect(a.allows("http://127.0.0.1:5173"))
    #expect(a.allows("http://[::1]:8080/"))
    #expect(a.allows("http://myapp.local/"))
    #expect(a.allows("data:text/html,hi"))
    #expect(a.allows("about:blank"))
    #expect(!a.allows("https://evil.example.com/"))
    #expect(!a.allows("http://localhost.evil.com/"))
    #expect(!a.allows("file:///etc/passwd"))
}

@Test func allowOriginPatterns() {
    var a = OriginAllowlist()
    a.add("example.com", granted: true)
    a.add("*.cdn.net")
    a.add("https://api.site.io")
    a.add("http://dev.test:4000")
    #expect(a.allows("https://example.com/a") && a.allows("http://example.com:81/"))
    #expect(!a.allows("https://www.example.com"))
    #expect(a.allows("https://x.cdn.net/f.js") && a.allows("https://cdn.net/"))
    #expect(a.allows("https://api.site.io/v1") && !a.allows("http://api.site.io/v1"))
    #expect(a.allows("http://dev.test:4000/") && !a.allows("http://dev.test:4001/"))
    #expect(a.granted == ["example.com"])
    var all = OriginAllowlist()
    all.add("*")
    #expect(all.allows("https://anything.org"))
    var f = OriginAllowlist()
    f.add("file://")
    #expect(f.allows("file:///tmp/x.html"))
}

@Test func allowOriginAcceptsFullURLs() {
    var a = OriginAllowlist()
    a.add("https://Docs.Example.com/path?q=1")
    #expect(a.allows("https://docs.example.com/other"))
    #expect(!a.allows("https://example.com/"))
}

// MARK: smaller pieces

@Test func keyParsing() throws {
    let enter = try #require(KeyChord.parse("Enter"))
    #expect(enter.key == "Enter" && enter.keyCode == 13 && enter.text == "\r")
    let sel = try #require(KeyChord.parse("Meta+a"))
    #expect(sel.modifiers == 4 && sel.commands == ["selectAll"] && sel.text == nil)
    let letter = try #require(KeyChord.parse("a"))
    #expect(letter.code == "KeyA" && letter.text == "a" && letter.keyCode == 65)
    let shiftTab = try #require(KeyChord.parse("Shift+Tab"))
    #expect(shiftTab.modifiers == 8 && shiftTab.keyCode == 9)
    #expect(KeyChord.parse("Bogus+a") == nil)
    #expect(KeyChord.parse("Nope") == nil)
}

@Test func devicePresetsAndNetworkProfiles() {
    #expect(DevicePreset.named("iPhone 17")?.width == 402)
    #expect(DevicePreset.named("pixel")?.name == "Pixel 9")
    #expect(DevicePreset.named("tablet")?.name == "iPad")
    #expect(DevicePreset.named("desktop")?.width == 1440)
    #expect(DevicePreset.named("toaster") == nil)
    #expect(NetworkProfile.named("offline")?.offline == true)
    #expect(NetworkProfile.named("none")?.down == -1)
}

@Test func traceSummaryFindsLongTasksLCPAndCLS() {
    func ev(_ d: [String: Any]) -> JSONObject { JSONObject(d) }
    let events = [
        ev(["name": "navigationStart", "ts": 1_000_000.0]),
        ev(["name": "RunTask", "ts": 1_100_000.0, "dur": 120_000.0]),
        ev(["name": "RunTask", "ts": 1_300_000.0, "dur": 20_000.0]),
        ev(["name": "RunTask", "ts": 1_400_000.0, "dur": 80_000.0]),
        ev(["name": "largestContentfulPaint::Candidate", "ts": 1_900_000.0, "args": ["data": ["size": 4242]]]),
        ev(["name": "LayoutShift", "ts": 1_500_000.0, "args": ["data": ["score": 0.05, "had_recent_input": false]]]),
        ev(["name": "LayoutShift", "ts": 1_600_000.0, "args": ["data": ["score": 0.5, "had_recent_input": true]]]),
    ]
    let s = TraceSummary.summarize(events: events)
    #expect(s.longTasks == [120, 80])
    #expect(s.totalBlockingMS == 100)
    #expect(s.lcpMS == 900 && s.lcpSize == 4242)
    #expect(abs(s.cls - 0.05) < 1e-9)
    #expect(s.text.contains("LCP: 900 ms"))
}

@Test func memoryParsingSumsProcessTree() {
    let ps = """
      100     1  5000 /Applications/Chrome --remote-debugging-pipe
      101   100  2048 Chrome Helper (Renderer) --type=renderer --foo
      102   100  1024 Chrome Helper --type=gpu-process
      103   101   512 Chrome Helper (Renderer) --type=renderer
      200     1  9999 /usr/bin/unrelated
    """
    let r = ChromeHost.parseMemory(psOutput: ps, rootPID: 100)
    #expect(r.processCount == 4 && r.rendererCount == 2)
    #expect(abs(r.totalMB - (5000 + 2048 + 1024 + 512) / 1024) < 0.01)
}

@Test func chromeDiscoveryChecksKnownLocations() {
    let found = ChromeHost.discover(home: "/Users/x", exists: { $0 == "/Users/x/Applications/Chromium.app/Contents/MacOS/Chromium" })
    #expect(found?.lastPathComponent == "Chromium")
    #expect(ChromeHost.discover(home: "/Users/x", exists: { _ in false }) == nil)
    let first = ChromeHost.discover(home: "/Users/x", exists: { _ in true })
    #expect(first?.path == "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
}

@Test func launchArgumentsKeepToTheDecidedFlags() {
    let args = ChromeHost.launchArguments(userDataDir: URL(fileURLWithPath: "/tmp/jc/default"))
    for flag in ["--headless=new", "--remote-debugging-pipe", "--user-data-dir=/tmp/jc/default", "--no-first-run",
                 "--no-default-browser-check", "--disable-background-networking", "--disable-sync", "--disable-extensions", "--mute-audio",
                 "--disable-component-extensions-with-background-pages", "--in-process-gpu", "--enable-features=NetworkServiceInProcess2"] {
        #expect(args.contains(flag), "missing \(flag)")
    }
    // Renderers nobody uses: the preloaded omnibox popup per context, the spare renderer.
    let disabled = args.first { $0.hasPrefix("--disable-features=") } ?? ""
    for feature in ["PreloadTopChromeWebUI", "WebUIOmniboxPopup", "SpareRendererForSitePerProcess", "BackForwardCache"] {
        #expect(disabled.contains(feature), "missing \(feature)")
    }
}

@Test func screencastNoticesRoundTrip() {
    let data = ScreencastNotice.encode(["network", "console"])
    #expect(String(decoding: data, as: UTF8.self) == #"{"changed":["console","network"]}"#)
    #expect(ScreencastNotice.isNotice(data))
    #expect(ScreencastNotice.decode(data) == ["console", "network"])
    #expect(ScreencastNotice.decode(ScreencastNotice.encode([])) == [])
    let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
    #expect(!ScreencastNotice.isNotice(jpeg))
    #expect(ScreencastNotice.decode(jpeg) == nil)
}

@Test func ackOnceFiresOnce() {
    let count = Mutex(0)
    let ack = AckOnce { count.withLock { $0 += 1 } }
    ack.fire(); ack.fire()
    #expect(count.withLock { $0 } == 1)
}

@Test func profileNamesAreSanitized() {
    #expect(BrowserEngine.sanitizeProfile("my work/../x") == "my-work----x".replacingOccurrences(of: " ", with: "-"))
    #expect(BrowserEngine.sanitizeProfile("../..") == "")
}

@Test func urlNormalization() {
    #expect(BrowserContext.normalizeURL("localhost:3000/a") == "http://localhost:3000/a")
    #expect(BrowserContext.normalizeURL("example.com") == "https://example.com")
    #expect(BrowserContext.normalizeURL("https://x.dev") == "https://x.dev")
    #expect(BrowserContext.normalizeURL("about:blank") == "about:blank")
}

@Test func ringKeepsNewest() {
    var r = Ring<Int>(limit: 3)
    for i in 1...5 { r.append(i) }
    #expect(r.items == [3, 4, 5])
}

@Test func footprintParsingSumsProcesses() {
    let text = """
    Google Chrome [100]: 64-bit    Footprint: 40 MB (16384 bytes per page)
    Google Chrome Helper (Renderer) [101]: 64-bit    Footprint: 28 MB (16384 bytes per page)
    Helper [102]: 64-bit    Footprint: 512 KB (16384 bytes per page)
    """
    #expect(abs((ChromeHost.parseFootprint(text) ?? 0) - 68.5) < 0.01)
    #expect(ChromeHost.parseFootprint("nothing") == nil)
    #expect(ChromeHost.treePIDs(psOutput: "1 0 5 a\n2 1 5 b\n3 2 5 c\n4 9 5 d", rootPID: 1) == [1, 2, 3])
}
