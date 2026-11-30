import Foundation
import Testing
@testable import JoinerTerminal

// MARK: Links (audit F12)

private let base = "/work/app"
private let files: Set<String> = ["/work/app/README.md", "/work/app/run.command", "/work/app/Tool.app"]
private func resolve(_ s: String) -> LinkOpener.Target? {
    LinkOpener.resolve(s, base: base, exists: { files.contains($0) })
}

@Test func onlyWebAndMailSchemesResolveAsLinks() {
    #expect(resolve("https://example.com")?.url.scheme == "https")
    #expect(resolve("http://example.com")?.url.scheme == "http")
    #expect(resolve("mailto:me@example.com")?.url.scheme == "mailto")
    #expect(resolve("ssh://host") == nil)
    #expect(resolve("magnet:?xt=urn:btih:abc") == nil)
    #expect(resolve("tel:+15555550100") == nil)
    #expect(resolve("shortcuts://run-shortcut?name=x") == nil)
    #expect(resolve("vscode://file/etc/passwd") == nil)
}

@Test func launchingFilesAreRevealedNotOpened() {
    func reveal(_ path: String, dir: Bool = false, exec: Bool = false) -> Bool {
        LinkOpener.shouldReveal(URL(fileURLWithPath: path), isDirectory: dir, isExecutable: exec)
    }
    #expect(reveal("/work/app/run.command"))
    #expect(reveal("/work/app/Tool.app", dir: true, exec: true))
    #expect(reveal("/work/app/x.terminal"))
    #expect(reveal("/work/app/x.workflow", dir: true))
    #expect(reveal("/work/app/x.SCPT"))
    #expect(reveal("/work/app/x.jar"))
    #expect(reveal("/work/app/x.dmg"))
    #expect(reveal("/work/app/x.pkg"))
    #expect(reveal("/work/app/build.sh", exec: true))        // the executable bit alone is enough
    #expect(!reveal("/work/app/README.md"))
    #expect(!reveal("/work/app/Sources", dir: true, exec: true))   // folders have the x bit too
    #expect(!reveal("/work/app/shot.png"))
    #expect(!LinkOpener.shouldReveal(URL(string: "https://example.com/a.app")!, isDirectory: false, isExecutable: false))
}

@MainActor @Test func refusedSchemesDoNotLaunch() {
    let t = LinkOpener.Target(url: URL(string: "ssh://host")!, line: nil, column: nil)
    #expect(LinkOpener.launch(t) == false)
}

// MARK: Surface cache (audit F3, F4, F15)

@Test func staleHiddenSurfacesExpire() {
    let now = ContinuousClock.now
    let hidden: [(key: String, since: ContinuousClock.Instant)] = [
        ("a", now - .seconds(200)), ("b", now - .seconds(10)), ("c", now - .seconds(119)),
    ]
    #expect(TerminalSurfaceCache.expired(hidden: hidden, now: now, lifetime: .seconds(120), cap: 6) == ["a"])
}

@Test func hiddenSurfacesPastTheCapGoOldestFirst() {
    let now = ContinuousClock.now
    let hidden: [(key: String, since: ContinuousClock.Instant)] = (0..<5).map { ("s\($0)", now - .seconds(Int64(50 - $0))) }
    // s0 is the oldest; with room for 3, the two oldest go.
    #expect(TerminalSurfaceCache.expired(hidden: hidden, now: now, lifetime: .seconds(120), cap: 3) == ["s0", "s1"])
    #expect(TerminalSurfaceCache.expired(hidden: hidden, now: now, lifetime: .seconds(120), cap: 5).isEmpty)
    #expect(TerminalSurfaceCache.expired(hidden: [], now: now, lifetime: .seconds(1), cap: 0).isEmpty)
}

@Test func reattachBacksOff() {
    #expect(TerminalSurfaceCache.retryDelay(attempt: 0) == .milliseconds(500))
    #expect(TerminalSurfaceCache.retryDelay(attempt: 1) == .seconds(1))
    #expect(TerminalSurfaceCache.retryDelay(attempt: 3) == .seconds(4))
    #expect(TerminalSurfaceCache.retryDelay(attempt: 9) == .seconds(8))
    #expect(TerminalSurfaceCache.retryDelay(attempt: -1) == .milliseconds(500))
}

@MainActor @Test func emptyCacheHasNothingToReap() {
    let cache = TerminalSurfaceCache(hiddenLifetime: .seconds(1), maxHidden: 2)
    #expect(cache.count == 0 && cache.hiddenCount == 0)
    cache.discard("missing")   // a no-op, not a crash
    #expect(!cache.contains("missing"))
}

// MARK: Terminal view updates (audit F9)

@MainActor @Test func terminalViewEqualityIgnoresCallbacks() {
    let a = TerminalView(sessionID: "s1", attachCommand: ["joiner", "attach", "s1"]).linkDirectory("/w")
    let b = TerminalView(sessionID: "s1", attachCommand: ["joiner", "attach", "s1"]).linkDirectory("/w")
        .onHoverLink { _ in }.onExit {}
    #expect(a == b)
    #expect(a != TerminalView(sessionID: "s1", attachCommand: ["joiner", "attach", "s1"], isVisible: false).linkDirectory("/w"))
    #expect(a != b.linkDirectory("/other"))
    #expect(a != a.focusRequest(1))
    let cache = TerminalSurfaceCache()
    #expect(a.kept(in: cache, key: "k") == a.kept(in: cache, key: "k"))
    #expect(a.kept(in: cache, key: "k") != a.kept(in: cache, key: "k2"))
    #expect(a.kept(in: cache, key: "k") != a.kept(in: TerminalSurfaceCache(), key: "k"))
}
