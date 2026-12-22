import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import JoinerProtocol

// Following an agent's links from any device (Links.swift in JoinerProtocol). A link the agent gave the
// owner, or one on its screen that its conversation also holds, opens even when the file is outside the
// agent's folders: that is what the grants below record. Files that look like secrets never open, wherever
// they are. Reading runs off the daemon queue; only replies and grants go back to it.

/// One session's links.
struct SessionLinks {
    let index = LinkIndex()
    var grants = LinkGrants()
}

/// What following links opened up, beyond `previewRoots`.
struct LinkGrants: Sendable, Equatable {
    /// Resolved paths.
    var files: Set<String> = []
    var folders: Set<String> = []
    /// Ports of the computer's own web servers.
    var ports: Set<Int> = []

    var roots: [String] { Array(files) + Array(folders) }

    mutating func add(_ t: LinkTarget) {
        switch t.kind {
        case .file: if let p = t.path { files.insert(Self.real(p)) }
        case .folder: if let p = t.path, Self.mayOpenFolder(Self.real(p)) { folders.insert(Self.real(p)) }
        case .local: if let u = t.url.flatMap(URL.init(string:)) { ports.insert(Self.port(u)) }
        case .web, .missing: break
        }
    }

    mutating func merge(_ g: LinkGrants) { files.formUnion(g.files); folders.formUnion(g.folders); ports.formUnion(g.ports) }

    static func port(_ u: URL) -> Int { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
    static func real(_ p: String) -> String { URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path }

    /// A folder somewhere inside the home folder (but not Library or a hidden one), or on another disk. Never
    /// the home folder itself, or a system one.
    static func mayOpenFolder(_ p: String) -> Bool {
        let home = real(NSHomeDirectory())
        if p.hasPrefix(home + "/") {
            let first = p.dropFirst(home.count + 1).split(separator: "/").first ?? ""
            return !first.hasPrefix(".") && first != "Library"
        }
        return p.hasPrefix("/Volumes/") && p.split(separator: "/").count > 1
    }
}

extension Daemon {
    private static let linksQueue = DispatchQueue(label: "joinerd.links", qos: .userInitiated, attributes: .concurrent)
    /// Pictures and local pages are bigger work: a few at a time.
    private static let linkedReads: OperationQueue = {
        let q = OperationQueue()
        q.name = "joinerd.links.read"; q.maxConcurrentOperationCount = 4; q.qualityOfService = .userInitiated
        return q
    }()

    // MARK: Commands

    func handleResolveLink(_ c: Connection, _ rid: String, _ sid: SessionID, tap: LinkTap) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        guard tap.rows.count <= 200, tap.rows.allSatisfy({ $0.utf8.count <= 20_000 }), (tap.address?.utf8.count ?? 0) <= 8_192 else {
            reply(c, rid, false, "That's too much text for one link."); return
        }
        let bases = linkBases(s)
        readLinks(s) { [self] index in
            let links = index.links
            let target = LinkResolver(bases: bases).resolve(tap, links: links)
            var grants = LinkGrants()
            if let target, LinkResolver.isKnown(target, links: links, bases: bases) { grants.add(target) }
            let json = target.flatMap { Self.json($0) } ?? "null"
            let add = grants
            queue.async {
                self.linkHub[sid]?.grants.merge(add)
                self.reply(c, rid, true, payload: json)
            }
        }
    }

