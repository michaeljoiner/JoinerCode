import SwiftUI
import WebKit
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// A page that lives on the computer, loaded as the web view asks for each part of it (the page, its
/// pictures, styles, scripts, fonts, video and `fetch` calls) instead of arriving whole. Everything the
/// page requests goes through `LinkedSchemeHandler` to `Command.readLinked` for this one session; the
/// page has no other way out: no web access, no files from this iPhone, no script bridge, nothing saved.
struct LinkedPageView: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    let sessionID: SessionID
    let address: String
    @State private var model = LinkedPageModel()

    private var title: String {
        if !model.title.isEmpty { return model.title }
        return ComputerPath.lastComponent(LinkMime.path(of: address))
    }

    var body: some View {
        NavigationStack {
            Group {
                if let computer, let start = LinkedPageAddress.webURL(for: address) {
                    LinkedWebView(model: model, start: start, sessionID: sessionID, store: computer.store)
                        .overlay {
                            if let failure = model.failure {
                                ContentUnavailableView {
                                    Label("Can't open the page", systemImage: "exclamationmark.triangle")
                                } description: { Text(failure) } actions: {
                                    Button("Try again") { model.reload() }
                                }
                                .background(JC.bg)
                            }
                        }
                } else {
                    ContentUnavailableView("Can't open the page", systemImage: "exclamationmark.triangle",
                                           description: Text(computer == nil ? "Not connected to your computer." : "That address can't be opened here."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JC.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if model.canGoBack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { model.back() } label: { Image(systemName: "chevron.backward") }
                            .accessibilityLabel("Back")
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    if model.loading {
                        ProgressView()
                    } else {
                        Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Reload")
                    }
                }
            }
        }
        .presentationBackground(JC.bg)
    }
}

/// What the title bar shows about the web view.
@MainActor
@Observable
final class LinkedPageModel {
    var title = ""
    var canGoBack = false
    var loading = true
    var failure: String?
    @ObservationIgnored fileprivate weak var web: WKWebView?
    @ObservationIgnored fileprivate var start: URL?

    func back() { web?.goBack() }

    func reload() {
        failure = nil
        guard let web else { return }
        if web.url != nil, web.backForwardList.currentItem != nil { web.reload() }
        else if let start { web.load(URLRequest(url: start)) }
    }

    fileprivate func sync(_ web: WKWebView) {
        if title != (web.title ?? "") { title = web.title ?? "" }
        if canGoBack != web.canGoBack { canGoBack = web.canGoBack }
        if loading != web.isLoading { loading = web.isLoading }
    }
}

private struct LinkedWebView: UIViewRepresentable {
    let model: LinkedPageModel
    let start: URL
    let sessionID: SessionID
    let store: ClientStore

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> WKWebView {
        let handler = LinkedSchemeHandler(sessionID: sessionID, store: store)
        context.coordinator.handler = handler
        let config = WKWebViewConfiguration()
        // Nothing is kept: no cookies, storage or cache.
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.allowsInlineMediaPlayback = true
        for scheme in LinkedPageAddress.schemes { config.setURLSchemeHandler(handler, forURLScheme: scheme) }
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = context.coordinator
        w.uiDelegate = context.coordinator
        w.allowsBackForwardNavigationGestures = true
        w.isOpaque = false
        w.backgroundColor = .clear
        model.web = w
        model.start = start
        context.coordinator.observe(w)
        w.load(URLRequest(url: start))
        return w
    }

    func updateUIView(_ w: WKWebView, context: Context) {}

    static func dismantleUIView(_ w: WKWebView, coordinator: Coordinator) {
        coordinator.handler?.cancelAll()
        w.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let model: LinkedPageModel
        var handler: LinkedSchemeHandler?
        private var observers: [NSKeyValueObservation] = []
        private var committed = false

        init(model: LinkedPageModel) { self.model = model }

        func observe(_ w: WKWebView) {
            let sync: @Sendable (WKWebView, Any) -> Void = { [weak model] web, _ in
                Task { @MainActor in model?.sync(web) }
            }
            observers = [
                w.observe(\.title, options: [.new], changeHandler: { web, change in sync(web, change) }),
                w.observe(\.canGoBack, options: [.new], changeHandler: { web, change in sync(web, change) }),
                w.observe(\.isLoading, options: [.new], changeHandler: { web, change in sync(web, change) }),
            ]
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            let tapped = action.navigationType == .linkActivated
            let scheme = url.scheme?.lowercased() ?? ""
            if LinkedPageAddress.isPageScheme(scheme) {
                guard action.targetFrame?.isMainFrame == true else { return .allow }   // frames are checked per request
                guard tapped || action.navigationType == .backForward || action.navigationType == .reload || !committed else {
                    return LinkedPageGuard.allowsAutomaticNavigation(to: url, from: webView.url) ? .allow : .cancel
                }
                return .allow
            }
            if scheme == "about" || scheme == "blob" || scheme == "data" { return .allow }
            guard tapped else { return .cancel }
            // A real file or localhost address the page links to opens here, in the same view; the rest is the browser's.
            if let page = LinkedPageAddress.webURL(for: url.absoluteString) {
                webView.load(URLRequest(url: page))
            } else if ["http", "https", "mailto", "tel"].contains(scheme) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            return .cancel
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            committed = true
            model.failure = nil
            model.sync(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { model.sync(webView) }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            fail(error, webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            fail(error, webView)
        }

        private func fail(_ error: any Error, _ webView: WKWebView) {
            let ns = error as NSError
            // A navigation replaced by another (a tapped link while loading) is not a failure.
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
            if ns.domain == "WebKitErrorDomain", ns.code == 102 { return }
            model.failure = ns.localizedDescription
            model.sync(webView)
        }

        // `target="_blank"` and `window.open`: the navigation policy has already routed links; no new windows.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    }
}

/// Answers the page's requests from the computer. At most four are in flight; each is cancelled when the
/// web view stops it or the view closes. Each answer streams: a chunk goes to the web view as it arrives
/// and is dropped, so a video is never held whole.
@MainActor
final class LinkedSchemeHandler: NSObject, WKURLSchemeHandler {
    /// A picture a page embeds is scaled to this on the computer; one opened by itself is not.
    static let embeddedPixels = 2400
    /// One answer to a `Range` request carries at most this much, so a player that asks "from here to the end"
    /// doesn't pull the whole file; it asks again from where it is.
    static let rangeCap = 8 << 20

    private let sessionID: SessionID
    private let store: ClientStore
    private let limiter = LinkLimiter(limit: 4)
    private var jobs: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var live: Set<ObjectIdentifier> = []
    /// Tasks whose response has gone out: a failure after that can only end them, not answer them again.
    private var started: Set<ObjectIdentifier> = []

    init(sessionID: SessionID, store: ClientStore) {
        self.sessionID = sessionID
        self.store = store
    }

    func cancelAll() {
        for (_, job) in jobs { job.cancel() }
        jobs = [:]
        live = []
        started = []
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        live.insert(id)
        jobs[id] = Task { [weak self] in
            guard let self else { return }
            await self.serve(urlSchemeTask, id: id)
            self.jobs.removeValue(forKey: id)
            self.live.remove(id)
            self.started.remove(id)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        live.remove(id)
        jobs.removeValue(forKey: id)?.cancel()
    }

    private struct Refusal: Error { var status: Int; var message: String }

    private func serve(_ task: any WKURLSchemeTask, id: ObjectIdentifier) async {
        let request = task.request
        do {
            guard request.httpMethod == nil || request.httpMethod == "GET" else {
                throw Refusal(status: 405, message: "Only GET works on a page from your computer.")
            }
            guard let url = request.url, let address = LinkedPageAddress.address(for: url) else {
                throw Refusal(status: 400, message: "That address isn't on your computer.")
            }
            let document = request.mainDocumentURL ?? url
            guard LinkedPageGuard.allows(request: url, document: document) else {
                throw Refusal(status: 403, message: "This page can't reach that.")
            }
            try await limiter.acquire()
            do {
                try await stream(task, id: id, request: request, url: url, address: address, isDocument: url == document)
                await limiter.release()
            } catch {
                await limiter.release()
                throw error
            }
            if live.contains(id) { task.didFinish() }
        } catch is CancellationError {
            return
        } catch {
            guard live.contains(id) else { return }
            if !started.contains(id), let refusal = error as? Refusal, answerWithStatus(task, refusal) { task.didFinish(); return }
            task.didFailWithError(error)
        }
    }

    /// A refusal as an HTTP answer, so a page's script sees a status instead of a network error.
    private func answerWithStatus(_ task: any WKURLSchemeTask, _ refusal: Refusal) -> Bool {
        guard let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: refusal.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store"]) else { return false }
        task.didReceive(response)
        task.didReceive(Data(refusal.message.utf8))
        return true
    }

    /// Reads one piece. The base64 is decoded off the main actor.
    private func read(_ request: LinkedRequest) async throws -> (LinkedData, Data) {
        let json = try await store.request(.readLinked(sessionID: sessionID, request: request), timeout: .seconds(60))
        guard let json else { throw Refusal(status: 502, message: "The computer sent an empty reply.") }
        return try await Task.detached(priority: .userInitiated) {
            let info = try JoinerWire.decoder.decode(LinkedData.self, from: Data(json.utf8))
            guard let bytes = Data(base64Encoded: info.data) else { throw Refusal(status: 502, message: "The computer sent bytes this iPhone can't read.") }
            return (info, bytes)
        }.value
    }

    private func stream(_ task: any WKURLSchemeTask, id: ObjectIdentifier, request: URLRequest, url: URL,
                        address: String, isDocument: Bool) async throws {
        let range = ByteRange.parse(request.value(forHTTPHeaderField: "Range"))
        let path = LinkMime.path(of: address)
        let scaled = !isDocument && range == nil && LinkedPageGuard.scalable(path: path)
        let maxPixels = scaled ? Self.embeddedPixels : nil
        // A suffix range needs the size first: a one-byte read gives it.
        let firstOffset = range?.first ?? 0
        let firstLength = range != nil && range?.first == nil ? 1 : LinkedRequest.maxLength
        var (info, bytes) = try await read(LinkedRequest(address: address, offset: firstOffset, length: firstLength, maxPixels: maxPixels))
        try Task.checkCancellation()
        guard live.contains(id) else { return }

        let mime = LinkMime.resolve(reported: info.mediaType, path: path)
        var headers = ["Content-Type": mime, "Cache-Control": "no-store", "Accept-Ranges": "bytes"]
        if mime.hasPrefix("text/html") {
            // This app's schemes (the handler decides what each page may read), and https for the fonts and
            // libraries pages load from the web. Other schemes stay shut.
            headers["Content-Security-Policy"] = "default-src 'self' jcfile: jchttp: jchttps: https: wss: data: blob: 'unsafe-inline' 'unsafe-eval'; form-action 'none'"
        }

        // The computer followed the page elsewhere on the same server: go there, so relative links work.
        // Or it leaves the computer, which is for the browser.
        if isDocument, let location = info.location, location != address, let html = LinkedPageMove.html(to: location, status: info.status, from: url) {
            try send(task, id: id, url: url, status: 200, headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"], body: Data(html.utf8))
            return
        }

        guard (200..<300).contains(info.status) else {
            if info.status == 404, isDocument, bytes.isEmpty {
                bytes = Data("<!doctype html><meta name=viewport content=\"width=device-width\"><body style=\"font:17px -apple-system;padding:24px\">\(LinkRoute.missingMessage)".utf8)
                headers["Content-Type"] = "text/html; charset=utf-8"
            }
            headers["Content-Length"] = String(bytes.count)
            try send(task, id: id, url: url, status: info.status, headers: headers, body: bytes)
            return
        }

        let total = info.total
        var first = 0
        var last = max(total - 1, 0)
        var status = 200
        if let range {
            guard let wanted = range.resolve(total: total, cap: Self.rangeCap) else {
                headers["Content-Range"] = "bytes */\(total)"
                headers["Content-Length"] = "0"
                try send(task, id: id, url: url, status: 416, headers: headers, body: Data())
                return
            }
            first = wanted.lowerBound
            last = wanted.upperBound
            status = 206
            headers["Content-Range"] = "bytes \(first)-\(last)/\(total)"
            if info.offset != first {
                // Suffix range: the probe was only for the size.
                (info, bytes) = try await read(LinkedRequest(address: address, offset: first, length: min(LinkedRequest.maxLength, last - first + 1), maxPixels: maxPixels))
                try Task.checkCancellation()
                guard live.contains(id) else { return }
            }
        }
        headers["Content-Length"] = String(total == 0 ? 0 : last - first + 1)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            throw Refusal(status: 500, message: "The answer couldn't be made.")
        }
        task.didReceive(response)
        started.insert(id)

        var position = first
        while total > 0 {
            let want = last - position + 1
            let chunk = bytes.count > want ? bytes.prefix(want) : bytes[...]
            guard !chunk.isEmpty else { throw Refusal(status: 502, message: "The computer stopped sending the file.") }
            task.didReceive(Data(chunk))
            position += chunk.count
            guard position <= last else { break }
            (info, bytes) = try await read(LinkedRequest(address: address, offset: position, length: min(LinkedRequest.maxLength, last - position + 1), maxPixels: maxPixels))
            try Task.checkCancellation()
            guard live.contains(id) else { return }
            guard (200..<300).contains(info.status), info.offset == position else {
                throw Refusal(status: 502, message: "The computer's answer changed while the file was loading.")
            }
        }
    }

    private func send(_ task: any WKURLSchemeTask, id: ObjectIdentifier, url: URL, status: Int, headers: [String: String], body: Data) throws {
        guard live.contains(id) else { return }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            throw Refusal(status: 500, message: "The answer couldn't be made.")
        }
        task.didReceive(response)
        started.insert(id)
        if !body.isEmpty { task.didReceive(body) }
    }
}
