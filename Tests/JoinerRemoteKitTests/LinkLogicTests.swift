import Testing
import Foundation
@testable import JoinerRemoteKit
import JoinerProtocol

@Suite struct LinkLogicTests {
    @Test func routesTargets() {
        #expect(LinkRoute.route(for: LinkTarget(kind: .web, url: "https://example.com/a")) == .web(URL(string: "https://example.com/a")!))
        guard case .unsupported = LinkRoute.route(for: LinkTarget(kind: .web, url: "javascript:alert(1)")) else { Issue.record("js"); return }
        guard case .unsupported = LinkRoute.route(for: LinkTarget(kind: .web, url: "file:///etc/passwd")) else { Issue.record("file"); return }
        #expect(LinkRoute.route(for: LinkTarget(kind: .local, url: "http://localhost:3000/")) == .page("http://localhost:3000/"))
        #expect(LinkRoute.route(for: LinkTarget(kind: .file, path: "/a/b c/index.html", preview: .html)) == .page("file:///a/b%20c/index.html"))
        #expect(LinkRoute.route(for: LinkTarget(kind: .file, path: "/a/b.png", preview: .image)) == .file("/a/b.png"))
        #expect(LinkRoute.route(for: LinkTarget(kind: .folder, path: "/a")) == .folder("/a"))
        #expect(LinkRoute.route(for: LinkTarget(kind: .missing, path: "/a/gone.html")) == .missing("gone.html"))
    }

    @Test func buildsTaps() {
        let rows = (0..<40).map { "row \($0)" }
        let tap = LinkTapBuilder.tap(rows: rows, row: 20, offset: 4)
        #expect(tap?.rows.count == 25)
        #expect(tap?.rows[tap?.row ?? 0] == "row 20")
        #expect(tap?.offset == 4)
        let top = LinkTapBuilder.tap(rows: rows, row: 1, offset: 0)
        #expect(top?.row == 1 && top?.rows.count == 14)
        #expect(LinkTapBuilder.tap(rows: rows, row: 20, offset: 3) == nil)   // the space
        #expect(LinkTapBuilder.tap(rows: rows, row: 20, offset: 99) == nil)
        #expect(LinkTapBuilder.tap(rows: rows, row: 99, offset: 0) == nil)
    }

    @Test func fallbackTokens() {
        let row = "see (https://example.com/x). and `out/index.html:12:3` ok"
        let web = LinkTapBuilder.token(in: row, at: 8)
        #expect(web == "(https://example.com/x).")
        #expect(LinkTapBuilder.fallback(for: web ?? "") == .web(URL(string: "https://example.com/x")!))
        let file = LinkTapBuilder.token(in: row, at: 40)
        #expect(LinkTapBuilder.fallback(for: file ?? "") == .file("out/index.html"))
        #expect(LinkTapBuilder.fallback(for: "plain") == nil)
        #expect(LinkTapBuilder.fallback(for: "run.sh") == nil)
        #expect(LinkTapBuilder.fallback(for: "file:///a/b%20c.png") == .file("/a/b c.png"))
        #expect(LinkTapBuilder.token(in: row, at: 3) == nil)
    }

    @Test func mapsAddresses() {
        let file = LinkedPageAddress.webURL(for: "file:///Users/me/a%20b/index.html")
        #expect(file?.absoluteString == "jcfile://mac/Users/me/a%20b/index.html")
        #expect(LinkedPageAddress.address(for: file!) == "file:///Users/me/a%20b/index.html")
        let css = URL(string: "jcfile://mac/Users/me/s.css?v=2#x")!
        #expect(LinkedPageAddress.address(for: css) == "file:///Users/me/s.css")
        let local = LinkedPageAddress.webURL(for: "http://localhost:3000/app.js?x=1")
        #expect(local?.absoluteString == "jchttp://localhost:3000/app.js?x=1")
        #expect(LinkedPageAddress.address(for: local!) == "http://localhost:3000/app.js?x=1")
        // Absolute paths on a localhost page keep the origin.
        #expect(URL(string: "/app.js", relativeTo: local)?.absoluteString == "jchttp://localhost:3000/app.js")
        #expect(LinkedPageAddress.webURL(for: "https://example.com/") == nil)
        #expect(LinkedPageAddress.webURL(for: "file://host/x") == nil)
        #expect(LinkedPageAddress.address(for: URL(string: "jcfile://other/x")!) == nil)
        #expect(LinkedPageAddress.fileAddress(path: #"C:\Users\me\a.html"#) == "file:///C:/Users/me/a.html")
    }

