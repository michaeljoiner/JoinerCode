import AppKit
import SwiftUI
import WebKit
import JoinerProtocol
import JoinerTerminal

extension AppModel {
    /// What a click in `id`'s terminal or replies points at. The daemon knows: it reads the conversation, so it
    /// finds the file behind a title that shows no path.
    func resolveLink(_ id: SessionID, _ tap: LinkTap) async -> LinkAnswer {
        guard !isDemo, store.daemonFeatures.contains(DaemonFeature.links) else { return .unavailable }
        do {
            let found = try await store.request(.resolveLink(sessionID: id, tap: tap), as: LinkTarget?.self, timeout: .seconds(6))
            return found.map(LinkAnswer.target) ?? .nothing
        } catch { return .unavailable }
    }

    /// Follows a link in the Reader: the browser for pages, its own app for anything else.
    func followLink(_ link: String, in id: SessionID?) {
        if let page = SavedPage.id(fromLink: link) { openShowcase(page, in: id.flatMap { store.session($0)?.projectID }); return }
        let base = id.flatMap { store.session($0) }.map { $0.worktree?.path ?? $0.cwd }
        Task {
            if let id {
                switch await resolveLink(id, LinkTap(address: link)) {
                case .target(let t):
                    switch t.kind {
                    case .web, .local: if let u = t.url.flatMap(URL.init(string:)), LinkOpener.perform(.init(url: u)) { return }
                    case .file, .folder:
                        if let p = t.path, LinkOpener.perform(.init(url: URL(fileURLWithPath: p), line: t.line, column: t.column)) { return }
                    case .missing: break
                    }
                    TerminalSound.beep()
                    return
                case .nothing, .unavailable: break
                }
            }
            if !LinkOpener.open(link, base: base) { TerminalSound.beep() }
        }
    }

    /// Shows a page in the project's Browser panel, in a viewer of the owner's own.
    func openLinkedPage(_ url: URL, from id: SessionID) {
        guard let project = store.session(id)?.projectID else { return }
        if let page = SavedPage.id(fromLink: url.absoluteString) { openShowcase(page, in: project); return }
        linkedPages[project] = url
        panels[project] = .browser
    }
}

/// A page the owner opened from a link. It is not the browser agents drive: their tools can't see it or
/// reach the files it loads. A file may load what sits in its own folder.
struct LinkedPagePane: View {
    let url: URL
    let close: () -> Void
    @State private var page = LinkedPage()

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                button("chevron.left", "Back", enabled: page.canGoBack) { page.view.goBack() }
                button("arrow.clockwise", "Reload") { page.load(url, again: true) }
                Text(page.title.isEmpty ? url.lastPathComponent : page.title)
                    .font(JC.ui(JC.Size.bodySmall, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .help(url.isFileURL ? url.path : url.absoluteString)
                    .frame(maxWidth: .infinity, alignment: .leading)
                button("arrow.up.forward.square", "Open in your browser") { NSWorkspace.shared.open(page.view.url ?? url) }
                button("xmark", "Close page", action: close)
            }
            ZStack {
                LinkedWebView(page: page)
                if let problem = page.problem {
                    Text(problem).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                        .multilineTextAlignment(.center).padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(QI.inset)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 16, trailing: 16))
        .onAppear { page.load(url) }
        .onChange(of: url) { _, new in page.load(new) }
    }

    private func button(_ symbol: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(JC.ui(JC.Size.caption, weight: .semibold))
                .frame(width: 26, height: 28)
                .foregroundStyle(enabled ? Color.primary : Color.primary.opacity(0.3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).help(label).accessibilityLabel(label)
    }
}

private struct LinkedWebView: NSViewRepresentable {
    let page: LinkedPage
    func makeNSView(context: Context) -> WKWebView { page.view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

@MainActor @Observable
final class LinkedPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var title = ""
    private(set) var canGoBack = false
    private(set) var problem: String?
    @ObservationIgnored private var shown: URL?
    @ObservationIgnored private(set) lazy var view: WKWebView = {
        let w = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        return w
    }()

    func load(_ url: URL, again: Bool = false) {
        guard again || shown != url else { return }
        shown = url
        problem = nil
        if url.isFileURL { view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent()) }
        else { view.load(URLRequest(url: url)) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let u = action.request.url else { return .cancel }
        switch u.scheme?.lowercased() {
        case "http", "https", "file", "about", "blob", "data": return .allow
        // Mail, phone and other apps: only from a click.
        default:
            if action.navigationType == .linkActivated { NSWorkspace.shared.open(u) }
            return .cancel
        }
    }

    /// A link that asks for a new window goes to the browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.navigationType == .linkActivated, let u = action.request.url { _ = LinkOpener.perform(.init(url: u)) }
        return nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { problem = nil }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        title = webView.title ?? ""
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        let e = error as NSError
        // 102: the page turned into a download. Cancelled: another load took over.
        guard e.code != NSURLErrorCancelled, !(e.domain == "WebKitErrorDomain" && e.code == 102) else { return }
        problem = "Couldn't open this page. \(e.localizedDescription)"
    }
}
