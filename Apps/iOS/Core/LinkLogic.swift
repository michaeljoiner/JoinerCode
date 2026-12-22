import Foundation
import JoinerProtocol
import JoinerRemoteKit

// The parts of "links from agents" that need no UI: where a target opens, what a tap sends, how a page's
// addresses map onto the custom schemes the page view serves, which requests a page may make, byte ranges
// and content types. Foundation only, so the package tests compile this same file
// (Tests/JoinerRemoteKitTests/LinkLogic.swift is a symlink to it).

/// Where a `LinkTarget` opens.
enum LinkRoute: Equatable {
    /// The system browser (http, https, mailto).
    case web(URL)
    /// The page view, at an address (`file:///...` or `http://localhost:3000/...`).
    case page(String)
    /// A saved page in the Showcase, by id (`joiner-page://<id>`). Opens in the app, never the browser.
    case showcase(String)
    /// The file preview, by path on the computer.
    case file(String)
    case folder(String)
    /// A path that isn't there: its file name.
    case missing(String)
    /// Nothing that can open it: the message to show.
    case unsupported(String)

    static func route(for target: LinkTarget) -> LinkRoute {
        switch target.kind {
        case .web:
            if let text = target.url, text.lowercased().hasPrefix(SavedPage.linkScheme + "://") {
                guard let id = SavedPage.id(fromLink: text) else { return .unsupported("That page link isn't one this iPhone can open.") }
                return .showcase(id)
            }
            guard let text = target.url, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme) else {
                return .unsupported("That kind of link can't be opened here.")
            }
            return .web(url)
        case .local:
            guard let text = target.url, let url = URL(string: text), LinkedRequest.isLocal(url) else {
                return .unsupported("The computer sent a page address this iPhone can't open.")
            }
            return .page(text)
        case .file:
            guard let path = target.path, !path.isEmpty else { return .unsupported("The computer sent no file name.") }
            return target.preview == .html ? .page(LinkedPageAddress.fileAddress(path: path)) : .file(path)
        case .folder:
            guard let path = target.path, !path.isEmpty else { return .unsupported("The computer sent no folder name.") }
            return .folder(path)
        case .missing:
            return .missing(ComputerPath.lastComponent(target.path ?? ""))
        }
    }

    static let missingMessage = "That file isn't there any more."
    static let deletedPageMessage = "That page was deleted."
}

/// Builds what a terminal tap sends.
enum LinkTapBuilder {
    /// The tapped row and up to `LinkTap.context` rows each side, and the offset. Nil when the offset is
    /// outside the row or on a blank, which is a tap that points at nothing.
    static func tap(rows: [String], row: Int, offset: Int) -> LinkTap? {
        guard rows.indices.contains(row) else { return nil }
        let units = Array(rows[row].utf16)
        guard units.indices.contains(offset), !isSpace(units[offset]) else { return nil }
        let lo = max(0, row - LinkTap.context)
        let hi = min(rows.count - 1, row + LinkTap.context)
        return LinkTap(rows: Array(rows[lo...hi]), row: row - lo, offset: offset)
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// The run of non-blank characters around a UTF-16 offset.
    static func token(in row: String, at offset: Int) -> String? {
        let units = Array(row.utf16)
        guard units.indices.contains(offset), !isSpace(units[offset]) else { return nil }
        var lo = offset
        var hi = offset
        while lo > 0, !isSpace(units[lo - 1]) { lo -= 1 }
        while hi + 1 < units.count, !isSpace(units[hi + 1]) { hi += 1 }
        return String(utf16CodeUnits: Array(units[lo...hi]), count: hi - lo + 1)
    }

    enum Fallback: Equatable {
        case web(URL)
        case file(String)
        case showcase(String)
    }

    private static let previewable: Set<String> = ["html", "htm", "md", "markdown", "png", "jpg", "jpeg", "gif", "webp",
                                                   "pdf", "svg", "csv", "json", "txt"]
    private static let edgePunctuation = CharacterSet(charactersIn: "`'\"<>()[]{}.,;:!?*")

    /// What a tap on this token opens on a computer that can't resolve links itself: a visible http(s)
    /// address, or a path with an extension the file preview shows.
    static func fallback(for token: String) -> Fallback? {
        var t = token.trimmingCharacters(in: edgePunctuation)
        // A Markdown link that ended up in the terminal: [title](https://...)
        if let open = t.range(of: "](") { t = String(t[open.upperBound...]).trimmingCharacters(in: edgePunctuation) }
        guard !t.isEmpty, t.utf8.count <= 1000 else { return nil }
        let lower = t.lowercased()
        if lower.hasPrefix(SavedPage.linkScheme + "://") { return SavedPage.id(fromLink: t).map { .showcase($0) } }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: t), url.host() != nil else { return nil }
            return .web(url)
        }
        if lower.hasPrefix("file://") { t = String(t.dropFirst("file://".count)).removingPercentEncoding ?? t }
        // `path:12` or `path:12:3`
        while let colon = t.lastIndex(of: ":"), t[t.index(after: colon)...].allSatisfy(\.isNumber), colon != t.startIndex,
              !t[t.index(after: colon)...].isEmpty {
            t = String(t[..<colon])
        }
        guard previewable.contains(ComputerPath.pathExtension(t).lowercased()), !t.hasPrefix("//") else { return nil }
        return .file(t)
    }
}

