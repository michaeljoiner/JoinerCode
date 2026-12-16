import Foundation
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