    @Test func guardsRequests() {
        let page = URL(string: "jcfile://mac/Users/me/index.html")!
        #expect(LinkedPageGuard.allows(request: URL(string: "jcfile://mac/Users/me/img/a.png")!, document: page))
        #expect(!LinkedPageGuard.allows(request: URL(string: "jchttp://localhost:3000/")!, document: page))
        #expect(!LinkedPageGuard.allows(request: URL(string: "https://example.com/a.png")!, document: page))
        let app = URL(string: "jchttp://localhost:3000/")!
        #expect(LinkedPageGuard.allows(request: URL(string: "jchttp://localhost:3000/app.js")!, document: app))
        #expect(!LinkedPageGuard.allows(request: URL(string: "jchttp://localhost:4000/app.js")!, document: app))
        #expect(!LinkedPageGuard.allows(request: URL(string: "jcfile://mac/etc/hosts")!, document: app))
        #expect(!LinkedPageGuard.allowsAutomaticNavigation(to: app, from: page))
        #expect(LinkedPageGuard.allowsAutomaticNavigation(to: URL(string: "jcfile://mac/Users/me/b.html")!, from: page))
    }

    @Test func parsesRanges() {
        #expect(ByteRange.parse("bytes=0-1") == ByteRange(first: 0, last: 1))
        #expect(ByteRange.parse("bytes=100-") == ByteRange(first: 100, last: nil))
        #expect(ByteRange.parse("bytes=-500") == ByteRange(first: nil, last: 500))
        #expect(ByteRange.parse("bytes=0-1,5-6") == nil)
        #expect(ByteRange.parse("bytes=5-2") == nil)
        #expect(ByteRange.parse("items=0-1") == nil)
        #expect(ByteRange.parse(nil) == nil)
        #expect(ByteRange(first: 0, last: 1).resolve(total: 1000) == 0...1)
        #expect(ByteRange(first: 900, last: nil).resolve(total: 1000) == 900...999)
        #expect(ByteRange(first: 900, last: 5000).resolve(total: 1000) == 900...999)
        #expect(ByteRange(first: nil, last: 500).resolve(total: 1000) == 500...999)
        #expect(ByteRange(first: nil, last: 5000).resolve(total: 1000) == 0...999)
        #expect(ByteRange(first: 1000, last: nil).resolve(total: 1000) == nil)
        #expect(ByteRange(first: 0, last: nil).resolve(total: 1000, cap: 100) == 0...99)
    }

    @Test func fixesTypes() {
        #expect(LinkMime.resolve(reported: "application/octet-stream", path: "/a/app.js") == "text/javascript; charset=utf-8")
        #expect(LinkMime.resolve(reported: "", path: "/a/f.woff2") == "font/woff2")
        #expect(LinkMime.resolve(reported: "image/png", path: "/a/f.png") == "image/png")
        #expect(LinkMime.resolve(reported: "text/html; charset=utf-8", path: "/a") == "text/html; charset=utf-8")
    }

    @Test func limitsRequests() async throws {
        let limiter = LinkLimiter(limit: 2)
        try await limiter.acquire()
        try await limiter.acquire()
        let third = Task { try await limiter.acquire(); return true }
        try await Task.sleep(for: .milliseconds(50))
        await limiter.release()
        #expect(try await third.value)
        let fourth = Task { try await limiter.acquire() }
        try await Task.sleep(for: .milliseconds(50))
        fourth.cancel()
        await #expect(throws: CancellationError.self) { try await fourth.value }
    }

    @Test func decodesFixtures() throws {
        func value(_ name: String) throws -> Data {
            let line = try #require(WireFixtures.lines.first { $0.name == name })
            return Data(line.value.utf8)
        }
        let targets = try JoinerWire.decoder.decode([LinkTarget].self, from: value("model.LinkTarget"))
        #expect(targets.first?.preview == .html)
        let links = try JoinerWire.decoder.decode([AgentLink].self, from: value("model.AgentLink"))
        #expect(links.first?.target.kind == .web)
        let folder = try JoinerWire.decoder.decode(LinkedFolder.self, from: value("model.LinkedFolder"))
        #expect(folder.entries.count == 2 && folder.truncated == true)
        let data = try JoinerWire.decoder.decode(LinkedData.self, from: value("model.LinkedData"))
        #expect(Data(base64Encoded: data.data) == Data("<p>".utf8) && data.location != nil)
    }
}

@Test func aPageThatMovedSaysWhere() throws {
    let page = try #require(LinkedPageAddress.webURL(for: "http://localhost:3000/"))
    #expect(LinkedPageMove.html(to: "http://localhost:3000/login?a=1&b=2", status: 200, from: page)?.contains("url=jchttp://localhost:3000/login?a=1&amp;b=2") == true)
    #expect(LinkedPageMove.html(to: "http://localhost:4000/", status: 200, from: page) == nil)
    #expect(LinkedPageMove.html(to: "https://example.com/in", status: 302, from: page)?.contains("href=\"https://example.com/in\"") == true)
    #expect(LinkedPageMove.html(to: "javascript:alert(1)", status: 302, from: page) == nil)
}

