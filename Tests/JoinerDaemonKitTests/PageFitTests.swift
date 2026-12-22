import Foundation
import Testing
import WebKit
@testable import JoinerDaemonKit

/// Every Showcase page fits a phone: the standard layer (`PageTemplate.standardized`) in a real WebKit
/// view, 390 px wide like an iPhone.
@MainActor
@Suite(.serialized) struct PageFitTests {
    private func render(_ html: String) async throws -> WKWebView {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        web.loadHTMLString(PageTemplate.withPolicy(Daemon.withViewport(PageTemplate.standardized(html))), baseURL: nil)
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            if !web.isLoading, (try? await web.evaluateJavaScript("document.readyState") as? String) == "complete" { break }
        }
        try await Task.sleep(for: .milliseconds(600))   // fit runs at load and again 400 ms later
        return web
    }

    private func js(_ web: WKWebView, _ script: String) async throws -> String {
        let v = try await web.evaluateJavaScript(script)
        return v.map { "\($0)" } ?? ""
    }

    @Test func aWideTableScrollsOnItsOwn() async throws {
        let cells = (1...14).map { "<td>column number \($0)</td>" }.joined()
        let web = try await render("<!doctype html><html><head><title>t</title></head><body><h1>Plan</h1><table><tr>\(cells)</tr></table></body></html>")
        #expect(try await js(web, "document.querySelector('table').parentElement.className") == "jc-scroll")
        #expect(try await js(web, "document.body.style.zoom") == "")
        #expect(try await js(web, "String(document.documentElement.scrollWidth <= innerWidth + 1)") == "true")
    }

    @Test func aFixedWidthBlockReflows() async throws {
        let web = try await render("<!doctype html><html><head><style>.wrap{width:780px;margin:0}</style></head><body><div class=wrap>Wide</div></body></html>")
        #expect(try await js(web, "document.body.style.zoom") == "")
        #expect(try await js(web, "String(document.querySelector('.wrap').getBoundingClientRect().width <= innerWidth)") == "true")
    }

    /// Fixed-width columns side by side can't reflow: the page is scaled until it fits.
    @Test func whatCantReflowIsScaledToFit() async throws {
        let cols = (1...3).map { _ in "<div class=c>col</div>" }.joined()
        let web = try await render("<!doctype html><html><head><style>.row{display:flex;gap:20px;padding:24px}.c{flex:none;width:260px}</style></head><body><div class=row>\(cols)</div></body></html>")
        let zoom = Double(try await js(web, "document.body.style.zoom")) ?? 1
        #expect(zoom < 1 && zoom >= 0.4)
        #expect(try await js(web, "String(document.documentElement.scrollWidth <= innerWidth + 1)") == "true")
    }

    @Test func thePageOwnStylesWin() async throws {
        let web = try await render("<!doctype html><html><head><style>body{font-family:Georgia}</style></head><body><div class=jc-card>x</div></body></html>")
        #expect(try await js(web, "getComputedStyle(document.body).fontFamily").contains("Georgia"))
        // The shared blocks are there for pages that use them.
        #expect(try await js(web, "getComputedStyle(document.querySelector('.jc-card')).borderTopLeftRadius") == "12px")
    }

    @Test func standardizedOnce() {
        let once = PageTemplate.standardized("<html><head></head><body>x</body></html>")
        #expect(PageTemplate.standardized(once) == once)
        #expect(once.contains("<script>") && once.range(of: "</script></body>") != nil)
    }
}
