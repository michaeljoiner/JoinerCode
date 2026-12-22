import Foundation
import ImageIO
import Synchronization
import JoinerProtocol

// The Showcase: the pages, plans and screenshots an agent made for the owner (`page_save`), kept as
// self-contained copies so any device can open them any time. `readFile` only works while the session and the file exist; these outlive
// both. One folder next to the daemon's state: `index.json` and one `<id>.json` per page, which is the
// `FilePreview` reply as it goes out, so opening a page is one file read. Earlier versions sit beside it as
// `<id>.v<n>.json`.

/// The saved pages on disk. Every call reads or writes files: use it off the daemon queue.
final class PageLibrary: Sendable {
    static let maxPages = 300
    static let maxVersions = 10
    static let maxTotalBytes = 500 << 20

    let folder: URL
    /// The index, loaded on first use. The lock also covers the files, so an index never names a page
    /// another call is removing.
    private let pages = Mutex<[SavedPage]?>(nil)

    init(folder: URL) { self.folder = folder }

    private var indexURL: URL { folder.appending(path: "index.json") }
    private func contentURL(_ id: String) -> URL { folder.appending(path: id + ".json") }
    private func contentURL(_ id: String, version: Int) -> URL { folder.appending(path: "\(id).v\(version).json") }

    /// Newest first.
    func list() -> [SavedPage] {
        pages.withLock { p in load(&p).sorted { $0.updatedAt > $1.updatedAt } }
    }