    func handleListLinks(_ c: Connection, _ rid: String, _ sid: SessionID) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        let bases = linkBases(s)
        readLinks(s) { [self] index in
            let list = LinkResolver(bases: bases).list(index.links)
            var grants = LinkGrants()
            for l in list { grants.add(l.target) }
            let json = Self.json(list), add = grants
            queue.async {
                self.linkHub[sid]?.grants.merge(add)
                self.reply(c, rid, true, payload: json)
            }
        }
    }

    func handleListLinkedFolder(_ c: Connection, _ rid: String, _ sid: SessionID, path: String) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        let roots = previewRoots(for: s), base = s.worktree?.path ?? s.cwd
        Self.linksQueue.async { [self] in
            let result = Self.linkedFolder(Self.previewURL(path, base: base), roots: roots)
            queue.async {
                switch result {
                case .success(let f): self.reply(c, rid, true, payload: Self.json(f))
                case .failure(let e): self.reply(c, rid, false, e.message)
                }
            }
        }
    }

    func handleReadLinked(_ c: Connection, _ rid: String, _ sid: SessionID, request: LinkedRequest) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        guard let url = URL(string: request.address) else { reply(c, rid, false, "That address can't be read."); return }
        @Sendable func done(_ r: Result<LinkedData, PreviewError>) {
            let json = r.map { Self.json($0) }
            queue.async {
                switch json {
                case .success(let j): self.reply(c, rid, true, payload: j)
                case .failure(let e): self.reply(c, rid, false, e.message)
                }
            }
        }
        if url.isFileURL {
            let roots = previewRoots(for: s), granted = linkHub[sid]?.grants.files ?? []
            Self.linkedReads.addOperation { done(.success(Self.linkedFile(url, request: request, roots: roots, granted: granted))) }
            return
        }
        guard LinkedRequest.isLocal(url), linkHub[sid]?.grants.ports.contains(LinkGrants.port(url)) == true else {
            reply(c, rid, false, "Only pages this agent linked on this computer open here."); return
        }
        Task { done(await LocalPages.shared.read(url, request: request)) }
    }

    // MARK: The conversation

    /// Where relative paths start: the agent's folder, then its project.
    private func linkBases(_ s: Session) -> [String] {
        var out: [String] = []
        for p in [s.worktree?.path, s.cwd, projects[s.projectID]?.rootPath] {
            if let p, !p.isEmpty, !out.contains(p) { out.append(p) }
        }
        return out
    }

    /// Brings the session's link index up to date, then runs `body` with it off the daemon queue. An agent
    /// with no readable conversation gets an empty index: what's on screen still resolves.
    private func readLinks(_ s: Session, _ body: @escaping @Sendable (LinkIndex) -> Void) {
        let hub = linkHub[s.id] ?? SessionLinks()
        linkHub[s.id] = hub
        let index = hub.index
        let cid = status.conversationIDs[s.id]
        let harness = ReadableHarness(s.harnessID)
        let source: (any ReadableTurnSource)? = if let chat = readable.sources[s.id] as? DriverTurnSource { chat }
            else if let cid, harness != .unsupported, harness != .opencode, harness != .agy { readableSource(for: s, harness: harness, conversationID: cid) }
            else { nil }
        if let source {
            source.queue.async {
                if source.exists {
                    source.renewLease()
                    source.refresh()
                    var page = source.pageWithLiveSteps(after: nil)
                    index.add(page.turns)
                    if !index.isDeep {
                        // Once per session: back through the older turns, up to a limit.
                        var pages = 0
                        while page.hasEarlier == true, let first = page.turns.first?.id, pages < 10 {
                            page = source.earlier(before: first, limit: 200)
                            index.add(page.turns, older: true)
                            pages += 1
                        }
                        index.markDeep()
                    }
                }
                Self.linksQueue.async { body(index) }
            }
            return
        }
        guard let cid, harness != .unsupported else { Self.linksQueue.async { body(index) }; return }
        let served = launcher as? any ReadableServing
        let history = launcher as? any ReadableHistoryProvider
        Task {
            if let all = history?.readableAllTurns(session: s, conversationID: cid) { index.add(all) }
            else if let all = try? await served?.readableTurns(session: s, conversationID: cid) { index.add(all.turns) }
            Self.linksQueue.async { body(index) }
        }
    }

    // MARK: Files

    static let linkedFolderCap = 500

    static func linkedFolder(_ url: URL, roots: [String]) -> Result<LinkedFolder, PreviewError> {
        guard previewAllowed(url, roots: roots) else { return .failure(PreviewError(message: "That folder can't be opened from here.")) }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey, .isPackageKey]
        guard let found = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: []) else {
            return .failure(PreviewError(message: "Couldn't read \(url.lastPathComponent)."))
        }
        var entries: [LinkedFolder.Entry] = []
        for u in found where u.lastPathComponent != ".DS_Store" && u.lastPathComponent != ".git" {
            guard previewAllowed(u.resolvingSymlinksInPath(), roots: roots), let v = try? u.resourceValues(forKeys: keys) else { continue }
            let folder = v.isDirectory == true
            guard folder || v.isRegularFile == true else { continue }
            entries.append(LinkedFolder.Entry(name: u.lastPathComponent, path: u.path, isFolder: folder, size: folder ? 0 : v.fileSize ?? 0,
                                              modified: v.contentModificationDate ?? .distantPast,
                                              kind: folder ? nil : FilePreview.kind(forExtension: u.pathExtension)?.0))
        }
        entries.sort { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return .success(LinkedFolder(path: url.path, entries: Array(entries.prefix(linkedFolderCap)), truncated: entries.count > linkedFolderCap ? true : nil))
    }

    /// Types a page loads that `FilePreview` doesn't name, or names as plain text.
    static let webTypes: [String: String] = [
        "css": "text/css; charset=utf-8", "js": "text/javascript; charset=utf-8", "mjs": "text/javascript; charset=utf-8",
        "json": "application/json; charset=utf-8", "map": "application/json; charset=utf-8", "svg": "image/svg+xml",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf", "wasm": "application/wasm",
        "avif": "image/avif", "ico": "image/x-icon", "ogg": "audio/ogg", "glb": "model/gltf-binary", "gltf": "model/gltf+json",
        "xml": "application/xml; charset=utf-8", "csv": "text/csv; charset=utf-8", "webmanifest": "application/manifest+json",
        "hdr": "application/octet-stream", "bin": "application/octet-stream", "m3u8": "application/vnd.apple.mpegurl", "ts": "video/mp2t",
    ]

    static func linkedMediaType(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if let t = webTypes[ext] { return t }
        if let (_, media) = FilePreview.kind(forExtension: ext) { return media.hasPrefix("text/") ? media + "; charset=utf-8" : media }
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// A page the agent linked from outside its own folders may load what sits beside it, by web file type.
    static func besideGrantedPage(_ url: URL, granted: Set<String>) -> String? {
        let ext = url.pathExtension.lowercased()
        let kind = FilePreview.kind(forExtension: ext)?.0
        guard webTypes[ext] != nil || kind == .image || kind == .html || kind == .pdf || ["mp4", "webm", "mov", "m4v", "mp3", "m4a", "wav"].contains(ext)
        else { return nil }
        return granted.first { page in
            guard ["html", "htm"].contains((page as NSString).pathExtension.lowercased()) else { return false }
            let folder = (page as NSString).deletingLastPathComponent
            return folder.split(separator: "/").count > 2 && url.path.hasPrefix(folder + "/")
        }.map { ($0 as NSString).deletingLastPathComponent }
    }

    static func linkedFile(_ address: URL, request: LinkedRequest, roots: [String], granted: Set<String>) -> LinkedData {
        func failed(_ status: Int, _ text: String) -> LinkedData {
            LinkedData(status: status, mediaType: "text/plain; charset=utf-8", data: Data(text.utf8).base64EncodedString(), offset: 0, total: text.utf8.count)
        }
        var url = URL(fileURLWithPath: address.path(percentEncoded: false)).standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { url.append(path: "index.html") }
        var roots = roots
        if let folder = besideGrantedPage(url, granted: granted) { roots.append(folder) }
        guard previewAllowed(url, roots: roots) else { return failed(403, "That file can't be opened from here.") }
        let offset = max(0, request.offset), length = min(max(0, request.length), LinkedRequest.maxLength)
        if let side = request.maxPixels, side > 0, let small = ScaledPictures.shared.scaled(url, roots: roots, maxPixels: min(side, 8_192)) {
            let part = small.data.dropFirst(offset).prefix(length)
            return LinkedData(status: 200, mediaType: small.mediaType, data: Data(part).base64EncodedString(), offset: offset, total: small.data.count)
        }
        guard let read = readConfined(url, roots: roots, cap: length, from: offset) else { return failed(404, "\(url.lastPathComponent) isn't there.") }
        return LinkedData(status: 200, mediaType: linkedMediaType(url), data: read.data.base64EncodedString(), offset: offset, total: read.total)
    }
}