/// How a page's addresses map onto the schemes its web view serves. A page on the computer's disk loads
/// as `jcfile://mac/Users/me/page/index.html`, so `images/a.png` and `/assets/a.png` both resolve the
/// way they would from a server; a localhost page loads as `jchttp://localhost:3000/...`. The custom
/// schemes keep the page apart from the web: only this app's handler answers them.
enum LinkedPageAddress {
    static let fileScheme = "jcfile"
    static let httpScheme = "jchttp"
    static let httpsScheme = "jchttps"
    static let schemes = [fileScheme, httpScheme, httpsScheme]
    static let fileHost = "mac"

    static func isPageScheme(_ scheme: String?) -> Bool { schemes.contains(scheme?.lowercased() ?? "") }

    /// `file:///` plus the path, percent-encoded. A Windows path (`C:\Users\me\a.html`) gets `file:///C:/Users/me/a.html`.
    static func fileAddress(path: String) -> String {
        var p = path
        if ComputerPath.isWindows(p) { p = "/" + p.replacingOccurrences(of: "\\", with: "/") }
        if !p.hasPrefix("/") { p = "/" + p }
        let encoded = p.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? p
        return "file://" + encoded
    }

    /// The URL the web view loads for an address on the computer.
    static func webURL(for address: String) -> URL? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "file":
            guard address.hasPrefix("file:///") else { return nil }
            return URL(string: "\(fileScheme)://\(fileHost)" + address.dropFirst("file://".count))
        case "http", "https":
            guard LinkedRequest.isLocal(url) else { return nil }
            return URL(string: "\(scheme == "http" ? httpScheme : httpsScheme)" + address.dropFirst(scheme.count))
        default:
            return nil
        }
    }

    /// The address on the computer for a URL the web view asked for. Nil when it isn't one of ours. A file
    /// address loses its query and fragment (they are not part of the path); a localhost one keeps its query.
    static func address(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), isPageScheme(scheme) else { return nil }
        var text = url.absoluteString
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        switch scheme {
        case fileScheme:
            guard url.host()?.lowercased() == fileHost else { return nil }
            if let q = text.firstIndex(of: "?") { text = String(text[..<q]) }
            return "file://" + text.dropFirst("\(fileScheme)://\(fileHost)".count)
        case httpScheme:
            return "http" + text.dropFirst(httpScheme.count)
        default:
            return "https" + text.dropFirst(httpsScheme.count)
        }
    }

    /// An address for what a page links to: a page URL as it is, a real `file:` or localhost URL mapped.
    static func isLocalPage(_ url: URL) -> Bool { webURL(for: url.absoluteString) != nil }
}

