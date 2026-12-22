import SwiftUI
import WebKit
import PDFKit
import JoinerProtocol
import JoinerCore

/// Small pictures of Showcase pages for the gallery, drawn on this iPhone from the page itself. Kept in
/// memory and in Caches, named for the page's version, so each is drawn once. Drawn one at a time: a web
/// view is heavy, and the gallery only asks for the tiles on screen.
@MainActor
final class PageThumbnails {
    static let shared = PageThumbnails()
    /// Bigger pages get their type's symbol unless they were opened here before: a gallery shouldn't pull
    /// megabytes over a phone connection.
    static let maxFetchBytes = 4 << 20
    /// The part of the page a tile shows, in points: a phone's width, and the gallery tile's shape.
    static let pageSize = CGSize(width: 390, height: 488)

    private let memory = NSCache<NSString, UIImage>()
    private var working: Task<Void, Never>?
    /// The web view, kept from one page to the next: starting one takes most of a second.
    private var camera: PageCamera?
    private var dropCamera: Task<Void, Never>?
    /// Pages that gave no picture this launch, so scrolling back doesn't try again.
    private var failed: Set<String> = []

    private init() { memory.countLimit = 120 }

    private static func key(_ computer: Computer, _ page: SavedPage) -> String {
        computer.id.filter { $0.isLetter || $0.isNumber || $0 == "-" } + "-" + ShowcaseLogic.cacheName(page).replacingOccurrences(of: ".json", with: "")
    }

    nonisolated private static func file(_ key: String) -> URL {
        URL.cachesDirectory.appending(path: "page-thumbnails", directoryHint: .isDirectory).appending(path: key + ".jpg")
    }

    func held(_ page: SavedPage, on computer: Computer) -> UIImage? {
        memory.object(forKey: Self.key(computer, page) as NSString)
    }

    /// The picture, or nil when the page can't be had or drawn.
    func thumbnail(_ page: SavedPage, on computer: Computer) async -> UIImage? {
        let key = Self.key(computer, page)
        if let image = memory.object(forKey: key as NSString) { return image }
        let kept = await Task.detached { UIImage(contentsOfFile: Self.file(key).path)?.preparingForDisplay() }.value
        if let kept { memory.setObject(kept, forKey: key as NSString); return kept }
        guard !failed.contains(key), !Task.isCancelled, let content = await content(page, on: computer), !Task.isCancelled else { return nil }

        // Behind whatever is being drawn now.
        let before = working
        let task = Task { () -> UIImage? in
            await before?.value
            return Task.isCancelled ? nil : await self.draw(content)
        }
        working = Task { _ = await task.value }
        let image = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard let image else {
            if !Task.isCancelled { failed.insert(key) }
            return nil
        }
        memory.setObject(image, forKey: key as NSString)
        if !computer.isDemo {
            Task.detached(priority: .utility) {
                let url = Self.file(key)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? image.jpegData(compressionQuality: 0.8)?.write(to: url, options: .atomic)
            }
        }
        return image
    }

    /// The page from this iPhone's copy, else from the computer. A fetched one is kept, so it also opens at
    /// once, and while the computer is out of reach.
    private func content(_ page: SavedPage, on computer: Computer) async -> FilePreview? {
        let cache = computer.pageCache
        var json = await Task.detached { cache.content(page) }.value
        if json == nil {
            guard computer.isReachable, page.size <= Self.maxFetchBytes else { return nil }
            json = try? await computer.store.request(.readPage(id: page.id), timeout: .seconds(60))
            if let json, !computer.isDemo { Task.detached { cache.save(json, for: page) } }
        }
        guard let json else { return nil }
        return await Task.detached { try? JoinerWire.decoder.decode(FilePreview.self, from: Data(json.utf8)) }.value
    }

    private func photograph(_ html: String) async -> UIImage? {
        dropCamera?.cancel()
        let c = camera ?? PageCamera(size: Self.pageSize)
        camera = c
        let image = await c.picture(of: html)
        // A failed one may have lost its web process; the next page gets a new one.
        if image == nil { dropNow() }
        dropCamera = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.dropNow() }
        }
        return image
    }

    private func dropNow() { camera?.close(); camera = nil }

    private func draw(_ file: FilePreview) async -> UIImage? {
        switch file.kind {
        case .html:
            guard let html = file.text else { return nil }
            return await photograph(html)
        case .image:
            guard let data = file.data.flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return await Task.detached { ReadableImages.downsample(data, maxPixels: 900) }.value
        case .pdf:
            guard let data = file.data.flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return await Task.detached { PDFDocument(data: data)?.page(at: 0)?.thumbnail(of: CGSize(width: 600, height: 900), for: .cropBox) }.value
        case .markdown, .text, .file:
            return nil
        }
    }
}

/// Loads a page in a web view behind the app and photographs the top of it. The same limits as the page
/// viewer: nothing saved, and no way to leave the page.
@MainActor
private final class PageCamera: NSObject, WKNavigationDelegate {
    private var loaded: CheckedContinuation<Bool, Never>?
    private let web: WKWebView

    init(size: CGSize) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        web = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        super.init()
        web.navigationDelegate = self
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
    }

    func close() {
        finish(false)
        web.stopLoading()
        web.removeFromSuperview()
    }

    func picture(of html: String) async -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return nil }
        // In the window, under everything: outside one, WebKit may not draw at all.
        if web.window !== window { window.insertSubview(web, at: 0) }

        // A page that never finishes loading is photographed as it is.
        let limit = Task { try? await Task.sleep(for: .seconds(6)); if !Task.isCancelled { finish(true) } }
        let ok = await withCheckedContinuation { c in
            loaded = c
            web.loadHTMLString(html, baseURL: nil)
        }
        limit.cancel()
        guard ok, !Task.isCancelled else { return nil }
        // Charts and fonts settle just after the load.
        try? await Task.sleep(for: .milliseconds(250))
        let shot = WKSnapshotConfiguration()
        shot.rect = web.bounds
        return try? await web.takeSnapshot(configuration: shot)
    }

    private func finish(_ ok: Bool) {
        loaded?.resume(returning: ok)
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(false) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(false) }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        loaded != nil && navigationAction.targetFrame?.isMainFrame == true && navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }
}
