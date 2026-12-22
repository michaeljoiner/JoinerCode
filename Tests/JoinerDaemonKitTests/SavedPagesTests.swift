import Foundation
import CoreGraphics
import ImageIO
import Testing
@testable import JoinerDaemonKit
import JoinerProtocol

/// Pages agents save for the owner (`page_save`) and a phone opens later.
@Suite(.serialized) struct SavedPagesTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "pg\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private func page(_ path: String, _ text: String = "<p>x</p>") -> FilePreview {
        FilePreview(path: path, kind: .html, mediaType: "text/html", text: text)
    }

    @Test func sameFileUpdatesThePageAndASecondLibraryReadsIt() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = PageLibrary(folder: dir.appending(path: "pages"))
        let t = Date(timeIntervalSince1970: 1_000_000)
        let a = try lib.save(page("/p/a.html", "one"), title: "A", projectID: "p1", projectName: "app", agentTitle: "x", now: t)
        _ = try lib.save(page("/p/b.html"), title: "B", projectID: "p1", projectName: "app", agentTitle: "x", now: t + 1)
        let again = try lib.save(page("/p/a.html", "two"), title: "A2", projectID: "p1", projectName: "app", agentTitle: "y", now: t + 2)
        // The same path in another project is another page.
        let other = try lib.save(page("/p/a.html"), title: "A", projectID: "p2", projectName: "web", agentTitle: "x", now: t + 3)
        #expect(!a.replaced && again.replaced && again.page.id == a.page.id && again.page.createdAt == t)
        #expect(other.page.id != a.page.id)

        let fresh = PageLibrary(folder: dir.appending(path: "pages"))
        #expect(fresh.list().map(\.title) == ["A", "A2", "B"])
        #expect(fresh.content(a.page.id)?.contains("two") == true)
        #expect(try fresh.remove(a.page.id))
        #expect(try !fresh.remove(a.page.id))
        #expect(fresh.content(a.page.id) == nil && fresh.list().count == 2)
        #expect(fresh.content("../index") == nil)
    }

    @Test func theOldestPagesGoPastTheCap() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = PageLibrary(folder: dir)
        let t = Date(timeIntervalSince1970: 1_000_000)
        for i in 0...PageLibrary.maxPages {
            _ = try lib.save(page("/p/\(i).html"), title: "\(i)", projectID: nil, projectName: nil, agentTitle: nil, now: t + Double(i))
        }
        let list = lib.list()
        #expect(list.count == PageLibrary.maxPages && list.last?.title == "1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == PageLibrary.maxPages + 1)
    }

    @Test func anUnreadableIndexIsKeptAside() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("not json".utf8).write(to: dir.appending(path: "index.json"))
        #expect(PageLibrary(folder: dir).list().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix("index-unreadable-") })
    }

    @Test func titlesViewportAndMissingFiles() {
        #expect(Daemon.pageTitle("<head><title>\n Q4 &amp; plan </title>", kind: .html) == "Q4 & plan")
        #expect(Daemon.pageTitle("intro\n## Findings\n", kind: .markdown) == "Findings")
        #expect(Daemon.pageTitle("<p>x</p>", kind: .html) == nil)

        #expect(Daemon.withViewport("<!doctype html><html><head><style></style></head>").hasPrefix("<!doctype html><html><head><meta name=\"viewport\""))
        #expect(Daemon.withViewport("<!DOCTYPE html>\n<header>x</header>").hasPrefix("<!DOCTYPE html><meta"))
        let own = #"<head><meta content="width=600" name="viewport"></head>"#
        #expect(Daemon.withViewport(own) == own)

        let html = #"<img src="data:image/png;base64,AA=="><img src="https://x.y/a.png"><img src='//cdn/a.png'><img src="/Users/o/shot.png"><link href="file:///a/b.css"><div style="background:url(bg.jpg)"></div><a href="other.html">"#
        #expect(Daemon.missingAssets(html) == ["/Users/o/shot.png", "file:///a/b.css", "bg.jpg"])
    }

    @Test func aChangedPageKeepsItsEarlierVersions() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = PageLibrary(folder: dir)
        let t = Date(timeIntervalSince1970: 1_000_000)
        func save(_ text: String, _ n: Double, id: String? = nil) throws -> PageLibrary.Saved {
            try lib.save(page("/p/a.html", text), id: id, title: "A", type: n == 0 ? "plan" : nil, projectID: "p", projectName: nil, agentTitle: nil, now: t + n)
        }
        let first = try save("v1", 0)
        #expect(first.page.version == 1 && first.page.versions == nil)
        let same = try save("v1", 1)
        #expect(same.unchanged && same.page.version == 1 && same.page.type == "plan")
        for n in 2...12 { _ = try save("v\(n)", Double(n)) }
        let now = try #require(lib.list().first)
        #expect(now.version == 12 && now.versions?.map(\.number) == Array((3...12).reversed()) && now.type == "plan")
        #expect(lib.content(now.id)?.contains("v12") == true && lib.content(now.id, version: 12)?.contains("v12") == true)
        #expect(lib.content(now.id, version: 3)?.contains("\"v3\"") == true && lib.content(now.id, version: 2) == nil)
        // Nine earlier versions, the current one and the index; nothing left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 11)
        #expect(try lib.remove(now.id))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["index.json"])
    }

    /// An index written before versions existed.
    @Test func anOlderPageGainsVersions() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"[{"id":"a","title":"A","path":"/p/a.html","kind":"html","size":10,"createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-01T00:00:00Z"}]"#.utf8).write(to: dir.appending(path: "index.json"))
        try JoinerWire.encoder.encode(page("/p/a.html", "old")).write(to: dir.appending(path: "a.json"))
        let lib = PageLibrary(folder: dir)
        #expect(lib.list().count == 1)
        let saved = try lib.save(page("/p/a.html", "new"), title: "A", projectID: nil, projectName: nil, agentTitle: nil)
        #expect(saved.page.version == 2 && saved.page.versions?.map(\.number) == [2, 1])
        #expect(lib.content("a", version: 1)?.contains("old") == true)
    }

    private func saved(_ args: [String: Any], in dir: URL, _ lib: PageLibrary) throws -> (page: SavedPage, html: String, text: String) {
        let r = try Daemon.PageRequest(args)
        let done = try Daemon.savedPage(r, base: dir.path, roots: [dir.path], library: lib, owner: .init(projectID: "p", projectName: "app", agentTitle: "x")).get()
        let json = try #require(lib.content(done.saved.page.id))
        return (done.saved.page, try JoinerWire.decoder.decode(FilePreview.self, from: Data(json.utf8)).text ?? "", done.text)
    }

    private func picture(_ url: URL, _ w: Int, _ h: Int) throws {
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    @Test func textPicturesAndFilesAllBecomePages() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = PageLibrary(folder: dir.appending(path: "pages"))
        try picture(dir.appending(path: "big shot.png"), 3000, 1500)

        let plan = try saved(["content": "# Ship it\n\n- [x] Build\n- [ ] Test\n\n![shot](big%20shot.png)", "type": "plan", "summary": "Two steps"], in: dir, lib)
        #expect(plan.page.title == "Ship it" && plan.page.path == "ship-it.md" && plan.page.type == "plan" && plan.page.summary == "Two steps")
        #expect(plan.html.hasPrefix("<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\""))
        #expect(plan.html.contains("checked") && plan.html.contains("name=\"viewport\"") && plan.html.contains("--accent"))
        // Pictures are made small enough for a phone, and one in the page isn't reported missing.
        #expect(plan.html.contains("data:image/") && !plan.text.contains("Not in the saved copy"))
        #expect(plan.text.contains(plan.page.link))
        // The same title again is the same page; so is its id with another title.
        let again = try saved(["content": "# Ship it\n\nDone"], in: dir, lib)
        let renamed = try saved(["content": "Done too", "title": "Shipped", "id": plan.page.id], in: dir, lib)
        #expect(again.page.id == plan.page.id && again.page.version == 2 && renamed.page.id == plan.page.id && renamed.page.version == 3)
        #expect(renamed.page.type == "plan")

        let shots = try saved(["images": ["big shot.png | Home <1>", ["path": "nope.png"]] as [Any], "title": "Screens"], in: dir, lib)
        #expect(shots.page.type == "screenshots" && shots.html.contains("Home &lt;1&gt;") && shots.html.contains("jc-shots wide"))
        #expect(shots.text.contains("nope.png"))

        // A page with a design of its own keeps it, over the standard layer (tokens, blocks, phone guards);
        // one without gets the whole shared look.
        let own = try saved(["content": "<style>b{color:red}</style><b>x</b>", "title": "Own"], in: dir, lib)
        let plain = try saved(["content": "<h1>x</h1>", "format": "html", "title": "Plain"], in: dir, lib)
        #expect(!own.html.contains("max-width:920px") && plain.html.contains("max-width:920px"))
        #expect(own.html.contains(PageTemplate.marker) && own.html.contains("--accent") && plain.html.contains(PageTemplate.marker))
        // Its own rules come after the layer, so they win.
        let layer = try #require(own.html.range(of: PageTemplate.marker)), mine = try #require(own.html.range(of: "b{color:red}"))
        #expect(layer.lowerBound < mine.lowerBound)
    }

    @Test func stylesInFoldersAndWebAssets() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appending(path: "css"), withIntermediateDirectories: true)
        try picture(dir.appending(path: "bg.png"), 10, 10)
        try Data("body{background:url(../bg.png)}".utf8).write(to: dir.appending(path: "css/a.css"))
        try Data(#"<html><head><title>T</title><link rel="stylesheet" href="css/a.css"><script src="https://cdn.x/y.js"></script></head><img src="\#(dir.path)/bg.png"></html>"#.utf8)
            .write(to: dir.appending(path: "p.html"))
        let out = try saved(["path": "p.html"], in: dir, PageLibrary(folder: dir.appending(path: "pages")))
        #expect(out.html.components(separatedBy: "data:image/png;base64,").count == 3)
        #expect(out.text.contains("https://cdn.x/y.js") && !out.text.contains("Not in the saved copy"))
    }

    @Test func requestsThatCantBeSaved() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = PageLibrary(folder: dir.appending(path: "pages"))
        let key = "ghp_" + String(repeating: "a1B2", count: 9)
        for bad in [["content": "x"], ["images": ["a.png"]], ["content": "# x", "type": "poem"], ["content": "# Keys\n\n" + key], ["content": "# x", "id": "nope"],
                    ["images": ["/etc/hosts"], "title": "x"]] as [[String: Any]] {
            #expect(throws: Daemon.PreviewError.self) { try saved(bad, in: dir, lib) }
        }
        #expect(lib.list().isEmpty)
        // Picture bytes are never mistaken for a key, and pages read back without them.
        #expect(Daemon.withoutEmbedded("<img src=\"data:image/png;base64,\(key.dropFirst(4))==\"> b") == "<img src=\"data:image/png;base64,...\"> b")
    }

    @Test func markdown() {
        let h = PageMarkdown.html
        #expect(h("# A `b` **c**\n\ntext *it* a_b_c 2*3*4") == "<h1>A <code>b</code> <strong>c</strong></h1>\n<p>text <em>it</em> a_b_c 2*3*4</p>\n")
        #expect(h("1. one\n2. two\n   - in\n\nafter") == "<ol><li>one</li><li>two\n<ul><li>in</li></ul>\n</li></ol>\n<p>after</p>\n"
                || h("1. one\n2. two\n   - in\n\nafter") == "<ol><li>one</li><li>two<ul><li>in</li></ul>\n</li></ol>\n<p>after</p>\n")
        #expect(h("| a | b |\n|---|--:|\n| `x|y` | 2 |").contains("<td><code>x|y</code></td><td style=\"text-align:right\">2</td>"))
        #expect(h("```swift\nlet a: Array<Int>\n```") == "<pre><code>let a: Array&lt;Int&gt;</code></pre>\n")
        #expect(h("> [!warning] Careful\n> now") == "<div class=\"jc-note warning\"><b>Careful</b><p>now</p>\n</div>\n")
        #expect(h("see https://a.b/c?d=1&e=2. [x](y.html) Array<String>") ==
                "<p>see <a href=\"https://a.b/c?d=1&amp;e=2\">https://a.b/c?d=1&amp;e=2</a>. <a href=\"y.html\">x</a> Array&lt;String&gt;</p>\n")
        #expect(h("<div class=\"jc-grid\">\n<b>x</b>\n</div>\n\nend") == "<div class=\"jc-grid\">\n<b>x</b>\n</div>\n<p>end</p>\n")
        #expect(h("- a\n- b\n\n- c").components(separatedBy: "<ul>").count == 2)
        #expect(!h("[x](javascript:alert(1))").contains("javascript:"))
        // Nothing hangs or crashes on lopsided input.
        for odd in ["*", "**", "`", "[", "![](", "|", "-", "- ", ">", "```", "1.", "<", "<div", "\\", "# ", "a\n---", String(repeating: "> ", count: 60) + "x", String(repeating: "*a ", count: 2000)] { _ = h(odd) }
    }

    @Test func linksNameAPage() {
        #expect(SavedPage.id(fromLink: "joiner-page://ab-12") == "ab-12" && SavedPage.id(fromLink: "joiner-page://../x") == nil && SavedPage.id(fromLink: "https://ab") == nil)
        let t = LinkResolver(bases: ["/tmp"]).target("joiner-page://ab-12", title: "Plan")
        #expect(t?.url == "joiner-page://ab-12" && t?.kind == .web)
        #expect(LinkIndex.links(inText: "Saved: [Plan](joiner-page://ab-12) and joiner-page://cd", at: .now).map(\.address) == ["joiner-page://ab-12", "joiner-page://cd"])
    }

    /// Clients hear about a page as it's saved, and a question can carry one.
    @Test func savesAreAnnouncedAndAQuestionCarriesAPage() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        let agent = try TestClient(path: path)
        agent.send(.hello(ClientHello(client: .cli, clientVersion: "t", sessionToken: d.sessionToken(for: s.id))))
        func call(_ name: String, _ args: String, _ id: String) -> (ok: Bool, text: String) {
            agent.send(.callTool(sessionID: s.id, name: name, argumentsJSON: args), id: id)
            let e = agent.waitEvent { if case .toolResult(id, _, _) = $0 { return true }; return false }
            guard case .toolResult(_, let ok, let text)? = e else { return (false, "no answer") }
            return (ok, text)
        }
        #expect(call("page_list", "{}", "l0").text.contains("No saved pages"))
        #expect(call("page_save", ##"{"content":"# The plan\n\nGo","type":"plan"}"##, "s1").ok)
        guard case .pageUpserted(let page)? = ctl.waitEvent({ if case .pageUpserted = $0 { return true }; return false }) else { Issue.record("no event"); return }
        #expect(page.title == "The plan" && page.type == "plan" && page.sessionID == s.id)
        #expect(call("page_list", "{}", "l1").text.contains(page.id))
        // The Markdown comes back as it was written.
        #expect(call("page_read", #"{"id":"\#(page.id)"}"#, "r1").text.contains("# The plan"))
        #expect(!call("page_read", #"{"id":"nope"}"#, "r2").ok)
        #expect(!call("ask_user", #"{"question":"Go?","pageId":"nope"}"#, "a0").ok)

        agent.send(.callTool(sessionID: s.id, name: "ask_user", argumentsJSON: #"{"question":"Go?","pageId":"\#(page.id)","options":[{"id":"y","label":"Yes"}]}"#), id: "a1")
        guard case .attentionRaised(let a)? = ctl.waitEvent({ if case .attentionRaised(let a) = $0 { return a.title == "Go?" }; return false }) else { Issue.record("no card"); return }
        #expect(a.pageID == page.id && a.pageTitle == "The plan")
        ctl.send(.removePage(id: page.id), id: "d1")
        #expect(ctl.waitEvent { if case .pageRemoved(let id) = $0 { return id == page.id }; return false } != nil)
    }

    /// The whole path: an agent saves a page, its folder goes away, a phone lists and opens it.
    @Test func aPageOutlivesItsFile() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dir.appending(path: "chart.png"))
        let file = dir.appending(path: "report.html").path
        try Data(#"<html><head><title>Launch report</title></head><img src="chart.png"><img src="gone.png"></html>"#.utf8).write(to: URL(fileURLWithPath: file))

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        let agent = try TestClient(path: path)
        agent.send(.hello(ClientHello(client: .cli, clientVersion: "t", sessionToken: d.sessionToken(for: s.id))))
        func save(_ args: String, _ id: String) -> (ok: Bool, text: String) {
            agent.send(.callTool(sessionID: s.id, name: "page_save", argumentsJSON: args), id: id)
            let e = agent.waitEvent { if case .toolResult(id, _, _) = $0 { return true }; return false }
            guard case .toolResult(_, let ok, let text)? = e else { return (false, "no answer") }
            return (ok, text)
        }
        func reply(_ c: Command, _ id: String) -> (ok: Bool, payload: String?) {
            ctl.send(c, id: id)
            let e = ctl.waitEvent { if case .reply(id, _, _, _) = $0 { return true }; return false }
            guard case .reply(_, let ok, _, let p)? = e else { return (false, nil) }
            return (ok, p)
        }

        let saved = save(#"{"path":"\#(file)"}"#, "s1")
        #expect(saved.ok && saved.text.contains("Launch report") && saved.text.contains("gone.png") && !saved.text.contains("chart.png"))
        #expect(!save(#"{"path":"/etc/hosts"}"#, "s2").ok)
        #expect(!save(#"{}"#, "s3").ok)

        try FileManager.default.removeItem(at: dir)
        let listed = reply(.listPages, "l1")
        let pages = try JoinerWire.decoder.decode([SavedPage].self, from: Data((listed.payload ?? "").utf8))
        let page = try #require(pages.first)
        #expect(pages.count == 1 && page.title == "Launch report" && page.kind == .html && page.projectID == s.projectID)

        let opened = try JoinerWire.decoder.decode(FilePreview.self, from: Data((reply(.readPage(id: page.id), "o1").payload ?? "").utf8))
        #expect(opened.text?.contains("src=\"data:image/png;base64,") == true && opened.text?.contains("name=\"viewport\"") == true)
        // The button under the agent's reply asks for the file by path and gets the saved copy.
        let byPath = reply(.readFile(sessionID: s.id, path: file), "f1")
        #expect(byPath.ok && byPath.payload?.contains("data:image/png;base64,") == true)

        #expect(reply(.removePage(id: page.id), "d1").ok)
        #expect(!reply(.readPage(id: page.id), "o2").ok)
        #expect(!reply(.readFile(sessionID: s.id, path: file), "f2").ok)
    }
}
