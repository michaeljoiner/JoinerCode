import Foundation
import Synchronization
import JoinerProtocol

// Pages: the HTML and Markdown an agent made for the owner (`page_save`), kept as self-contained copies so
// a phone can open them any time. `readFile` only works while the session and the file exist; these outlive
// both. One folder next to the daemon's state: `index.json` and one `<id>.json` per page, which is the
// `FilePreview` reply as it goes out, so opening a page is one file read.

/// The saved pages on disk. Every call reads or writes files: use it off the daemon queue.
final class PageLibrary: Sendable {
    static let maxPages = 300
    static let maxTotalBytes = 500 << 20

    let folder: URL
    /// The index, loaded on first use. The lock also covers the files, so an index never names a page
    /// another call is removing.
    private let pages = Mutex<[SavedPage]?>(nil)

    init(folder: URL) { self.folder = folder }

    private var indexURL: URL { folder.appending(path: "index.json") }
    private func contentURL(_ id: String) -> URL { folder.appending(path: id + ".json") }

    /// Newest first.
    func list() -> [SavedPage] {
        pages.withLock { p in load(&p).sorted { $0.updatedAt > $1.updatedAt } }
    }

    /// The `FilePreview` JSON of a page.
    func content(_ id: String) -> String? {
        pages.withLock { p in
            guard load(&p).contains(where: { $0.id == id }) else { return nil }
            return (try? Data(contentsOf: contentURL(id))).map { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// The page saved from `path`, for a file that no longer exists.
    func content(savedFrom path: String, projectID: ProjectID?) -> String? {
        let wanted = Self.plain(path)
        let match = list().first { Self.plain($0.path) == wanted && $0.projectID == projectID }
        return match.flatMap { content($0.id) }
    }

    /// Foundation writes /private/tmp as /tmp only while the file exists.
    private static func plain(_ path: String) -> String {
        path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    /// Saves a page, replacing the one saved from the same file in the same project. The oldest pages go
    /// once there are more than `maxPages` or they take more than `maxTotalBytes`.
    func save(_ preview: FilePreview, title: String, projectID: ProjectID?, projectName: String?, agentTitle: String?,
              now: Date = .now) throws -> (page: SavedPage, replaced: Bool) {
        try pages.withLock { p in
            var all = load(&p)
            let data = try JoinerWire.encoder.encode(preview)
            let old = all.first { $0.path == preview.path && $0.projectID == projectID }
            let page = SavedPage(id: old?.id ?? UUID().uuidString.lowercased(), title: title, path: preview.path, kind: preview.kind,
                                 size: data.count, createdAt: old?.createdAt ?? now, updatedAt: now,
                                 projectID: projectID, projectName: projectName, agentTitle: agentTitle)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: contentURL(page.id), options: .atomic)
            all.removeAll { $0.id == page.id }
            all.append(page)
            all.sort { $0.updatedAt > $1.updatedAt }
            var total = 0
            let kept = all.enumerated().filter { i, x in
                total += x.size
                return i == 0 || (i < Self.maxPages && total <= Self.maxTotalBytes)
            }.map(\.element)
            // The index first: a page it no longer names is only a stray file.
            try write(kept)
            p = kept
            let keptIDs = Set(kept.map(\.id))
            for gone in all where !keptIDs.contains(gone.id) { try? FileManager.default.removeItem(at: contentURL(gone.id)) }
            return (page, old != nil)
        }
    }

    func remove(_ id: String) throws -> Bool {
        try pages.withLock { p in
            let all = load(&p)
            guard all.contains(where: { $0.id == id }) else { return false }
            let kept = all.filter { $0.id != id }
            try write(kept)
            p = kept
            try? FileManager.default.removeItem(at: contentURL(id))
            return true
        }
    }

    private func load(_ p: inout [SavedPage]?) -> [SavedPage] {
        if let p { return p }
        var out: [SavedPage] = []
        if let data = try? Data(contentsOf: indexURL) {
            if let list = try? JoinerWire.decoder.decode([SavedPage].self, from: data) {
                out = list
            } else {
                // Kept aside rather than written over by the next save.
                try? FileManager.default.moveItem(at: indexURL, to: folder.appending(path: "index-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            }
        }
        p = out
        return out
    }

    private func write(_ list: [SavedPage]) throws {
        try JoinerWire.encoder.encode(list).write(to: indexURL, options: .atomic)
    }
}

extension Daemon {
    private static let pagesQueue = DispatchQueue(label: "joinerd.pages", qos: .utility)

    static func pagesFolder(stateURL: URL) -> URL {
        stateURL.deletingLastPathComponent().appending(path: "pages", directoryHint: .isDirectory)
    }

    func handleListPages(_ c: Connection, _ rid: String) {
        let library = pageLibrary
        Self.pagesQueue.async { [self] in
            let json = Self.json(library.list())
            queue.async { self.reply(c, rid, true, payload: json) }
        }
    }

    func handleReadPage(_ c: Connection, _ rid: String, id: String) {
        let library = pageLibrary
        Self.pagesQueue.async { [self] in
            let json = library.content(id)
            queue.async {
                if let json { self.reply(c, rid, true, payload: json) } else { self.reply(c, rid, false, "That page was deleted.") }
            }
        }
    }

    func handleRemovePage(_ c: Connection, _ rid: String, id: String) {
        let library = pageLibrary
        Self.pagesQueue.async { [self] in
            let removed = Result { try library.remove(id) }
            queue.async {
                switch removed {
                case .success: self.reply(c, rid, true)   // already gone is what was asked for
                case .failure(let e): self.reply(c, rid, false, "Couldn't delete the page: \(e.localizedDescription)")
                }
            }
        }
    }

    /// `page_save`: the same file access as a phone's preview (the session's folders, temporary folders and
    /// what its tools wrote).
    func savePage(_ c: Connection, _ rid: String, _ sid: SessionID?, path raw: String) {
        func fail(_ text: String) { send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent(text))) }
        guard let sid, let s = sessions[sid] else { fail("page_save needs a running session."); return }
        guard !raw.isEmpty else { fail("page_save needs the path of the HTML or Markdown file."); return }
        let library = pageLibrary, base = s.worktree?.path ?? s.cwd, roots = previewRoots(for: s)
        let projectID = s.projectID, projectName = projects[s.projectID]?.name, agent = s.title
        Self.pagesQueue.async { [self] in
            let result = Self.savedPage(raw, base: base, roots: roots, library: library,
                                        projectID: projectID, projectName: projectName, agentTitle: agent)
            queue.async {
                guard !c.closed else { return }
                switch result {
                case .success(let text): self.send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.textContent(text)))
                case .failure(let e): self.send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent(e.message)))
                }
            }
        }
    }