/// The small page shown in place of one that moved.
enum LinkedPageMove {
    static func html(to location: String, status: Int, from page: URL) -> String? {
        func escaped(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;")
        }
        if (200..<300).contains(status) {
            guard let next = LinkedPageAddress.webURL(for: location), LinkedPageGuard.allows(request: next, document: page) else { return nil }
            return "<!doctype html><meta http-equiv=\"refresh\" content=\"0;url=\(escaped(next.absoluteString))\">"
        }
        guard (300..<400).contains(status), let url = URL(string: location), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return "<!doctype html><meta name=\"viewport\" content=\"width=device-width\"><body style=\"font:17px -apple-system;padding:24px\">This page continues on the web:<p><a href=\"\(escaped(location))\">\(escaped(location))</a>"
    }
}

/// What a page may ask the computer for. The page's own address decides: a page that is a file reads
/// files; a localhost page reads only its own origin. Everything else is refused.
enum LinkedPageGuard {
    static func allows(request: URL, document: URL) -> Bool {
        guard let wanted = LinkedPageAddress.address(for: request), let source = LinkedPageAddress.address(for: document),
              let wantedURL = URL(string: wanted), let sourceURL = URL(string: source) else { return false }
        if sourceURL.scheme == "file" { return wantedURL.scheme == "file" }
        return origin(wantedURL) == origin(sourceURL)
    }

    /// `scheme://host:port` with the default port filled in.
    static func origin(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(url.host()?.lowercased() ?? ""):\(port)"
    }

    /// A page asks to move itself with a script, a form or a redirect: only inside what it already is
    /// (file to file, a localhost origin to itself). A person's tap on a link may go anywhere linkable.
    static func allowsAutomaticNavigation(to target: URL, from document: URL?) -> Bool {
        guard let document else { return true }
        return allows(request: target, document: document)
    }

    /// Picture files the computer may scale for a page that embeds them. Animated or vector formats stay as they are.
    static func scalable(path: String) -> Bool {
        ["png", "jpg", "jpeg", "heic", "bmp", "tif", "tiff", "webp"].contains(ComputerPath.pathExtension(path).lowercased())
    }
}

/// A `Range: bytes=` header, one range only.
struct ByteRange: Equatable {
    /// First byte; nil for a suffix range (`bytes=-500`).
    var first: Int?
    /// Last byte, inclusive; for a suffix range the number of bytes wanted. Nil: to the end.
    var last: Int?

    static func parse(_ header: String?) -> ByteRange? {
        guard var text = header?.trimmingCharacters(in: .whitespaces).lowercased(), text.hasPrefix("bytes=") else { return nil }
        text.removeFirst("bytes=".count)
        guard !text.contains(",") else { return nil }
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        let first = Int(parts[0])
        let last = Int(parts[1])
        if parts[0].isEmpty { guard let last, last > 0 else { return nil }; return ByteRange(first: nil, last: last) }
        guard let first, first >= 0, parts[1].isEmpty || last != nil else { return nil }
        if let last, last < first { return nil }
        return ByteRange(first: first, last: last)
    }

    /// The bytes to send, as an inclusive range, given the size of the whole. Nil: the range starts past the end.
    func resolve(total: Int, cap: Int? = nil) -> ClosedRange<Int>? {
        guard total > 0 else { return nil }
        var start: Int
        var end: Int
        if let first {
            start = first
            end = min(last ?? total - 1, total - 1)
        } else {
            let n = min(last ?? 0, total)
            start = total - n
            end = total - 1
        }
        guard start <= end, start < total else { return nil }
        if let cap, end - start + 1 > cap { end = start + cap - 1 }
        start = max(0, start)
        return start...end
    }
}

/// Content types for what the computer reports vaguely.
enum LinkMime {
    private static let byExtension: [String: String] = [
        "html": "text/html", "htm": "text/html", "css": "text/css", "js": "text/javascript", "mjs": "text/javascript",
        "json": "application/json", "map": "application/json", "svg": "image/svg+xml", "png": "image/png",
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "avif": "image/avif",
        "ico": "image/x-icon", "heic": "image/heic", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf",
        "otf": "font/otf", "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "webm": "video/webm",
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "wav": "audio/wav", "aac": "audio/aac", "ogg": "audio/ogg",
        "wasm": "application/wasm", "txt": "text/plain", "csv": "text/csv", "xml": "application/xml",
        "pdf": "application/pdf", "md": "text/markdown",
    ]
    private static let vague: Set<String> = ["", "application/octet-stream", "text/plain", "binary/octet-stream"]

