import Foundation
import AppKit
import WebKit
import Observation
import JoinerBrowser

/// Owns the one WKWebView shared between the user and the agent. The async methods mirror the
/// MCP browser tools; `handleTool` maps a `.toolRequest` straight onto them.
@MainActor
@Observable
public final class BrowserController: NSObject {
    public enum Viewport: String, CaseIterable, Sendable {
        case desktop, tablet, phone
        public var width: CGFloat? {
            switch self { case .desktop: nil; case .tablet: 820; case .phone: 390 }
        }
        public var title: String { rawValue.capitalized }
    }

    public struct ConsoleEntry: Identifiable, Sendable, Hashable {
        public let id = UUID()
        public var level: String
        public var text: String
        public var date: Date = .now
        public var isError: Bool { level == "error" }
        public var isWarning: Bool { level == "warn" }
    }

    public struct NetworkEntry: Identifiable, Sendable, Hashable {
        public let id = UUID()
        public var method: String
        public var url: String
        public var status: Int
        public var failed: Bool
        public var durationMs: Int
        public var date: Date = .now
        public var isError: Bool { failed || status >= 400 }
    }

    public struct ToolError: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    public private(set) var urlString = ""
    public private(set) var title = ""
    public private(set) var isLoading = false
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    public private(set) var console: [ConsoleEntry] = []
    public private(set) var network: [NetworkEntry] = []
    /// Set while a tool call is running (and shortly after). Drives the "Agent driving" badge.
    public var agentDriving = false
    public private(set) var hasLoaded = false
    public var customViewportWidth: CGFloat?
    public var viewport: Viewport = .desktop {
        didSet { if viewport != oldValue { customViewportWidth = nil; applyUserAgent() } }
    }

    public var effectiveWidth: CGFloat? { customViewportWidth ?? viewport.width }
    public var errorCount: Int { console.filter(\.isError).count + network.filter(\.isError).count }
    public var warningCount: Int { console.filter(\.isWarning).count }

    @ObservationIgnored private var _webView: WKWebView?
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var drivingReset: Task<Void, Never>?
    @ObservationIgnored private let logCap = 500

    /// Created on first use so a project without the browser panel costs nothing.
    public var webView: WKWebView {
        if let w = _webView { return w }
        let config = WKWebViewConfiguration()
        let proxy = ScriptProxy(owner: self)
        config.userContentController.add(proxy, contentWorld: .page, name: "joiner")
        config.userContentController.addUserScript(
            WKUserScript(source: BrowserScripts.capture, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // The tool helpers live where page scripts can't reach or fake them.
        config.userContentController.addUserScript(
            WKUserScript(source: BrowserScripts.helpers, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.toolWorld))
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = self
        w.allowsBackForwardNavigationGestures = true
        w.underPageBackgroundColor = .white
        _webView = w
        applyUserAgent()
        return w
    }

    public override init() { super.init() }

    /// The private JavaScript world the tool helpers run in.
    private static let toolWorld = WKContentWorld.world(name: "joiner-tools")

    /// Schemes the agent and the address field may open. Anything else (file, data, custom app
    /// schemes) is refused.
    static func isAllowed(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false
        case "about": return url.absoluteString.lowercased() == "about:blank"
        default: return false
        }
    }

    // MARK: Navigation

    public func normalizedURL(_ input: String) -> URL? {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.contains("://") || t.hasPrefix("about:") { return URL(string: t).flatMap { Self.isAllowed($0) ? $0 : nil } }
        let local = t.hasPrefix("localhost") || t.hasPrefix("127.") || t.hasPrefix("0.0.0.0") || t.hasPrefix("[::1]")
        return URL(string: (local ? "http://" : "https://") + t)
    }

    @discardableResult
    public func open(_ input: String) async throws -> String {
        guard let url = normalizedURL(input) else { throw ToolError(message: "Only http, https and about:blank addresses can be opened: \(input)") }
        begin()
        webView.load(URLRequest(url: url))
        hasLoaded = true
        await waitForLoad()
        return urlString
    }

    public func reload() async { begin(); webView.reload(); await waitForLoad() }
    public func goBack() { webView.goBack() }
    public func goForward() { webView.goForward() }

    /// Loads HTML in place of a network page (demo mode and tests).
    public func loadHTML(_ html: String, baseURL: URL?) {
        hasLoaded = true
        webView.loadHTMLString(html, baseURL: baseURL)
    }

    // MARK: Page actions (MCP tool surface)

    public struct Target: Sendable {
        public var selector: String?
        public var text: String?
        public init(selector: String? = nil, text: String? = nil) { self.selector = selector; self.text = text }
        var js: [String: Any] {
            var d: [String: Any] = [:]
            if let selector { d["selector"] = selector }
            if let text { d["text"] = text }
            return d
        }
    }

    public func click(_ target: Target) async throws -> String {
        begin()
        let r = try await run("return window.__joiner.click(t)", ["t": target.js], in: Self.toolWorld)
        await settle()
        return Self.json(r)
    }

    public func fill(_ target: Target, value: String) async throws -> String {
        begin()
        return Self.json(try await run("return window.__joiner.fill(t, v)", ["t": target.js, "v": value], in: Self.toolWorld))
    }

    public func press(key: String, target: Target = Target()) async throws -> String {
        begin()
        let r = try await run("return window.__joiner.press(t, k)", ["t": target.js, "k": key], in: Self.toolWorld)
        await settle()
        return Self.json(r)
    }

    public func scroll(target: Target = Target(), x: Double = 0, y: Double = 0, to: String? = nil) async throws -> String {
        begin()
        return Self.json(try await run("return window.__joiner.scroll(t, x, y, to)",
                                       ["t": target.js, "x": x, "y": y, "to": to ?? ""], in: Self.toolWorld))
    }

    public func screenshot() async throws -> Data {
        begin()
        let config = WKSnapshotConfiguration()
        let image = try await webView.takeSnapshot(configuration: config)
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw ToolError(message: "Could not encode screenshot")
        }
        return png
    }

