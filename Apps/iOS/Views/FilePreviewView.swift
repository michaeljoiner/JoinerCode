import SwiftUI
import JoinerRemoteKit
import WebKit
import PDFKit
import QuickLook
import JoinerProtocol
import JoinerCore

/// Files an agent mentions that the phone can show: a page, a document, a picture, a PDF.
enum PreviewablePaths {
    /// Up to four distinct paths in the text, in order: ones with a folder, or written as `code`.
    /// Scans word by word, skips words too long to be a path and stops after the first 40 KB, so a base64
    /// blob in a reply can't make the pattern run long.
    static func find(in text: String) -> [String] {
        let pattern = /[\w.~\/@+-]*[\w-]\.(?:html?|md|markdown|png|jpe?g|gif|webp|pdf|svg|csv|json|txt)\b/
        var out: [String] = []
        for token in text.prefix(40_000).split(whereSeparator: \.isWhitespace) where token.utf8.count <= 300 {
            for m in token.matches(of: pattern) {
                let p = String(m.output).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
                let quoted = token[..<m.range.lowerBound].last == "`"
                guard p.contains("/") || quoted, !p.hasPrefix("http"), !out.contains(p) else { continue }
                out.append(p)
                if out.count == 4 { return out }
            }
        }
        return out
    }
}

/// A row of files under a reply; each opens in a preview sheet.
struct FileChips: View {
    let sessionID: SessionID
    let paths: [String]
    @State private var open: PreviewTarget?

    struct PreviewTarget: Identifiable { let path: String; var id: String { path } }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(paths, id: \.self) { p in
                    Button { open = PreviewTarget(path: p) } label: {
                        Label(ComputerPath.lastComponent(p), systemImage: Self.icon(p))
                            .font(.footnote.weight(.medium)).lineLimit(1)
                            .padding(.horizontal, 10).frame(height: 30)
                            .background(Capsule().fill(QI.control))
                    }
                    .buttonStyle(.plain).foregroundStyle(JC.accent)
                }
            }
        }
        .scrollIndicators(.never)
        .sheet(item: $open) { FilePreviewView(sessionID: sessionID, path: $0.path) }
    }

    static func icon(_ p: String) -> String {
        switch ComputerPath.pathExtension(p).lowercased() {
        case "html", "htm", "svg": "safari"
        case "png", "jpg", "jpeg", "gif", "webp": "photo"
        case "pdf": "doc.richtext"
        case "mp4", "mov", "m4v", "webm": "film"
        case "mp3", "m4a", "wav", "aac": "waveform"
        case "zip": "doc.zipper"
        case "xlsx", "xls", "csv", "numbers": "tablecells"
        case "pptx", "ppt", "key": "rectangle.on.rectangle"
        default: "doc.text"
        }
    }
}

/// A fetched file with everything the preview draws, prepared off the main actor.
private struct PreparedPreview: Sendable {
    var file: FilePreview
    /// The file written for the share sheet (inside `shareDirectory`).
    var shareURL: URL?
    var shareDirectory: URL?
    var image: UIImage?
    var pdf: Data?
}

/// Fetches the file from the Mac and shows it the way its kind reads best.
struct FilePreviewView: View {
    /// A name for the share copy: the computer's file name (Mac or Windows path), made safe for this
    /// iPhone's file system.
    nonisolated static func localName(_ path: String) -> String {
        let name = ComputerPath.lastComponent(path).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return name.isEmpty || name == "-" ? "file" : name
    }

    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    /// A file as it is on the computer now, or the copy of a page the computer keeps.
    private enum Source { case file(SessionID, String), page(SavedPage) }
    private let source: Source
    @State private var prepared: PreparedPreview?
    @State private var problem: String?

    init(sessionID: SessionID, path: String) { source = .file(sessionID, path) }
    init(page: SavedPage) { source = .page(page) }