/// Turns an address or a click into something to open. Reads the disk: run it off the daemon queue.
struct LinkResolver {
    /// Where relative paths start, best first.
    var bases: [String]
    var home = NSHomeDirectory()

    func resolve(_ tap: LinkTap, links: [ConversationLink]) -> LinkTarget? {
        if let address = tap.address, !address.isEmpty {
            // The terminal cut the address off where the program wrapped it; the conversation may have all of it.
            let first = target(address)
            if let first, first.kind != .missing { return first }
            if let whole = links.last(where: { $0.spoken && $0.address == address }).flatMap({ target($0.address, title: $0.title) }), whole.kind != .missing { return whole }
            return first
        }
        var missing: LinkTarget?
        for link in LinkIndex.matches(tap, in: links).prefix(8) {
            guard let t = target(link.address, title: link.title) else { continue }
            if t.kind != .missing { return t }
            // Only a link the agent wrote as one is worth reporting as gone: prose is full of `and/or`.
            if missing == nil, link.title != nil { missing = t }
        }
        let seen = LinkIndex.visible(tap)
        for (address, _) in seen {
            if let t = target(address), t.kind != .missing { return t }
        }
        // A bare file name: the one file called that in the agent's folder.
        for (address, wrapped) in seen where !wrapped {
            let (name, line, column) = LinkPaths.splitPosition(address)
            guard !name.contains("/"), name.contains("."), let base = bases.first,
                  let found = LinkPaths.findUnique(named: name, under: base) else { continue }
            return file(found, line: line, column: column, title: nil)
        }
        return missing
    }