    /// Reads, inlines and saves one page. The text is the tool's answer. Runs off the daemon queue.
    static func savedPage(_ raw: String, base: String, roots: [String], library: PageLibrary,
                          projectID: ProjectID?, projectName: String?, agentTitle: String?) -> Result<String, PreviewError> {
        var preview: FilePreview
        switch buildPreview(raw, base: base, roots: roots) {
        case .success(let p): preview = p
        case .failure(let e): return .failure(PreviewError(message: e.message.replacingOccurrences(of: "can't be previewed from here",
            with: "can't be saved: it must be in your project or a temporary folder, and not look like a secret")))
        }
        guard preview.kind == .html || preview.kind == .markdown, let text = preview.text else {
            return .failure(PreviewError(message: "page_save takes an HTML, SVG or Markdown file."))
        }
        guard preview.truncated != true else {
            return .failure(PreviewError(message: "That file is over \(previewTextCap >> 20) MB of text. Move embedded data into picture files next to it, or split it."))
        }
        if preview.mediaType == "text/html" { preview.text = withViewport(text) }
        let name = URL(fileURLWithPath: preview.path).lastPathComponent
        let shown = String((pageTitle(text, kind: preview.kind) ?? name).prefix(120))
        do {
            let saved = try library.save(preview, title: shown, projectID: projectID, projectName: projectName, agentTitle: agentTitle)
            var out = "\(saved.replaced ? "Updated" : "Saved") \"\(shown)\" in Pages. The owner can open it on their phone at any time. "
                + "Put the file's path (\(preview.path)) in your reply so a button for it shows there too. Call page_save again after you change the file."
            if preview.mediaType == "text/html" {
                let missing = missingAssets(preview.text ?? "")
                if !missing.isEmpty {
                    out += "\nThese local files are not in the saved copy, so they won't show on the phone: \(missing.joined(separator: ", ")). "
                        + "Put them next to the page with relative paths (pictures in <img src>, styles in <link>, scripts in <script src>) or inline them, then save again."
                }
            }
            return .success(out)
        } catch {
            return .failure(PreviewError(message: "Couldn't save the page: \(error.localizedDescription)"))
        }
    }

    /// The page's own title: `<title>`, or the first Markdown heading.
    static func pageTitle(_ text: String, kind: FilePreview.Kind) -> String? {
        let head = String(text.prefix(40_000))
        let found: String?
        if kind == .markdown {
            found = head.split(whereSeparator: \.isNewline).first { $0.hasPrefix("#") }.map { String($0.drop { $0 == "#" }) }
        } else {
            found = head.firstMatch(of: /<title\b[^>]*>([^<]*)<\/title>/.ignoresCase()).map { String($0.output.1) }
        }
        var t = (found ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: entity, with: char)
        }
        return t.isEmpty ? nil : t
    }

    /// A page with no viewport tag lays out 980 px wide on a phone, in tiny type.
    static func withViewport(_ html: String) -> String {
        guard html.firstMatch(of: /<meta\b[^>]*\bname=["']?viewport/.ignoresCase()) == nil else { return html }
        let tag = #"<meta name="viewport" content="width=device-width, initial-scale=1">"#
        var out = html
        if let m = html.firstMatch(of: /<head(?:\s[^>]*)?>/.ignoresCase()) ?? html.firstMatch(of: /<html(?:\s[^>]*)?>/.ignoresCase())
            ?? html.firstMatch(of: /<!doctype[^>]*>/.ignoresCase()) {
            out.insert(contentsOf: tag, at: m.range.upperBound)
        } else { out = tag + html }
        return out
    }

    /// Local pictures, styles, scripts, fonts and media a saved page still points at (at most eight).
    static func missingAssets(_ html: String) -> [String] {
        var out: [String] = []
        func note(_ s: Substring) {
            let ref = s.trimmingCharacters(in: .whitespaces)
            let lower = ref.lowercased()
            guard out.count < 8, !out.contains(ref), !lower.hasPrefix("//"),
                  lower.hasPrefix("file:") || !lower.contains(":") else { return }
            out.append(ref)
        }
        let attribute = /\b(?:src|href|poster)=["']([^"'<>]{1,300}?\.(?:png|jpe?g|gif|webp|svg|avif|css|m?js|mp4|webm|mov|mp3|woff2?|ttf))(?:[?#][^"']*)?["']/.ignoresCase()
        for m in html.matches(of: attribute) { note(m.output.1) }
        let css = /url\(\s*["']?([^"')<>]{1,300}?\.(?:png|jpe?g|gif|webp|svg|avif|woff2?|ttf))(?:[?#][^"')]*)?["']?\s*\)/.ignoresCase()
        for m in html.matches(of: css) { note(m.output.1) }
        return out
    }
}