    /// The `FilePreview` JSON of a page, or of an earlier version of it.
    func content(_ id: String, version: Int? = nil) -> String? {
        pages.withLock { p in
            guard let page = load(&p).first(where: { $0.id == id }) else { return nil }
            let url: URL
            if let version, version != page.version ?? 1 {
                guard page.versions?.contains(where: { $0.number == version }) == true else { return nil }
                url = contentURL(id, version: version)
            } else { url = contentURL(id) }
            return (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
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

    struct Saved {
        var page: SavedPage
        var replaced: Bool
        /// The content is what it was, so it's the same version.
        var unchanged = false
        /// Pages that went to make room.
        var dropped: [String] = []
    }

    /// Saves a page: the one with `id`, else the one saved from the same file in the same project, else a
    /// new one. What it replaces stays as an earlier version, up to `maxVersions` in all. Once the pages
    /// take more than `maxTotalBytes`, the oldest earlier versions go, then the oldest pages.
    func save(_ preview: FilePreview, id: String? = nil, title: String, type: String? = nil, summary: String? = nil, projectID: ProjectID?,
              projectName: String?, agentTitle: String?, sessionID: SessionID? = nil, now: Date = .now) throws -> Saved {
        try pages.withLock { p in
            var all = load(&p)
            let data = try JoinerWire.encoder.encode(preview)
            let old = all.first { id != nil ? $0.id == id : $0.path == preview.path && $0.projectID == projectID }
            var page = SavedPage(id: old?.id ?? UUID().uuidString.lowercased(), title: title, path: preview.path, kind: preview.kind,
                                 size: data.count, createdAt: old?.createdAt ?? now, updatedAt: now,
                                 projectID: projectID, projectName: projectName, agentTitle: agentTitle,
                                 type: type ?? old?.type, summary: summary ?? old?.summary, version: 1, sessionID: sessionID)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var unchanged = false
            var retired: [URL] = []
            if let old {
                let number = old.version ?? 1
                let before = try? Data(contentsOf: contentURL(old.id))
                unchanged = before.flatMap { try? JoinerWire.decoder.decode(FilePreview.self, from: $0) }.map {
                    $0.text == preview.text && $0.data == preview.data && $0.kind == preview.kind
                } ?? false
                page.version = number
                page.versions = old.versions
                if !unchanged {
                    page.version = number + 1
                    var kept = old.versions ?? [.init(number: number, at: old.updatedAt, size: old.size)]
                    if let before { try before.write(to: contentURL(old.id, version: number), options: .atomic) } else { kept.removeAll { $0.number == number } }
                    kept.insert(.init(number: number + 1, at: now, size: data.count), at: 0)
                    retired = kept.dropFirst(Self.maxVersions).map { contentURL(old.id, version: $0.number) }
                    page.versions = kept.count > 1 ? Array(kept.prefix(Self.maxVersions)) : nil
                }
            }
            try data.write(to: contentURL(page.id), options: .atomic)
            all.removeAll { $0.id == page.id }
            all.append(page)
            all.sort { $0.updatedAt > $1.updatedAt }

            func bytes(_ x: SavedPage) -> Int { x.size + (x.versions ?? []).dropFirst().reduce(0) { $0 + $1.size } }
            var total = all.reduce(0) { $0 + bytes($1) }
            while total > Self.maxTotalBytes {
                let oldest = all.indices.compactMap { i in (all[i].versions?.dropFirst().last).map { (i, $0) } }.min { $0.1.at < $1.1.at }
                guard let (i, v) = oldest else { break }
                total -= v.size
                all[i].versions?.removeLast()
                if all[i].versions?.count == 1 { all[i].versions = nil }
                retired.append(contentURL(all[i].id, version: v.number))
            }
            var gone: [SavedPage] = []
            while all.count > 1, all.count > Self.maxPages || total > Self.maxTotalBytes {
                let x = all.removeLast()
                total -= bytes(x)
                gone.append(x)
            }
            // The index first: a page it no longer names is only a stray file.
            try write(all)
            p = all
            for url in retired + gone.flatMap(files) { try? FileManager.default.removeItem(at: url) }
            return Saved(page: all.first { $0.id == page.id } ?? page, replaced: old != nil, unchanged: unchanged, dropped: gone.map(\.id))
        }
    }

    private func files(_ page: SavedPage) -> [URL] {
        [contentURL(page.id)] + (page.versions ?? []).dropFirst().map { contentURL(page.id, version: $0.number) }
    }

    func remove(_ id: String) throws -> Bool {
        try pages.withLock { p in
            let all = load(&p)
            guard let page = all.first(where: { $0.id == id }) else { return false }
            let kept = all.filter { $0.id != id }
            try write(kept)
            p = kept
            for url in files(page) { try? FileManager.default.removeItem(at: url) }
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

    func handleReadPage(_ c: Connection, _ rid: String, id: String, version: Int?) {
        let library = pageLibrary
        Self.pagesQueue.async { [self] in
            let json = library.content(id, version: version).map(Self.upToDate)
            queue.async {
                if let json { self.reply(c, rid, true, payload: json) } else {
                    self.reply(c, rid, false, version == nil ? "That page was deleted." : "That version is no longer kept.")
                }
            }
        }
    }

    /// Pages saved before the shared look: Markdown is rendered in it, and HTML gets the standard layer
    /// (`PageTemplate.standardized`), so every page fits a phone however old it is.
    static func upToDate(_ json: String) -> String {
        let markdown = json.prefix(200_000).contains(#""kind":"markdown""#) || json.suffix(200_000).contains(#""kind":"markdown""#)
        guard markdown || !json.contains(PageTemplate.marker),
              var p = try? JoinerWire.decoder.decode(FilePreview.self, from: Data(json.utf8)), let text = p.text else { return json }
        if p.kind == .markdown {
            let file = URL(fileURLWithPath: p.path)
            // No folders to read from: the page shows what was saved.
            fromMarkdown(&p, text, title: pageTitle(text, kind: .markdown) ?? file.lastPathComponent, folder: file, roots: [])
            p.text = PageTemplate.withPolicy(PageTemplate.standardized(withViewport(p.text ?? "")))
        } else if p.mediaType == "text/html" {
            p.text = PageTemplate.standardized(withViewport(text))
        } else {
            return json
        }
        return Self.json(p) ?? json
    }

    /// Read once at start, so a snapshot can say when something was last saved.
    func loadLatestPage() {
        let library = pageLibrary
        Self.pagesQueue.async { [self] in
            guard let at = library.list().first?.updatedAt else { return }
            queue.async { self.latestPageAt = max(self.latestPageAt ?? .distantPast, at) }
        }
    }

    func handleRemovePage(_ c: Connection, _ rid: String, id: String) {
        let library = pageLibrary
        Self.pagesQueue.async { [self] in
            let removed = Result { try library.remove(id) }
            queue.async {
                switch removed {
                case .success(let was):
                    self.reply(c, rid, true)   // already gone is what was asked for
                    if was { self.broadcast(.pageRemoved(id: id)) }
                case .failure(let e): self.reply(c, rid, false, "Couldn't delete the page: \(e.localizedDescription)")
                }
            }
        }
    }

    /// What `page_save` was given.
    struct PageRequest: Sendable {
        enum Source: Sendable { case file(String), text(String, html: Bool), pictures([(path: String, caption: String?)]) }
        var source: Source
        var id: String?
        var title: String?
        var type: String?
        var summary: String?

        init(_ a: [String: Any]) throws(PreviewError) {
            func text(_ key: String) -> String? {
                (a[key] as? String).flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
            }
            let shots = ((a["images"] as? [Any]) ?? []).compactMap { x -> (path: String, caption: String?)? in
                if let p = x as? String {
                    guard let bar = p.range(of: " | ") else { return (p, nil) }
                    return (String(p[..<bar.lowerBound]), String(p[bar.upperBound...]))
                }
                guard let o = x as? [String: Any], let p = o["path"] as? String else { return nil }
                return (p, o["caption"] as? String)
            }
            if let path = text("path") { source = .file(path) }
            else if let body = text("content") {
                // A whole page says so at its start. Anything else is Markdown, which takes HTML blocks too.
                let page = body.prefix(2_000).prefixMatch(of: /\s*(?:<!--.*?-->\s*)*<(?:!doctype|html|head|body|style)\b/.ignoresCase().dotMatchesNewlines()) != nil
                source = .text(body, html: page || (a["format"] as? String)?.lowercased() == "html")
            }
            else if !shots.isEmpty { source = .pictures(shots) }
            else { throw PreviewError(message: "page_save needs one of: path (an HTML, SVG or Markdown file), content (Markdown or a whole HTML page) or images (picture files).") }
            id = text("id")
            title = text("title")
            summary = text("summary").map { String($0.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200)) }
            type = text("type")?.lowercased()
            if let type, !SavedPage.types.contains(type) {
                throw PreviewError(message: "type is one of: \(SavedPage.types.joined(separator: ", ")).")
            }
            if type == nil, case .pictures = source { type = "screenshots" }
            if title == nil, case .pictures = source { throw PreviewError(message: "Give a set of pictures a title.") }
        }
    }

    /// Who is saving, and where.
    struct PageOwner: Sendable {
        var projectID: ProjectID?
        var projectName: String?
        var agentTitle: String?
        var sessionID: SessionID?
    }

    /// `page_save`: the same file access as a phone's preview (the session's folders, temporary folders and
    /// what its tools wrote).
    func savePage(_ c: Connection, _ rid: String, _ sid: SessionID?, _ args: [String: Any]) {
        func fail(_ text: String) { send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent(text))) }
        guard let sid, let s = sessions[sid] else { fail("page_save needs a running session."); return }
        let request: PageRequest
        do { request = try PageRequest(args) } catch { fail(error.message); return }
        let library = pageLibrary, base = s.worktree?.path ?? s.cwd, roots = previewRoots(for: s)
        let owner = PageOwner(projectID: s.projectID, projectName: projects[s.projectID]?.name, agentTitle: s.title, sessionID: sid)
        Self.pagesQueue.async { [self] in
            let result = Self.savedPage(request, base: base, roots: roots, library: library, owner: owner)
            queue.async {
                if case .success(let done) = result {
                    self.latestPageAt = max(self.latestPageAt ?? .distantPast, done.saved.page.updatedAt)
                    self.broadcast(.pageUpserted(done.saved.page))
                    for id in done.saved.dropped { self.broadcast(.pageRemoved(id: id)) }
                }
                guard !c.closed else { return }
                switch result {
                case .success(let done): self.send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.textContent(done.text)))
                case .failure(let e): self.send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent(e.message)))
                }
            }
        }
    }

    /// Saves pictures a tool made (`proof_sheet`) as a page of the session's project, as `page_save` with
    /// images does; the same title again is a new version of that page. The text is for the agent.
    public func savePictures(title: String, summary: String?, pictures: [(path: String, caption: String)], for sid: SessionID) async -> (ok: Bool, text: String) {
        await withCheckedContinuation { k in
            queue.async { [self] in
                guard let s = sessions[sid] else { k.resume(returning: (false, "The session has ended.")); return }
                var args: [String: Any] = ["title": title, "images": pictures.map { ["path": $0.path, "caption": $0.caption] }]
                if let summary { args["summary"] = summary }
                let request: PageRequest
                do throws(PreviewError) { request = try PageRequest(args) } catch { k.resume(returning: (false, error.message)); return }
                let library = pageLibrary, base = s.worktree?.path ?? s.cwd, roots = previewRoots(for: s)
                let owner = PageOwner(projectID: s.projectID, projectName: projects[s.projectID]?.name, agentTitle: s.title, sessionID: sid)
                Self.pagesQueue.async { [self] in
                    let result = Self.savedPage(request, base: base, roots: roots, library: library, owner: owner)
                    queue.async {
                        switch result {
                        case .success(let done):
                            self.latestPageAt = max(self.latestPageAt ?? .distantPast, done.saved.page.updatedAt)
                            self.broadcast(.pageUpserted(done.saved.page))
                            for id in done.saved.dropped { self.broadcast(.pageRemoved(id: id)) }
                            let page = done.saved.page
                            k.resume(returning: (true, "In the owner's \(SavedPage.collection), version \(page.version ?? 1). Put this link in your reply: [\(page.title)](\(page.link))"))
                        case .failure(let e): k.resume(returning: (false, e.message))
                        }
                    }
                }
            }
        }
    }

    /// `ask_user` with a page to look at first.
    func askAboutPage(_ c: Connection, _ rid: String, _ sid: SessionID?, _ args: String, pageID: String) {
        let library = pageLibrary, project = sid.flatMap { sessions[$0]?.projectID }
        Self.pagesQueue.async { [self] in
            let page = library.list().first { $0.id == pageID && $0.projectID == project }
            queue.async {
                guard !c.closed else { return }
                guard let page else {
                    self.send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent("No page \(pageID) in this project. page_save gives the id; page_list lists them.")))
                    return
                }
                self.askUser(c, rid, sid, args, page: page)
            }
        }
    }

    /// `page_list` and `page_read`: the project's own pages, for an agent picking up earlier work.
    func readPages(_ c: Connection, _ rid: String, _ sid: SessionID?, _ name: String, _ a: [String: Any]) {
        guard let sid, let s = sessions[sid] else {
            send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent("\(name) needs a running session."))); return
        }
        let library = pageLibrary, project = s.projectID
        let id = a["id"] as? String, version = a["version"] as? Int
        Self.pagesQueue.async { [self] in
            let mine = library.list().filter { $0.projectID == project }
            let answer: (ok: Bool, text: String)
            if name == "page_list" {
                answer = (true, mine.isEmpty ? "No saved pages in this project." : mine.prefix(50).map(Self.line).joined(separator: "\n")
                    + (mine.count > 50 ? "\n\(mine.count - 50) older ones not shown." : ""))
            } else if let page = mine.first(where: { $0.id == id }),
                      let json = library.content(page.id, version: version),
                      let p = try? JoinerWire.decoder.decode(FilePreview.self, from: Data(json.utf8)) {
                let body = p.source ?? Self.withoutEmbedded(p.text ?? "")
                answer = (true, Self.line(page) + "\n\n" + String(body.prefix(Self.pageReadCap))
                    + (body.count > Self.pageReadCap ? "\n[cut here: \(body.count) characters in all]" : ""))
            } else {
                answer = (false, "No such page or version in this project. page_list lists them.")
            }
            queue.async {
                guard !c.closed else { return }
                self.send(c, .toolResult(requestID: rid, ok: answer.ok, contentJSON: Self.textContent(answer.text)))
            }
        }
    }

    static let pageReadCap = 60_000

    private static func line(_ p: SavedPage) -> String {
        "\(p.id)  \(p.title)  [\(p.type ?? "page"), version \(p.version ?? 1)"
            + ((p.versions?.count ?? 1) > 1 ? ", kept: \((p.versions ?? []).map { String($0.number) }.joined(separator: " "))" : "")
            + ", \(p.updatedAt.formatted(.iso8601)), from \(p.path)]" + (p.summary.map { "  \($0)" } ?? "")
    }

    /// Pictures in saved pages are scaled to this, sharp at full width on a phone and large on a Mac.
    static let pagePictureSide = 2_000

    /// Reads, styles, inlines and saves one page. The text is the tool's answer. Runs off the daemon queue.
    static func savedPage(_ r: PageRequest, base: String, roots: [String], library: PageLibrary,
                          owner: PageOwner) -> Result<(saved: PageLibrary.Saved, text: String), PreviewError> {
        if let id = r.id, !library.list().contains(where: { $0.id == id && $0.projectID == owner.projectID }) {
            return .failure(PreviewError(message: "No page \(id) in this project. page_list lists them; leave id out to save a new one."))
        }
        var preview: FilePreview
        var missing: [String] = []
        var title = r.title
        switch r.source {
        case .file(let raw):
            switch buildPreview(raw, base: base, roots: roots, maxPixels: pagePictureSide) {
            case .success(let p): preview = p
            case .failure(let e): return .failure(PreviewError(message: e.message.replacingOccurrences(of: "can't be previewed from here",
                with: "can't be saved: it must be in your project or a temporary folder, and not look like a secret")))
            }
            guard preview.kind == .html || preview.kind == .markdown, let text = preview.text else {
                return .failure(PreviewError(message: "page_save takes an HTML, SVG or Markdown file as path. Pictures go in images."))
            }
            guard preview.truncated != true else { return .failure(tooLong) }
            let name = URL(fileURLWithPath: preview.path).lastPathComponent
            title = title ?? pageTitle(text, kind: preview.kind) ?? name
            if preview.kind == .markdown { fromMarkdown(&preview, text, title: title ?? name, folder: URL(fileURLWithPath: preview.path).deletingLastPathComponent(), roots: roots) }
        case .text(let text, let html):
            guard text.utf8.count <= previewTextCap else { return .failure(tooLong) }
            title = title ?? pageTitle(text, kind: html ? .html : .markdown)
            guard let title else { return .failure(PreviewError(message: "Give the page a title.")) }
            let folder = URL(fileURLWithPath: base, isDirectory: true)
            preview = FilePreview(path: fileName(title) + (html ? ".html" : ".md"), kind: .html, mediaType: "text/html")
            if html {
                let whole = text.prefix(4_000).firstMatch(of: /<!doctype|<html\b/.ignoresCase()) != nil ? text
                    : "<!doctype html>\n<html lang=\"en\"><head><title>\(PageTemplate.escape(title))</title></head>\n\(text)\n</html>"
                preview.text = inlineLocalImages(inlineLocalAssets(whole, folder: folder, roots: roots), folder: folder, roots: roots, maxPixels: pagePictureSide)
            } else {
                fromMarkdown(&preview, text, title: title, folder: folder, roots: roots)
            }
        case .pictures(let list):
            let name = title ?? "Screenshots"
            var budget = previewDataCap, shots: [PageTemplate.Shot] = []
            for x in list.prefix(60) {
                let file = previewURL(x.path, base: base)
                guard let uri = pictureURI(file, roots: roots, maxPixels: 1_600, budget: &budget) else { missing.append(x.path); continue }
                shots.append(.init(source: uri, caption: x.caption ?? file.deletingPathExtension().lastPathComponent, wide: isWide(file)))
            }
            missing += list.dropFirst(60).map(\.path)
            guard !shots.isEmpty else {
                return .failure(PreviewError(message: "None of those pictures could be read. They must be picture files in your project or a temporary folder."))
            }
            preview = FilePreview(path: fileName(name) + ".html", kind: .html, mediaType: "text/html",
                                  text: PageTemplate.gallery(title: name, intro: r.summary, shots: shots))
        }

        // Everything below looks at the page without its pictures, which can be megabytes of base64.
        var lean = withoutEmbedded(preview.text ?? "")
        if let what = secret(in: lean + (preview.source ?? "")) {
            return .failure(PreviewError(message: "Not saved: the page holds what looks like \(what). Take it out (show it as a placeholder), then save again."))
        }
        var remote: [String] = []
        if preview.mediaType == "text/html" {
            var text = withViewport(preview.text ?? "")
            if case .pictures = r.source {} else if lean.firstMatch(of: /<style\b|\bstyle=|<link\b[^>]*stylesheet/.ignoresCase()) == nil {
                text = PageTemplate.insertingInHead("<style>\(PageTemplate.css)</style>", into: text)
            }
            text = PageTemplate.standardized(text)
            preview.text = PageTemplate.withPolicy(text)
            lean = withoutEmbedded(text)
            missing += missingAssets(lean)
            remote = remoteAssets(lean)
        }
        let shown = String((title ?? "Page").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120))
        do {
            let saved = try library.save(preview, id: r.id, title: shown, type: r.type, summary: r.summary, projectID: owner.projectID,
                                         projectName: owner.projectName, agentTitle: owner.agentTitle, sessionID: owner.sessionID)
            let page = saved.page
            var out = saved.unchanged ? "\"\(shown)\" hadn't changed, so it stays at version \(page.version ?? 1)."
                : "\(saved.replaced ? "Updated" : "Saved") \"\(shown)\" in the owner's \(SavedPage.collection), version \(page.version ?? 1). They can open it on their Mac and phone at any time."
            out += " id: \(page.id)\nPut this link in your reply so they can open it from there: [\(shown)](\(page.link))"
            if case .file = r.source { out += "\nCall page_save again after you change \(preview.path)." }
            else { out += "\nTo change it, call page_save again with this id." }
            if !missing.isEmpty {
                out += "\nNot in the saved copy, so they won't show: \(missing.prefix(8).joined(separator: ", ")). "
                    + "Use pictures in your project or a temporary folder, and keep styles and scripts beside the page or inline."
            }
            if !remote.isEmpty {
                out += "\nSaved pages load nothing from the web, so these won't work: \(remote.joined(separator: ", ")). Download them beside the page or inline them, then save again."
            }
            return .success((saved, out))
        } catch {
            return .failure(PreviewError(message: "Couldn't save the page: \(error.localizedDescription)"))
        }
    }

    private static let tooLong = PreviewError(message: "That page is over \(previewTextCap >> 20) MB of text. Move embedded data into picture files, or split it.")

    private static func fromMarkdown(_ p: inout FilePreview, _ text: String, title: String, folder: URL, roots: [String]) {
        p.kind = .html
        p.mediaType = "text/html"
        p.source = text
        p.text = inlineLocalImages(PageTemplate.page(title: title, body: PageMarkdown.html(text)), folder: folder, roots: roots, maxPixels: pagePictureSide)
    }

    /// A page with no file of its own is known by its title: "Launch plan" is `launch-plan`.
    static func fileName(_ title: String) -> String {
        let words = title.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.isEmpty ? "page" : String(words.joined(separator: "-").prefix(80))
    }

    private static func isWide(_ file: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int else { return false }
        return w > h
    }

    /// The page with its embedded pictures and fonts cut to `data:image/png;base64,...`.
    static func withoutEmbedded(_ html: String) -> String {
        let data = Data(html.utf8), mark = Data(";base64,".utf8)
        var out = Data(), at = data.startIndex
        while let hit = data.range(of: mark, in: at..<data.endIndex) {
            out += data[at..<hit.upperBound]
            let end = data[hit.upperBound...].firstIndex { b in
                !(b >= 48 && b <= 57 || b >= 65 && b <= 90 || b >= 97 && b <= 122 || b == 43 || b == 47 || b == 61)
            } ?? data.endIndex
            if end > hit.upperBound { out += Data("...".utf8) }
            at = end
        }
        out += data[at...]
        return String(decoding: out, as: UTF8.self)
    }

    /// What kind of key a page seems to hold. Only shapes that are keys and nothing else.
    static func secret(in text: String) -> String? {
        if text.contains(/-----BEGIN [A-Z ]*PRIVATE KEY-----\s+[A-Za-z0-9+\/=]{40}/) { return "a private key" }
        if text.contains(/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/) { return "an AWS key" }
        if text.contains(/\b(?:gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{50})/) { return "a GitHub token" }
        if text.contains(/\bsk-(?:ant|proj|svcacct)-[A-Za-z0-9_\-]{30}/) { return "an API key" }
        if text.contains(/\bxox[abprs]-[A-Za-z0-9\-]{20}/) { return "a Slack token" }
        return nil
    }

    /// Web scripts, styles and pictures the page asks for, which the policy stops (at most five).
    static func remoteAssets(_ html: String) -> [String] {
        var out: [String] = []
        for m in html.matches(of: /<(?:script|img|link|video|audio|source|iframe)\b[^>]*?\b(?:src|href)=["']?((?:https?:)?\/\/[^"'\s>]+)/.ignoresCase()) {
            let tag = m.output.0.lowercased()
            if tag.hasPrefix("<link"), !tag.contains("stylesheet"), !tag.contains(".css") { continue }
            let url = String(m.output.1)
            if out.count < 5, !out.contains(url) { out.append(url) }
        }
        return out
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
        return PageTemplate.insertingInHead(#"<meta name="viewport" content="width=device-width, initial-scale=1">"#, into: html)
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