    /// The links worth listing, newest first, each target once. Bare words only count when they're there.
    func list(_ links: [ConversationLink], limit: Int = 300) -> [AgentLink] {
        var out: [AgentLink] = []
        var seen: Set<String> = []
        var tried: Set<String> = []
        for l in links.reversed() where l.spoken {
            guard out.count < limit else { break }
            guard l.title != nil || tried.insert(l.address).inserted else { continue }
            guard let t = target(l.address, title: l.title), t.kind != .missing || l.title != nil else { continue }
            let key = t.url ?? t.path ?? ""
            guard seen.insert(key).inserted else {
                // A title from an older mention beats none.
                if let title = t.title, let i = out.firstIndex(where: { $0.id == key && $0.target.title == nil }) { out[i].target.title = title }
                continue
            }
            out.append(AgentLink(target: t, at: l.at))
        }
        return out
    }

    /// An address as written: a web address, or a path with perhaps a line, an anchor or percent escapes.
    func target(_ raw: String, title: String? = nil) -> LinkTarget? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "`'\"<>"))
        guard !s.isEmpty, !s.hasPrefix("#") else { return nil }
        if s.range(of: #"^(localhost|127\.0\.0\.1|0\.0\.0\.0):\d"#, options: [.regularExpression, .caseInsensitive]) != nil { s = "http://" + s }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            guard let u = URL(string: s), lower.hasPrefix("mailto:") || u.host()?.isEmpty == false else { return nil }
            return LinkTarget(kind: LinkedRequest.isLocal(u) ? .local : .web, url: u.absoluteString, title: title)
        }
        if lower.hasPrefix("file:") {
            guard let u = URL(string: s), u.isFileURL, u.host()?.isEmpty ?? true || u.host() == "localhost" else { return nil }
            s = u.path(percentEncoded: false) + (u.fragment().map { "#" + $0 } ?? "")
        } else if let id = SavedPage.id(fromLink: s) {
            // A web address to clients that don't know these, which then say they can't open it.
            return LinkTarget(kind: .web, url: SavedPage.linkScheme + "://" + id, title: title)
        } else if s.range(of: #"^[a-z][a-z0-9+\-]*://"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil   // another app's address
        }
        // As written, then without a line, an anchor or a query, then with percent escapes read.
        var tries: [(String, Int?, Int?)] = [(s, nil, nil)]
        let (path, line, column) = LinkPaths.splitPosition(s)
        if path != s { tries.append((path, line, column)) }
        if let cut = path.firstIndex(where: { $0 == "#" || $0 == "?" }), cut > path.startIndex { tries.append((String(path[..<cut]), line, column)) }
        for (p, l, c) in tries {
            for candidate in [p, p.removingPercentEncoding ?? p] {
                for full in absolute(candidate) where FileManager.default.fileExists(atPath: full) {
                    return file(full, line: l, column: c, title: title)
                }
            }
        }
        guard let gone = absolute(path.removingPercentEncoding ?? path).first else { return nil }
        return LinkTarget(kind: .missing, path: gone, title: title)
    }

    private func absolute(_ p: String) -> [String] {
        var p = p
        if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + p.dropFirst(1) } else if p.hasPrefix("$HOME/") { p = home + p.dropFirst(5) }
        if p.hasPrefix("/") { return [(p as NSString).standardizingPath] }
        return bases.map { (($0 as NSString).appendingPathComponent(p) as NSString).standardizingPath }
    }

    private func file(_ path: String, line: Int?, column: Int?, title: String?) -> LinkTarget {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        if isDir.boolValue { return LinkTarget(kind: .folder, path: path, title: title) }
        return LinkTarget(kind: .file, path: path, line: line, column: column, title: title,
                          preview: FilePreview.kind(forExtension: (path as NSString).pathExtension)?.0)
    }

    /// The conversation holds it, so opening it is following the agent's link. Without this a tap on made-up
    /// text could open any file.
    static func isKnown(_ t: LinkTarget, links: [ConversationLink], bases: [String]) -> Bool {
        let r = LinkResolver(bases: bases)
        let name = t.path.map { ($0 as NSString).lastPathComponent }
        return links.contains { l in
            if let name { guard (l.address.removingPercentEncoding ?? l.address).contains(name) else { return false } }
            guard let other = r.target(l.address) else { return false }
            if t.kind == .local, other.kind == .local, let a = t.url.flatMap(URL.init(string:)), let b = other.url.flatMap(URL.init(string:)) {
                return LinkGrants.port(a) == LinkGrants.port(b)
            }
            return other.kind == t.kind && other.path == t.path && other.url == t.url
        }
    }
}