    private var title: String {
        switch source {
        case .file(_, let path): ComputerPath.lastComponent(path)
        case .page(let page): page.title
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let prepared { content(prepared) }
                else if let problem {
                    ContentUnavailableView("Can't preview", systemImage: "doc.questionmark", description: Text(problem))
                } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JC.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if let url = prepared?.shareURL { ToolbarItem(placement: .topBarLeading) { ShareLink(item: url) } }
            }
        }
        .presentationBackground(JC.bg)
        .task { await load() }
        .onDisappear { removeShareFile() }
    }

    @ViewBuilder
    private func content(_ p: PreparedPreview) -> some View {
        let f = p.file
        switch f.kind {
        case .html:
            HTMLView(html: f.text ?? "")
        case .markdown:
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(ReadableMarkdown.blocks(f.text ?? "", cacheKey: "preview|\(f.path)").enumerated()), id: \.offset) { _, b in
                        switch b {
                        case .text(let a): Text(a).font(.body).foregroundStyle(JC.text).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
                        case .code(let c): Text(c).font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
                .padding(18).textSelection(.enabled)
            }
        case .text:
            ScrollView([.vertical, .horizontal]) {
                Text(f.text ?? "").font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                    .padding(14).textSelection(.enabled)
            }
        case .image:
            if let img = p.image {
                ScrollView([.vertical, .horizontal]) { Image(uiImage: img).resizable().scaledToFit().frame(maxWidth: 1200) }
            } else { Text("The image couldn't be decoded.").foregroundStyle(JC.text2) }
        case .pdf:
            if let data = p.pdf { PDFKitView(data: data) }
        case .file:
            // Word, Excel, Keynote, video and the rest: QuickLook reads most of them; Share sends the rest on.
            if let url = p.shareURL { QuickLookView(url: url) }
            else { Text("The file couldn't be saved on this iPhone.").foregroundStyle(JC.text2) }
        }
    }

    private func removeShareFile() {
        guard let dir = prepared?.shareDirectory else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// The `FilePreview` JSON. A page opened before comes from this iPhone.
    private func fetch(_ computer: Computer) async throws -> String? {
        switch source {
        case .file(let sessionID, let path):
            return try await computer.store.request(.readFile(sessionID: sessionID, path: path), timeout: .seconds(30))
        case .page(let page):
            let cache = computer.pageCache
            if let kept = await Task.detached(operation: { cache.content(page) }).value { return kept }
            guard computer.isReachable else {
                throw ClientStore.RequestError(message: "\(computer.name) is out of reach, and this page hasn't been opened on this iPhone yet.")
            }
            let json = try await computer.store.request(.readPage(id: page.id), timeout: .seconds(60))
            if let json, !computer.isDemo { await Task.detached { cache.save(json, for: page) }.value }
            return json
        }
    }

    /// Fetches, then decodes the reply, the base64 payload and the image, and writes the share file, all
    /// off the main actor. Nothing in `body` decodes or touches the disk.
    private func load() async {
        guard let computer else { problem = "Not connected to your computer."; return }
        do {
            guard let json = try await fetch(computer) else {
                problem = "The computer sent an empty reply."
                return
            }
            let result = await Task.detached(priority: .userInitiated) { () -> PreparedPreview? in
                guard let file = try? JoinerWire.decoder.decode(FilePreview.self, from: Data(json.utf8)) else { return nil }
                let data = file.data.flatMap { Data(base64Encoded: $0) }
                var out = PreparedPreview(file: file)
                if file.kind == .image, let data { out.image = ReadableImages.downsample(data, maxPixels: 2400) }
                if file.kind == .pdf { out.pdf = data }
                if let bytes = data ?? file.text.map({ Data($0.utf8) }) {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    let url = dir.appendingPathComponent(Self.localName(file.path))
                    if (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
                       (try? bytes.write(to: url)) != nil {
                        out.shareURL = url
                        out.shareDirectory = dir
                    }
                }
                return out
            }.value
            guard let result else { problem = "The file couldn't be read."; return }
            if Task.isCancelled {
                if let dir = result.shareDirectory { try? FileManager.default.removeItem(at: dir) }
                return
            }
            prepared = result
        } catch { problem = error.localizedDescription }
    }
}

/// Runs the page with nothing saved and no way to leave it: once the page has loaded, every
/// navigation (links, redirects, forms) is refused. Scripts run, so a report's charts draw; the page
/// can't reach anything on the phone, and its local styles and scripts arrive inlined by the computer.
private struct HTMLView: UIViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = context.coordinator
        w.isOpaque = false
        w.backgroundColor = .clear
        w.loadHTMLString(html, baseURL: nil)
        return w
    }
    func updateUIView(_ w: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private var loaded = false

        // The initial `loadHTMLString` (about:blank, no base URL) is the only navigation allowed. Checking
        // the URL too stops a `<meta http-equiv="refresh">`, which runs without JavaScript, before it loads.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            !loaded && navigationAction.targetFrame?.isMainFrame == true
                && navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }
    }
}

/// QuickLook inside the sheet, for documents the other views don't read.
private struct QuickLookView: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Source { Source(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return c
    }
    func updateUIViewController(_ c: QLPreviewController, context: Context) {}

    final class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { url as NSURL }
    }
}

private struct PDFKitView: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.document = PDFDocument(data: data)
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {}
}
