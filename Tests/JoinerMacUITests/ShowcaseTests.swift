import Foundation
import Testing
import WebKit
import JoinerProtocol
@testable import JoinerMacUI

@MainActor @Suite(.serialized) struct ShowcaseTests {
    private func url(_ s: String) throws -> URL { try #require(URL(string: s)) }

    /// A saved page stays on itself: only a click goes anywhere, and then to the browser.
    @Test func aPageGoesNowhereByItself() throws {
        #expect(ShowcaseWeb.follow(try url("about:blank#top"), clicked: true, main: true) == .stay)
        #expect(ShowcaseWeb.follow(try url("https://example.com"), clicked: true, main: true) == .browser)
        #expect(ShowcaseWeb.follow(try url("https://example.com/?d=1"), clicked: false, main: true) == .refuse)
        #expect(ShowcaseWeb.follow(try url("file:///etc/hosts"), clicked: true, main: true) == .refuse)
        #expect(ShowcaseWeb.follow(try url("data:text/html,x"), clicked: true, main: true) == .refuse)
        #expect(ShowcaseWeb.follow(try url("data:text/html,x"), clicked: false, main: false) == .stay)
        #expect(ShowcaseWeb.follow(try url("joiner-page://ab-1"), clicked: true, main: true) == .page("ab-1"))
        #expect(ShowcaseWeb.follow(try url("joiner-page://ab-1"), clicked: false, main: true) == .refuse)
    }

    private func page(_ id: String, _ project: ProjectID, _ at: Date, version: Int = 1) -> SavedPage {
        SavedPage(id: id, title: id, path: id + ".md", kind: .html, size: 1, createdAt: at, updatedAt: at, projectID: project, version: version)
    }

    @Test func eventsKeepTheListAndTheDotCurrent() async throws {
        let m = AppModel(offline: ())
        m.store.start(client: .mac, version: "t")
        await UIPump.pump(0.5)
        await m.loadShowcase()
        let count = try #require(m.store.pages?.count)
        #expect(count > 0)
        let project = "ledger"
        m.markShowcaseSeen(in: project)
        #expect(!m.hasNewShowcase(in: project))
        m.store.apply(.pageUpserted(page("new", project, .now + 5)))
        #expect(m.store.pages?.first?.id == "new" && m.store.pages?.count == count + 1 && m.hasNewShowcase(in: project))
        #expect(!m.hasNewShowcase(in: "other"))
        m.store.apply(.pageUpserted(page("new", project, .now + 6, version: 2)))
        #expect(m.store.pages?.count == count + 1)
        m.markShowcaseSeen(in: project)
        #expect(!m.hasNewShowcase(in: project))
        m.store.apply(.pageRemoved(id: "new"))
        #expect(m.store.pages?.count == count)

        m.openShowcase("demo-relay", in: project)
        #expect(m.panels[project] == .showcase && m.showcasePage[project] == "demo-relay" && m.selection == .project(project))
    }

    /// Scripts in a saved page run, and it can neither fetch nor leave.
    @Test func aPageRunsButCantReachTheNetwork() async throws {
        let w = ShowcaseWeb()
        w.view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        let policy = "default-src 'none'; script-src 'unsafe-inline'; connect-src data: blob:"
        w.show(FilePreview(path: "p", kind: .html, mediaType: "text/html", text: """
            <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(policy)"><title>start</title>
            <script>document.title='ran';fetch('http://127.0.0.1:9/').catch(()=>{document.title='blocked'});location.href='https://example.invalid/'</script>
            """))
        for _ in 0..<40 where w.view.title != "blocked" { await UIPump.pump(0.1) }
        #expect(w.view.title == "blocked")
        #expect(w.view.url?.absoluteString == "about:blank")
    }
}