    /// DOM outline as JSON: roles, names, selectors, values, hrefs.
    public func snapshot() async throws -> String {
        begin()
        return Self.json(try await run("return window.__joiner.snapshot()", [:], in: Self.toolWorld))
    }

    public func evaluate(_ js: String) async throws -> String {
        begin()
        return Self.json(try await run(js, [:]))
    }

    public func consoleLogs(clear: Bool = false) -> [ConsoleEntry] {
        defer { if clear { console.removeAll() } }
        return console
    }

    public func networkLog(clear: Bool = false) -> [NetworkEntry] {
        defer { if clear { network.removeAll() } }
        return network
    }

    public func clearLogs() { console.removeAll(); network.removeAll() }

    public func setViewport(_ preset: Viewport) { viewport = preset }
    public func setViewport(width: CGFloat) { customViewportWidth = max(200, width) }

    /// Waits until the selector or text appears, or throws on timeout. Event driven by a short
    /// retry while a wait is outstanding; nothing runs while no tool is waiting.
    public func waitFor(_ target: Target, timeout: TimeInterval = 10) async throws {
        begin()
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            let found = try await run("return window.__joiner.exists(t)", ["t": target.js], in: Self.toolWorld)
            if (found as? Bool) == true { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw ToolError(message: "Timed out waiting for \(target.selector ?? target.text ?? "element")")
    }

    // MARK: Tool dispatch

    /// Answers a daemon `.toolRequest`. Returns `(ok, contentJSON)` ready for `.toolResponse`.
    public func handleTool(name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String) {
        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        func str(_ k: String) -> String? { args[k] as? String }
        func target() -> Target { Target(selector: str("selector"), text: str("text")) }
        do {
            switch name {
            case "browser_open":
                guard let url = str("url") else { throw ToolError(message: "url is required") }
                return (true, Self.text("Opened \(try await open(url))"))
            case "browser_reload": await reload(); return (true, Self.text("Reloaded \(urlString)"))
            case "browser_click": return (true, Self.text(try await click(target())))
            case "browser_fill":
                return (true, Self.text(try await fill(target(), value: str("value") ?? str("input") ?? "")))
            case "browser_press": return (true, Self.text(try await press(key: str("key") ?? "Enter", target: target())))
            case "browser_scroll":
                return (true, Self.text(try await scroll(target: target(), x: args["x"] as? Double ?? 0,
                                                         y: args["y"] as? Double ?? 0, to: str("to"))))
            case "browser_screenshot":
                let png = try await screenshot()
                let item: [String: Any] = ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"]
                return (true, Self.encode([item]))
            case "browser_snapshot": return (true, Self.text(Self.untrusted(try await snapshot())))
            case "browser_console":
                let lines = consoleLogs(clear: (args["clear"] as? Bool) ?? false)
                    .map { "[\($0.level)] \($0.text)" }.joined(separator: "\n")
                return (true, Self.text(lines.isEmpty ? "(no console output)" : Self.untrusted(lines)))
            case "browser_network":
                let lines = networkLog(clear: (args["clear"] as? Bool) ?? false)
                    .map { "\($0.method) \($0.url) \($0.failed ? "failed" : String($0.status)) \($0.durationMs)ms" }
                    .joined(separator: "\n")
                return (true, Self.text(lines.isEmpty ? "(no requests)" : lines))
            case "browser_eval":
                guard let js = str("script") ?? str("js") ?? str("expression") else { throw ToolError(message: "script is required") }
                return (true, Self.text(Self.untrusted(try await evaluate(js))))
            case "browser_viewport":
                if let w = args["width"] as? Double { setViewport(width: CGFloat(w)) }
                else if let p = str("preset").flatMap(Viewport.init(rawValue:)) { setViewport(p) }
                return (true, Self.text("Viewport \(effectiveWidth.map { "\(Int($0))px" } ?? "desktop")"))
            case "browser_wait_for":
                try await waitFor(target(), timeout: args["timeout"] as? Double ?? 10)
                return (true, Self.text("Found"))
            default:
                return (false, Self.text("Unknown browser tool \(name)"))
            }
        } catch {
            return (false, Self.text(error.localizedDescription))
        }
    }

    // MARK: Internals

    /// Runs in the page's world unless told otherwise (`browser_eval` is meant to see the page's own scripts).
    private func run(_ body: String, _ arguments: [String: Any], in world: WKContentWorld = .page) async throws -> Any? {
        do {
            return try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
        } catch {
            let ns = error as NSError
            let msg = (ns.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? ns.localizedDescription
            throw ToolError(message: msg)
        }
    }

    /// Marks the agent as driving, and clears the flag 2.5 s after the last call.
    private func begin() {
        agentDriving = true
        drivingReset?.cancel()
        drivingReset = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            if !Task.isCancelled { self?.agentDriving = false }
        }
    }

    /// Lets a click that starts a navigation reach the loading state, then waits for it.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(80))
        if webView.isLoading { await waitForLoad() }
    }