@Suite struct ShowcaseLogicTests {
    @Test func showcaseLinks() {
        #expect(LinkRoute.route(for: LinkTarget(kind: .web, url: "joiner-page://abc-123")) == .showcase("abc-123"))
        #expect(LinkRoute.route(for: LinkTarget(kind: .web, url: "JOINER-PAGE://abc?x=1")) == .showcase("abc"))
        guard case .unsupported = LinkRoute.route(for: LinkTarget(kind: .web, url: "joiner-page://")) else { Issue.record("empty id"); return }
        guard case .unsupported = LinkRoute.route(for: LinkTarget(kind: .web, url: "joiner-page://a.b/c")) else { Issue.record("bad id"); return }
        #expect(LinkTapBuilder.fallback(for: "`joiner-page://abc-123`.") == .showcase("abc-123"))
        #expect(LinkTapBuilder.fallback(for: "joiner-page://") == nil)
        #expect(LinkRoute.deletedPageMessage == "That page was deleted.")
    }

    private func page(_ id: String = "p1", type: String? = nil, version: Int? = nil, at: TimeInterval = 1000, size: Int = 10) -> SavedPage {
        SavedPage(id: id, title: "T", path: "/a.html", kind: .html, size: size, updatedAt: Date(timeIntervalSince1970: at), type: type, version: version)
    }

    @Test func showcaseFilterTypes() {
        let list = [page("a", type: "report"), page("b", type: "plan"), page("c", type: "mystery"), page("d"), page("e", type: "plan")]
        #expect(ShowcaseLogic.types(in: list) == ["plan", "report"])
        #expect(ShowcaseLogic.types(in: [page("a", type: "plan"), page("b")]) == ["plan"])
        #expect(ShowcaseLogic.filtered(list, by: nil).count == 5)
        #expect(ShowcaseLogic.filtered(list, by: "plan").map(\.id) == ["b", "e"])
        #expect(ShowcaseLogic.name == "Showcase")
    }

    @Test func showcaseNewMarker() {
        let t0 = Date(timeIntervalSince1970: 1000), t1 = Date(timeIntervalSince1970: 2000)
        #expect(!ShowcaseLogic.hasNew(latest: t1, seen: nil))     // first run: no dot
        #expect(!ShowcaseLogic.hasNew(latest: nil, seen: t0))
        #expect(!ShowcaseLogic.hasNew(latest: t0, seen: t0))
        #expect(ShowcaseLogic.hasNew(latest: t1, seen: t0))
        #expect(ShowcaseLogic.seenDate(latest: t1, seen: nil) == t1)
        #expect(ShowcaseLogic.seenDate(latest: t0, seen: t1) == t1)   // never backwards
        #expect(ShowcaseLogic.seenDate(latest: nil, seen: nil) == nil)
    }

    @Test func showcaseVersionsAndCache() {
        #expect(ShowcaseLogic.isNewer(listed: page(version: 3), loaded: page(version: 2)))
        #expect(!ShowcaseLogic.isNewer(listed: page(version: 2), loaded: page(version: 2)))
        #expect(!ShowcaseLogic.isNewer(listed: page(version: nil), loaded: page(version: 1)))
        // A copy kept for version 2 is not found under version 3's name.
        #expect(ShowcaseLogic.cacheName(page(version: 2)) != ShowcaseLogic.cacheName(page(version: 3)))
        #expect(ShowcaseLogic.cacheName(page(version: 2, at: 1000)) != ShowcaseLogic.cacheName(page(version: 2, at: 1001)))
        #expect(ShowcaseLogic.cacheName(page("a/../b")) == "ab-1000-10-v1.json")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let label = ShowcaseLogic.versionLabel(.init(number: 2, at: now, size: 1), now: now)
        #expect(label.hasPrefix("Version 2, "))
        #expect(!ShowcaseLogic.versionLabel(.init(number: 1, at: now.addingTimeInterval(-86_400 * 3), size: 1), now: now).isEmpty)
    }

    @Test func decodesShowcasePage() throws {
        let json = #"{"id":"p1","title":"T","path":"/a.html","kind":"html","size":3,"createdAt":"2026-11-06T21:20:00Z","updatedAt":"2026-11-06T21:20:00Z","type":"plan","summary":"s","version":2,"versions":[{"number":2,"at":"2026-11-06T21:20:00Z","size":3},{"number":1,"at":"2026-11-06T21:10:00Z","size":2}]}"#
        let p = try JoinerWire.decoder.decode(SavedPage.self, from: Data(json.utf8))
        #expect(p.type == "plan" && p.version == 2 && p.versions?.count == 2 && p.symbol == "checklist")
        let old = try JoinerWire.decoder.decode(SavedPage.self, from: Data(#"{"id":"p1","title":"T","path":"/a.html","kind":"html","size":3,"createdAt":"2026-11-06T21:20:00Z","updatedAt":"2026-11-06T21:20:00Z"}"#.utf8))
        #expect(old.type == nil && old.version == nil && old.symbol == "doc.richtext")
    }
}