    /// The type to answer with: the computer's, unless it said nothing useful and the extension knows better.
    static func resolve(reported: String, path: String) -> String {
        let base = reported.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        guard vague.contains(base), let known = byExtension[ComputerPath.pathExtension(path).lowercased()] else {
            return reported.isEmpty ? "application/octet-stream" : reported
        }
        let text = known.hasPrefix("text/") || known == "application/json" || known == "image/svg+xml"
        return text && !known.contains("charset") ? known + "; charset=utf-8" : known
    }

    /// The path part of an address (without query), for guessing by extension.
    static func path(of address: String) -> String {
        guard let url = URL(string: address) else { return address }
        return url.path(percentEncoded: false)
    }
}

/// One request at a time per slot: at most `limit` run, the rest wait in order, and a waiter that is
/// cancelled leaves the line.
actor LinkLimiter {
    private let limit: Int
    private var running = 0
    private var waiting: [(id: UUID, cont: CheckedContinuation<Void, any Error>)] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async throws {
        try Task.checkCancellation()
        if running < limit { running += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                waiting.append((id, cont))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func release() {
        if waiting.isEmpty { running = max(0, running - 1) } else { waiting.removeFirst().cont.resume() }
    }

    private func cancel(_ id: UUID) {
        guard let i = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: i).cont.resume(throwing: CancellationError())
    }
}

/// The Showcase list's small rules: what the name is, which types to filter by, when the "new" dot shows,
/// how a cached copy is named and how a version reads in a menu.
enum ShowcaseLogic {
    /// The one place the list's name is written on this phone.
    static let name = SavedPage.collection

    /// The known types present, in the daemon's order. The filter shows only with two or more.
    static func types(in pages: [SavedPage]) -> [String] {
        let present = Set(pages.compactMap { p in p.type.flatMap { SavedPage.types.contains($0) ? $0 : nil } })
        return SavedPage.types.filter(present.contains)
    }

    /// A page with no known type is a plain page; `nil` filter is All.
    static func filtered(_ pages: [SavedPage], by type: String?) -> [SavedPage] {
        guard let type else { return pages }
        return pages.filter { $0.type == type }
    }

    /// The dot on the Showcase row: something was saved since the list was last opened. With no stored date
    /// (first run) there is no dot; the app records the date it first sees instead.
    static func hasNew(latest: Date?, seen: Date?) -> Bool {
        guard let latest, let seen else { return false }
        return latest > seen
    }

    /// The date to store as "seen": never goes backwards.
    static func seenDate(latest: Date?, seen: Date?) -> Date? {
        switch (latest, seen) {
        case (let l?, let s?): max(l, s)
        case (let l?, nil): l
        case (nil, let s): s
        }
    }

    /// The saved page was saved again since the copy on screen was loaded.
    static func isNewer(listed: SavedPage, loaded: SavedPage) -> Bool {
        (listed.version ?? 1) > (loaded.version ?? 1)
    }

    /// File name of the kept copy of the current version. Changes with every save, so an older copy is
    /// never mistaken for the latest.
    static func cacheName(_ p: SavedPage) -> String {
        let id = p.id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "\(id)-\(Int(p.updatedAt.timeIntervalSince1970))-\(p.size)-v\(p.version ?? 1).json"
    }

    /// "Version 2, 10:42 AM"; with the day when it wasn't today.
    static func versionLabel(_ v: SavedPage.Version, now: Date = .now, calendar: Calendar = .current) -> String {
        let time = v.at.formatted(date: .omitted, time: .shortened)
        let when = calendar.isDate(v.at, inSameDayAs: now) ? time : v.at.formatted(date: .abbreviated, time: .shortened)
        return "Version \(v.number), \(when)"
    }
}