/// Pictures scaled down for a phone's page, with the last few kept so a picture sent in parts is scaled once.
final class ScaledPictures: @unchecked Sendable {
    static let shared = ScaledPictures()
    final class Picture { let data: Data; let mediaType: String; init(_ d: Data, _ m: String) { data = d; mediaType = m } }
    /// NSCache is thread safe.
    private let cache: NSCache<NSString, Picture> = {
        let c = NSCache<NSString, Picture>(); c.totalCostLimit = 32 << 20; return c
    }()
    static let sourceCap = 80 << 20

    /// Nil when the file isn't a still picture, or is already small enough to send as it is.
    func scaled(_ url: URL, roots: [String], maxPixels: Int) -> Picture? {
        guard let (kind, _) = FilePreview.kind(forExtension: url.pathExtension), kind == .image,
              let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        let key = "\(url.path)|\(v.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(v.fileSize ?? 0)|\(maxPixels)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let read = Daemon.readConfined(url, roots: roots, cap: Self.sourceCap), read.total <= Self.sourceCap,
              let source = CGImageSourceCreateWithData(read.data as CFData, nil), CGImageSourceGetCount(source) == 1 else { return nil }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let longest = max(info?[kCGImagePropertyPixelWidth] as? Int ?? 0, info?[kCGImagePropertyPixelHeight] as? Int ?? 0)
        if longest <= maxPixels, read.total <= 600_000, url.pathExtension.lowercased() != "heic" { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixels, max(longest, 1)))]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let clear = Self.hasTransparency(image)
        let type = clear ? UTType.png : UTType.jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let p = Picture(out as Data, clear ? "image/png" : "image/jpeg")
        cache.setObject(p, forKey: key, cost: p.data.count)
        return p
    }

    /// Any pixel lets the page show through. Screenshots carry an alpha channel that is opaque everywhere.
    static func hasTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo { case .none, .noneSkipFirst, .noneSkipLast: return false; default: break }
        let w = image.width, h = image.height
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return true }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return true }
        return UnsafeRawBufferPointer(start: data, count: ctx.bytesPerRow * h).contains { $0 < 250 }
    }
}

