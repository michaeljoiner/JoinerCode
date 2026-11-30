import Foundation
import Testing
@testable import JoinerBrowser

/// Measures headless Chrome's memory with one agent context, one tab and a running screencast (what the
/// app's browser pane does). Off by default; set JOINER_BROWSER_MEMPROBE=1 to run it. Prints the
/// footprint sum and the process list by type.
@Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_BROWSER_MEMPROBE"] == "1"))
func chromeMemoryProbe() async throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("joiner-browser-mem-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = BrowserEngine(baseDir: dir, idleLimit: .seconds(60))
    let page = "data:text/html,<title>Probe</title><h1>Hello</h1><p>A page with a little script.</p><p id=c>0</p><script>let i=0;setInterval(()=>{document.getElementById('c').textContent=++i;if(!(i&7))console.log('tick',i)},200)</script>"
    let open = await engine.call(name: "browser_open", args: ["url": page], session: "probe", projectRoot: nil)
    #expect(open.ok)
    let frames = try await engine.screencast(contextID: "probe", tabID: nil, maxWidth: 1280)
    let counter = Task { () -> (frames: Int, kinds: Set<String>) in
        var n = 0
        var kinds = Set<String>()
        for await f in frames {
            if let k = ScreencastNotice.decode(f.data) { kinds.formUnion(k) } else { n += 1 }
            f.ack()
        }
        return (n, kinds)
    }
    try await Task.sleep(for: .seconds(6))
    counter.cancel()
    let (got, kinds) = await counter.value
    print("MEMPROBE notices:", kinds.sorted())
    #expect(kinds.contains("console"))

    // Backpressure: with acks held, Chrome stops after a couple of frames; acking lets it go on.
    let held = try await engine.screencast(contextID: "probe", tabID: nil, maxWidth: 1280)
    let box = AckBox()
    let reader = Task { for await f in held where !ScreencastNotice.isNotice(f.data) { box.add(f.ack) } }
    try await Task.sleep(for: .seconds(3))
    let heldCount = box.count
    box.release()
    try await Task.sleep(for: .seconds(3))
    let after = box.count - heldCount
    reader.cancel()
    print("MEMPROBE frames with acks held for 3 s:", heldCount, "then in 3 s:", after)
    #expect(heldCount <= 3)
    #expect(after > heldCount)
    try await Task.sleep(for: .seconds(1))
    let ctx = try await engine.context(session: "probe")
    if let targets = try? await ctx.conn.send("Target.getTargets").dict["targetInfos"] as? [[String: Any]] {
        for t in targets { print("MEMPROBE target", t["type"] ?? "?", t["url"] ?? "?", t["browserContextId"].map { "\($0)".prefix(6) } ?? "") }
    }
    let report = await engine.memoryReport()
    print("MEMPROBE frames:", got)
    print("MEMPROBE", report)
    if let ps = runPS() {
        for line in ps.split(separator: "\n") where line.contains(dir.path) {
            let type = line.range(of: #"--type=[a-z-]+"#, options: .regularExpression).map { String(line[$0]) } ?? "browser"
            let sub = line.range(of: #"--utility-sub-type=[A-Za-z.]+"#, options: .regularExpression).map { " " + String(line[$0]) } ?? ""
            let rss = line.split(separator: " ", omittingEmptySubsequences: true).dropFirst().first ?? "?"
            let extra = line.contains("--extension-process") ? " extension" : (line.contains("--renderer-client-id") ? "" : "")
            print("MEMPROBE proc rss=\(rss)KB \(type)\(sub)\(extra)")
            if type == "--type=renderer", ProcessInfo.processInfo.environment["JOINER_BROWSER_MEMPROBE_ARGS"] == "1" { print("MEMPROBE   ", line.suffix(600)) }
        }
    }
    #expect(got > 0)

    // The startup tab is closed at launch, so closing the agent's only tab leaves Chrome with none.
    // It must keep running and open the next page in place.
    let before = await engine.call(name: "browser_tabs", args: ["action": "list"], session: "probe", projectRoot: nil)
    let firstTab = before.blocks.first.flatMap { b -> Int? in
        guard case .text(let t) = b, let r = t.range(of: #"\[(\d+)\]"#, options: .regularExpression) else { return nil }
        return Int(t[r].dropFirst().dropLast())
    }
    let closed = await engine.call(name: "browser_tabs", args: ["action": "close", "tabId": firstTab ?? 1], session: "probe", projectRoot: nil)
    #expect(closed.ok)
    let reopen = await engine.call(name: "browser_open", args: ["url": "data:text/html,<title>Again</title>"], session: "probe", projectRoot: nil)
    let reopenText = reopen.blocks.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
    print("MEMPROBE reopen after closing the last tab:", reopen.ok, reopenText.prefix(80))
    #expect(reopen.ok && reopenText.contains("Again") && !reopenText.contains("restarted"))
    await engine.shutdown()
}

private func runPS() -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-axo", "pid=,rss=,command="]
    let pipe = Pipe()
    p.standardOutput = pipe
    do { try p.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8)
}

import Synchronization

/// Holds acks until `release`, then acks at once.
private final class AckBox: Sendable {
    private let state = Mutex<(acks: [@Sendable () -> Void], count: Int, auto: Bool)>(([], 0, false))
    var count: Int { state.withLock { $0.count } }
    func add(_ ack: @escaping @Sendable () -> Void) {
        let now = state.withLock { s -> Bool in
            s.count += 1
            if s.auto { return true }
            s.acks.append(ack); return false
        }
        if now { ack() }
    }
    func release() {
        let acks = state.withLock { s -> [@Sendable () -> Void] in
            s.auto = true
            defer { s.acks.removeAll() }
            return s.acks
        }
        for a in acks { a() }
    }
}
