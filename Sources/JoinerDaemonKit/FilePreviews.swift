import Foundation
import Darwin
import JoinerProtocol

// Files agents write (a review page, a report, a chart) shown on the phone, which can't open a path on
// the Mac. Only files under the session's own folders (its cwd, worktree and project) or the agents'
// temporary folders, never anything that looks like a secret, and a size cap per kind. Reading and
// encoding run on a utility queue; only the reply goes back to the daemon queue.

/// The attachments folder relative to home (`AttachmentFolder.url`), the one part of JoinerCode's
/// Application Support folder a preview may read.
enum ReadableAttachmentsFolder {
    static let path = "Library/Application Support/JoinerCode/attachments"
}

extension Daemon {
    static let previewTextCap = 2 << 20
    static let previewDataCap = 12 << 20
    private static let previewQueue = DispatchQueue(label: "joinerd.previews", qos: .utility)

    func handleReadFile(_ c: Connection, _ rid: String, _ sid: SessionID, path raw: String) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        let base = s.worktree?.path ?? s.cwd
        let roots = previewRoots(for: s)
        let library = pageLibrary, projectID = s.projectID
        Self.previewQueue.async { [self] in
            let result = Self.buildPreview(raw, base: base, roots: roots)
            // The file is gone (a cleared temporary folder, a removed worktree) but the agent saved it as a page.
            let saved: String? = if case .failure = result {
                library.content(savedFrom: Self.previewURL(raw, base: base).path, projectID: projectID)
            } else { nil }
            queue.async {
                switch result {
                case .success(let out): self.reply(c, rid, true, payload: Self.json(out))
                case .failure(let e):
                    if let saved { self.reply(c, rid, true, payload: saved) } else { self.reply(c, rid, false, e.message) }
                }
            }
        }
    }

    /// Where a session's files may be read from: its folders, the attachments folder (so a phone can open a
    /// file it, or the Mac, attached), and each file the agent's own tools wrote, wherever it is (a report
    /// saved to the Desktop).
    func previewRoots(for s: Session) -> [String] {
        Self.previewRoots([s.cwd, s.worktree?.path, projects[s.projectID]?.rootPath, AttachmentFolder.url.path])
            + writtenFiles(s.id).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            + (linkHub[s.id]?.grants.roots ?? [])
    }

    /// The file a path names: `~`, `file://` and paths relative to `base` resolved, symlinks too.
    static func previewURL(_ raw: String, base: String) -> URL {
        var path = (raw as NSString).expandingTildeInPath
        if path.hasPrefix("file://") { path = URL(string: path)?.path ?? path }
        if !path.hasPrefix("/") { path = (base as NSString).appendingPathComponent(path) }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    struct PreviewError: Error { var message: String }

    /// Reads and encodes one preview. Runs off the daemon queue.
    /// `maxPixels` scales down the pictures put into a page.
    static func buildPreview(_ raw: String, base: String, roots: [String], maxPixels: Int? = nil) -> Result<FilePreview, PreviewError> {
        let url = previewURL(raw, base: base)
        guard previewAllowed(url, roots: roots) else { return .failure(PreviewError(message: "That file can't be previewed from here.")) }
        // No known extension: text when the start reads as UTF-8 with no NUL bytes, else the bytes as a file.
        guard let (kind, media) = FilePreview.kind(forExtension: url.pathExtension) ?? sniffKind(url, roots: roots) else {
            return .failure(PreviewError(message: "Couldn't read \(url.lastPathComponent)."))
        }
        let cap = kind == .image || kind == .pdf || kind == .file ? previewDataCap : previewTextCap
        guard let file = readConfined(url, roots: roots, cap: cap) else {
            return .failure(PreviewError(message: "Couldn't read \(url.lastPathComponent)."))
        }
        let data = file.data
        var out = FilePreview(path: url.path, kind: kind, mediaType: media)
        switch kind {
        case .image, .pdf, .file:
            guard file.total <= previewDataCap else { return .failure(PreviewError(message: "\(url.lastPathComponent) is too big to preview.")) }
            out.data = data.base64EncodedString()
        case .html, .markdown, .text:
            var text = String(decoding: data, as: UTF8.self)
            if file.total > previewTextCap { out.truncated = true }
            if kind == .html, media == "text/html" {
                text = inlineLocalAssets(text, folder: url.deletingLastPathComponent(), roots: roots)
                text = inlineLocalImages(text, folder: url.deletingLastPathComponent(), roots: roots, maxPixels: maxPixels)
            }
            out.text = text
        }
        return .success(out)
    }

    /// The kind of a file whose extension says nothing, from its first 8 KB.
    static func sniffKind(_ url: URL, roots: [String]) -> (FilePreview.Kind, String)? {
        guard let head = readConfined(url, roots: roots, cap: 8192)?.data else { return nil }
        if !head.contains(0), String(data: head, encoding: .utf8) != nil || head.count == 8192 && String(decoding: head, as: UTF8.self).unicodeScalars.filter({ $0 == "\u{FFFD}" }).count < 4 {
            return (.text, "text/plain")
        }
        return (.file, "application/octet-stream")
    }

    /// The agents' temporary folders: /tmp and this user's own temporary folder (not all of
    /// /var/folders, which also holds caches). resolvingSymlinksInPath writes /private/tmp as /tmp and
    /// /private/var as /var, so both spellings are listed.
    static let previewTempRoots: [String] = {
        let own = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        let user = own.hasPrefix("/var/folders/") && own != "/var/folders" ? [own, "/private" + own] : []
        return ["/private/tmp", "/tmp"] + user
    }()

    /// Reads at most `cap` bytes, from `offset`, of the regular file at `url`. The check is made again on the path of
    /// the descriptor actually opened, so a link swapped in after `previewAllowed` can't redirect the
    /// read; FIFOs and devices are refused (a FIFO would block the queue, a device never ends).
    /// `total` is the file's size.
    static func readConfined(_ url: URL, roots: [String], cap: Int, from offset: Int = 0) -> (data: Data, total: Int)? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) != -1,
              var real = buf.withUnsafeBufferPointer({ $0.baseAddress.map { String(cString: $0) } }) else { return nil }
        // F_GETPATH gives the true case and /private/tmp, /private/var; the roots use /tmp and /var.
        for alias in ["/private/tmp/", "/private/var/"] where real.hasPrefix(alias) { real.removeFirst("/private".count) }
        guard previewAllowed(URL(fileURLWithPath: real), roots: roots) else { return nil }
        let total = Int(st.st_size)
        let want = max(0, min(total - max(0, offset), cap))
        var data = Data(count: want)
        var got = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while got < want {
                let n = Darwin.pread(fd, base + got, want - got, off_t(max(0, offset) + got))
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { break }
                got += n
            }
            return true
        }
        guard ok else { return nil }
        data.count = got
        return (data, total)
    }

    /// A session's folders (resolved, missing ones skipped) plus the temporary folders.
    static func previewRoots(_ folders: [String?]) -> [String] {
        let own = folders.compactMap { $0 }.filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path }
        return own + previewTempRoots
    }

    /// Inside one of `roots` (resolved paths), and nothing that holds keys, logins or JoinerCode's own
    /// state. `url` must already have its symlinks resolved.
    static func previewAllowed(_ url: URL, roots: [String]) -> Bool {
        let p = url.path
        func inside(_ root: String) -> Bool { root != "/" && (p == root || p.hasPrefix(root.hasSuffix("/") ? root : root + "/")) }
        guard roots.contains(where: inside) else { return false }
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        let deniedFolders = [home + "/Library/Application Support/JoinerCode", home + "/.config"]
        // JoinerCode's own state stays private, apart from the attachments folder (pasted and sent files).
        if deniedFolders.contains(where: inside), !inside(home + "/" + ReadableAttachmentsFolder.path) { return false }
        let banned: Set<String> = [".ssh", ".aws", ".gnupg", ".kube", ".docker", "Keychains", ".netrc", ".git-credentials"]
        let parts = url.pathComponents
        if parts.contains(where: banned.contains) { return false }
        let name = url.lastPathComponent.lowercased()
        let secretish = ["credential", "secret", "token", "password", "auth.json", ".env", "id_rsa", "id_ed25519", ".pem", ".p8", ".key"]
        return !secretish.contains { name.contains($0) }
    }

    /// `<link rel="stylesheet" href="style.css">` and `<script src="app.js"></script>` next to the page
    /// become inline `<style>` and `<script>`, so it looks and works the same on a device that can't
    /// reach the Mac's files. Links to the web stay as they are. Same confinement and budget as pictures.
    static func inlineLocalAssets(_ html: String, folder: URL, roots: [String]) -> String {
        var out = html
        var budget = previewTextCap
        func read(_ rel: String) -> String? {
            guard !rel.contains(":"), !rel.hasPrefix("//") else { return nil }
            let file = folder.appendingPathComponent(rel).standardizedFileURL.resolvingSymlinksInPath()
            guard budget > 0, previewAllowed(file, roots: roots),
                  let r = readConfined(file, roots: roots, cap: budget), r.total < budget else { return nil }
            budget -= r.data.count
            return String(decoding: r.data, as: UTF8.self)
        }
        let css = /<link\b[^>]*?\brel=["']?stylesheet["']?[^>]*?\bhref=(["'])([^"']+?\.css)\1[^>]*>|<link\b[^>]*?\bhref=(["'])([^"']+?\.css)\3[^>]*?\brel=["']?stylesheet["']?[^>]*>/
            .ignoresCase()
        for m in out.matches(of: css).reversed() {
            guard let rel = m.output.2 ?? m.output.4, var body = read(String(rel)) else { continue }
            // Its pictures are named from where it sits; the page's own folder is what counts once it's inline.
            let sub = (String(rel) as NSString).deletingLastPathComponent
            if !sub.isEmpty {
                body.replace(/url\(\s*(["']?)([^"':()\/#][^"':()]*)\1\s*\)/) { "url(\($0.output.1)\(sub)/\($0.output.2)\($0.output.1))" }
            }
            out.replaceSubrange(m.range, with: "<style>\n" + body.replacingOccurrences(of: "</style", with: "<\\/style") + "\n</style>")
        }
        let js = /<script\b([^>]*?)\bsrc=(["'])([^"']+?\.m?js)\2([^>]*)>\s*<\/script>/.ignoresCase()
        for m in out.matches(of: js).reversed() {
            guard let body = read(String(m.output.3)) else { continue }
            let attrs = (String(m.output.1) + String(m.output.4)).trimmingCharacters(in: .whitespaces)
            out.replaceSubrange(m.range, with: "<script" + (attrs.isEmpty ? "" : " " + attrs) + ">\n"
                                + body.replacingOccurrences(of: "</script", with: "<\\/script") + "\n</script>")
        }
        return out
    }

    /// The file a page's address points at: relative to `folder`, absolute, or `file://`. Symlinks are
    /// resolved here, so a link can't pull in a file from elsewhere. Nil for the web and other schemes.
    static func localFile(_ ref: String, folder: URL) -> URL? {
        if ref.lowercased().hasPrefix("file:") {
            guard let u = URL(string: ref), u.isFileURL else { return nil }
            return u.standardizedFileURL.resolvingSymlinksInPath()
        }
        guard !ref.contains(":"), !ref.hasPrefix("//"), !ref.isEmpty else { return nil }
        func url(_ p: String) -> URL {
            (p.hasPrefix("/") ? URL(fileURLWithPath: p) : folder.appendingPathComponent(p)).standardizedFileURL.resolvingSymlinksInPath()
        }
        let plain = url(ref)
        if !FileManager.default.fileExists(atPath: plain.path), let decoded = ref.removingPercentEncoding, decoded != ref { return url(decoded) }
        return plain
    }

    /// A picture file as a data URI, scaled down to `maxPixels` when set. Nil when it may not be read, isn't
    /// a picture, or doesn't fit `budget`, which it's taken from.
    static func pictureURI(_ file: URL, roots: [String], maxPixels: Int?, budget: inout Int) -> String? {
        guard budget > 0, previewAllowed(file, roots: roots), let (_, media) = FilePreview.kind(forExtension: file.pathExtension),
              media.hasPrefix("image/") else { return nil }
        if let maxPixels, let small = ScaledPictures.shared.scaled(file, roots: roots, maxPixels: maxPixels) {
            guard small.data.count < budget else { return nil }
            budget -= small.data.count
            return "data:\(small.mediaType);base64,\(small.data.base64EncodedString())"
        }
        guard let read = readConfined(file, roots: roots, cap: budget), read.total < budget else { return nil }
        budget -= read.data.count
        return "data:\(media);base64,\(read.data.base64EncodedString())"
    }

    /// `<img src="cards/x.png">`, `poster=` and CSS `url(bg.png)` become data URIs, so the page shows its
    /// pictures on a device that can't reach the Mac's files. Stops inlining past the data cap.
    static func inlineLocalImages(_ html: String, folder: URL, roots: [String], maxPixels: Int? = nil) -> String {
        var budget = previewDataCap
        let tags = /\b(?:src|poster)=(["'])((?:file:)?[^"':<>]+?\.(?:png|jpe?g|gif|webp|svg|heic))\1/.ignoresCase()
        let styles = /url\(\s*(["']?)((?:file:)?[^"':()<>]+?\.(?:png|jpe?g|gif|webp|svg|heic))\1\s*\)/.ignoresCase()
        let found = html.matches(of: tags).map { ($0.output.2.startIndex..<$0.output.2.endIndex, String($0.output.2)) }
            + html.matches(of: styles).map { ($0.output.2.startIndex..<$0.output.2.endIndex, String($0.output.2)) }
        // Put together front to back: replacing in place would move the whole page once per picture.
        var out = "", at = html.startIndex
        for (range, ref) in found.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) where range.lowerBound >= at {
            guard let file = localFile(ref.replacingOccurrences(of: "&amp;", with: "&"), folder: folder),
                  let uri = pictureURI(file, roots: roots, maxPixels: maxPixels, budget: &budget) else { continue }
            out += html[at..<range.lowerBound]
            out += uri
            at = range.upperBound
        }
        return out + html[at...]
    }
}