/// Reads pages the computer serves to itself, for a device that can't reach its `localhost`. GET only, to
/// loopback addresses only, redirects included. Cookies live in memory, so a local sign-in page holds together.
final class LocalPages: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = LocalPages()
    static let bodyCap = 64 << 20
    private struct Body { var status: Int; var mediaType: String; var data: Data; var location: String?; var at: Date }
    /// Recent answers, so one sent in parts comes from a single request.
    private let recent = Mutex<[String: Body]>([:])
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.timeoutIntervalForResource = 90
        c.urlCache = nil
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func read(_ url: URL, request: LinkedRequest) async -> Result<LinkedData, Daemon.PreviewError> {
        let offset = max(0, request.offset), length = min(max(0, request.length), LinkedRequest.maxLength)
        let key = url.absoluteString
        if offset > 0, let b = recent.withLock({ $0[key] }), b.at.timeIntervalSinceNow > -120 { return .success(part(b, offset, length)) }
        var r = URLRequest(url: url)
        r.setValue("JoinerCode", forHTTPHeaderField: "User-Agent")
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: r)
            guard let http = response as? HTTPURLResponse else { return .failure(.init(message: "That address didn't answer like a web page.")) }
            guard http.expectedContentLength <= Int64(Self.bodyCap) else { bytes.task.cancel(); return .failure(.init(message: "That's too big to load from here.")) }
            var data = Data()
            data.reserveCapacity(max(0, min(Int(http.expectedContentLength), Self.bodyCap)))
            for try await b in bytes {
                data.append(b)
                // A stream that never ends (server-sent events) stops here too, by the request's timeout.
                if data.count > Self.bodyCap { bytes.task.cancel(); return .failure(.init(message: "That's too big to load from here.")) }
            }
            let ended = http.url?.absoluteString
            let body = Body(status: http.statusCode, mediaType: http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream",
                            data: data, location: http.value(forHTTPHeaderField: "Location") ?? (ended == key ? nil : ended), at: .now)
            if data.count > length {
                recent.withLock { all in
                    all = all.filter { $0.value.at.timeIntervalSinceNow > -120 }
                    while all.values.reduce(data.count, { $0 + $1.data.count }) > Self.bodyCap, let old = all.min(by: { $0.value.at < $1.value.at })?.key { all[old] = nil }
                    all[key] = body
                }
            }
            return .success(part(body, offset, length))
        } catch let e as URLError where e.code == .cannotConnectToHost {
            return .failure(.init(message: "Nothing is running at \(url.host() ?? "localhost"):\(LinkGrants.port(url)) on your computer right now."))
        } catch {
            return .failure(.init(message: "Couldn't load that page: \(error.localizedDescription)"))
        }
    }

    private func part(_ b: Body, _ offset: Int, _ length: Int) -> LinkedData {
        LinkedData(status: b.status, mediaType: b.mediaType, data: Data(b.data.dropFirst(offset).prefix(length)).base64EncodedString(),
                   offset: offset, total: b.data.count, location: b.location)
    }

    /// Follows redirects on this computer only; one that leaves it is handed back for the device to open.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let u = request.url, let from = task.originalRequest?.url, LinkedRequest.isLocal(u), LinkGrants.port(u) == LinkGrants.port(from) else { return nil }
        return request
    }

    /// Development servers sign their own certificates.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let u = task.currentRequest?.url, LinkedRequest.isLocal(u), let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}