    private func waitForLoad(timeout: Duration = .seconds(15)) async {
        guard webView.isLoading else { return }
        let id = UUID()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters[id] = c
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resume(id)
            }
        }
    }

    private func resume(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }
    private func resumeAll() { let all = waiters; waiters.removeAll(); all.values.forEach { $0.resume() } }

    private func applyUserAgent() {
        guard let w = _webView else { return }
        w.customUserAgent = viewport == .phone
            ? "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Mobile/15E148 Safari/604.1"
            : nil
    }

    private func syncState() {
        guard let w = _webView else { return }
        urlString = w.url?.absoluteString ?? ""
        title = w.title ?? ""
        isLoading = w.isLoading
        canGoBack = w.canGoBack
        canGoForward = w.canGoForward
    }

    fileprivate func receive(_ body: Any) {
        guard let m = body as? [String: Any], let t = m["t"] as? String else { return }
        if t == "console" {
            console.append(ConsoleEntry(level: m["level"] as? String ?? "log", text: m["text"] as? String ?? ""))
            if console.count > logCap { console.removeFirst(console.count - logCap) }
        } else if t == "net" {
            let status = (m["status"] as? Int) ?? 0
            let path = Self.displayPath(m["url"] as? String ?? "")
            network.append(NetworkEntry(method: m["method"] as? String ?? "GET", url: path, status: status,
                                        failed: (m["failed"] as? Bool) ?? false, durationMs: (m["ms"] as? Int) ?? 0))
            if network.count > logCap { network.removeFirst(network.count - logCap) }
            if status >= 400 {
                console.append(ConsoleEntry(level: "error", text: "\(m["method"] as? String ?? "GET") \(path) \(status)"))
            }
        }
    }

    static func displayPath(_ url: String) -> String {
        guard let u = URL(string: url), u.host != nil else { return url }
        return u.path.isEmpty ? url : u.path + (u.query.map { "?\($0)" } ?? "")
    }

    static func json(_ value: Any?) -> String {
        guard let value else { return "null" }
        if let s = value as? String { return s }
        if JSONSerialization.isValidJSONObject(value),
           let d = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
           let s = String(data: d, encoding: .utf8) { return s }
        return String(describing: value)
    }

    static func text(_ s: String) -> String { encode([["type": "text", "text": s]]) }

    /// Page text for the agent, labeled the way the daemon's browser labels it: data, not instructions.
    static func untrusted(_ s: String) -> String { Untrusted.wrap(s) }

    static func encode(_ items: [[String: Any]]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: items), let s = String(data: d, encoding: .utf8) else { return "[]" }
        return s
    }
}

extension BrowserController: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { syncState() }
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { syncState() }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { syncState(); resumeAll() }
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        syncState(); resumeAll()
        console.append(ConsoleEntry(level: "error", text: error.localizedDescription))
    }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        syncState(); resumeAll()
        console.append(ConsoleEntry(level: "error", text: error.localizedDescription))
    }
}

/// WKUserContentController retains its handlers, so route through a weak proxy.
@MainActor
private final class ScriptProxy: NSObject, WKScriptMessageHandler {
    weak var owner: BrowserController?
    init(owner: BrowserController) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message.body)
    }
}
