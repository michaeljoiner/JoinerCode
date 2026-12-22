import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import JoinerDaemonKit
import JoinerProtocol

/// Following links in an agent's terminal and replies (`resolveLink`, `listLinks`, `readLinked`).
@Suite struct LinksTests {
    private func folder(_ files: [String]) throws -> String {
        let root = FileManager.default.temporaryDirectory.appending(path: "lk\(UInt32.random(in: 0..<1_000_000_000))").resolvingSymlinksInPath()
        for f in files {
            let u = root.appending(path: f)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: u)
        }
        return root.path
    }

    private func tap(_ rows: [String], on word: String, nth: Int = 0) -> LinkTap {
        var seen = 0
        for (i, r) in rows.enumerated() {
            let found = (r as NSString).range(of: word)
            guard found.location != NSNotFound else { continue }
            if seen == nth { return LinkTap(rows: rows, row: i, offset: found.location + found.length / 2) }
            seen += 1
        }
        Issue.record("\(word) isn't on screen")
        return LinkTap(rows: rows, row: 0, offset: 0)
    }

    private func links(_ texts: [String]) -> [ConversationLink] {
        texts.enumerated().flatMap { LinkIndex.links(inText: $1, at: Date(timeIntervalSince1970: Double($0))) }
    }

    @Test func aTitleWithNoPathOnScreenOpensItsFile() throws {
        let root = try folder([".joiner/screenshots/review.html", "Sources/Foo.swift"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let r = LinkResolver(bases: [root])
        let said = links(["Done. [Review all 25 **full-resolution** screenshots](.joiner/screenshots/review.html) and [`Foo.swift`](Sources/Foo.swift:12)."])
        let rows = ["│ Done. Review all 25     │", "│ full-resolution         │", "│ screenshots and         │", "│ Foo.swift.              │"]
        for word in ["Review", "full-resolution", "screenshots"] {
            let t = r.resolve(tap(rows, on: word), links: said)
            #expect(t?.kind == .file && t?.path == root + "/.joiner/screenshots/review.html" && t?.preview == .html)
            #expect(t?.title == "Review all 25 full-resolution screenshots")
        }
        // On the space between two of its words, but not the one beside it.
        #expect(r.resolve(tap(rows, on: "w a", nth: 0), links: said)?.preview == .html)
        #expect(r.resolve(tap(rows, on: ". R", nth: 0), links: said) == nil)
        let foo = r.resolve(tap(rows, on: "Foo.swift"), links: said)
        #expect(foo?.path == root + "/Sources/Foo.swift" && foo?.line == 12)
        #expect(r.resolve(tap(rows, on: "Done"), links: said) == nil)
        #expect(r.resolve(LinkTap(rows: rows, row: 1, offset: 20), links: said) == nil)
        #expect(r.resolve(LinkTap(rows: rows, row: 9, offset: 0), links: said) == nil)
    }

    @Test func theSameTitleTwiceGoesByWhatIsAroundIt() throws {
        let root = try folder(["a/home.png", "b/home.png"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let said = links(["Build 131 is ready: [Home](a/home.png), as asked.", "Build 133 is smoother: [Home](b/home.png), take a look."])
        let rows = ["Build 131 is ready: Home, as asked.", "", "Build 133 is smoother: Home, take a look."]
        let r = LinkResolver(bases: [root])
        #expect(r.resolve(tap(rows, on: "Home", nth: 0), links: said)?.path == root + "/a/home.png")
        #expect(r.resolve(tap(rows, on: "Home", nth: 1), links: said)?.path == root + "/b/home.png")
        // Inside another word or path it isn't the link.
        #expect(r.resolve(tap(["HomeKit"], on: "Home"), links: said) == nil)
        #expect(r.resolve(tap(["x/Home/y"], on: "Home"), links: said) == nil)
    }

    @Test func wrappedPathsAndAddressesComeBackWhole() throws {
        let root = try folder(["worktrees/codex/.joiner/screenshots/review.html", "my page/a b.html"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let r = LinkResolver(bases: [root])
        let path = root + "/worktrees/codex/.joiner/screenshots/review.html"
        let cut = path.index(path.startIndex, offsetBy: path.count - 30)
        // Broken by the program, with an indent, and nothing in the conversation to go by.
        let rows = ["  Open the gallery at", "  " + path[..<cut], "  " + path[cut...] + ".", "  All of this was checked."]
        #expect(r.resolve(LinkTap(rows: rows, row: 1, offset: 8), links: [])?.path == path)
        #expect(r.resolve(LinkTap(rows: rows, row: 2, offset: 8), links: [])?.path == path)
        #expect(r.resolve(tap(rows, on: "gallery"), links: []) == nil)

        let url = "https://example.com/reports/2026/december/the-long-one?tab=pictures&view=all"
        let half = url.index(url.startIndex, offsetBy: 40)
        let web = ["See", String(url[..<half]), String(url[half...]), "and more"]
        for row in [1, 2] { #expect(r.resolve(LinkTap(rows: web, row: row, offset: 5), links: links(["See \(url) and more"]))?.url == url) }
        #expect(r.resolve(LinkTap(rows: web, row: 1, offset: 5), links: [])?.url == url)
        // A full row isn't enough when the address ends before it.
        #expect(r.resolve(LinkTap(rows: ["https://a.com/b", "next words on a longer row"], row: 0, offset: 9), links: [])?.url == "https://a.com/b")

        let spaced = links(["Saved to `\(root)/my page/a b.html`."])
        #expect(r.resolve(tap(["Saved to \(root)/my page/a b.html."], on: "page/a"), links: spaced)?.path == root + "/my page/a b.html")
    }

    @Test func addressesAsWritten() throws {
        let root = try folder(["out/index.html", "out/a b.png", "Notes.md"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let r = LinkResolver(bases: [root])
        #expect(r.target("out/index.html#top")?.path == root + "/out/index.html")
        #expect(r.target("out/index.html?x=1")?.path == root + "/out/index.html")
        #expect(r.target("out/a%20b.png")?.path == root + "/out/a b.png")
        #expect(r.target("file://\(root)/out/a%20b.png")?.path == root + "/out/a b.png")
        #expect(r.target("Notes.md#L4-L9")?.line == 4)
        #expect(r.target("Notes.md:4-9")?.line == 4)
        #expect(r.target("out")?.kind == .folder)
        #expect(r.target("out/gone.html")?.kind == .missing)
        #expect(r.target("https://example.com/a")?.kind == .web)
        #expect(r.target("http://localhost:3000/x")?.kind == .local)
        #expect(r.target("127.0.0.1:8080/x")?.url == "http://127.0.0.1:8080/x")
        #expect(r.target("http://localhost.evil.com/")?.kind == .web)
        #expect(r.target("ssh://host/x") == nil && r.target("#part") == nil)
    }

    @Test func theListHasEachTargetOnceNewestFirst() throws {
        let root = try folder(["out/index.html", "docs/plan.md"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let said = links(["Read [the plan](docs/plan.md) and/or ask. See https://example.com/a.",
                          "Now at out/index.html, e.g. http://localhost:5173/ too. docs/plan.md is updated. [Old](out/gone.html)"])
        let list = LinkResolver(bases: [root]).list(said)
        #expect(list.map(\.id) == [root + "/out/gone.html", root + "/docs/plan.md", "http://localhost:5173/", root + "/out/index.html", "https://example.com/a"])
        #expect(list[1].target.title == "the plan")
        #expect(list[0].target.kind == .missing)
    }

    @Test func toolOutputConfirmsAnAddressButIsNotALink() throws {
        let root = try folder(["seen/report.html", "unseen/report.html"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let turn = ReadableTurn(id: "t", kind: .tool, text: "Bash", call: ReadableToolCall(input: "ls", output: "\(root)/seen/report.html\n"))
        let index = LinkIndex()
        index.add([turn])
        let r = LinkResolver(bases: ["/"])
        #expect(r.list(index.links).isEmpty)
        let seen = try #require(r.target(root + "/seen/report.html")), unseen = try #require(r.target(root + "/unseen/report.html"))
        #expect(LinkResolver.isKnown(seen, links: index.links, bases: ["/"]))
        #expect(!LinkResolver.isKnown(unseen, links: index.links, bases: ["/"]))
    }

    @Test func grantsStayOutOfHomeLibraryAndSystemFolders() {
        let home = LinkGrants.real(NSHomeDirectory())
        #expect(!LinkGrants.mayOpenFolder(home) && !LinkGrants.mayOpenFolder("/") && !LinkGrants.mayOpenFolder("/etc"))
        #expect(!LinkGrants.mayOpenFolder(home + "/Library/Mail") && !LinkGrants.mayOpenFolder(home + "/.ssh"))
        #expect(LinkGrants.mayOpenFolder(home + "/Desktop/showcase"))
    }

    @Test func filesComeInPartsAndOnlyFromAllowedPlaces() throws {
        let root = try folder(["page/index.html", "page/app.js", "page/notes.txt", "page/.env", "other/b.js"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Data("0123456789".utf8).write(to: URL(fileURLWithPath: root + "/page/app.js"))
        func read(_ p: String, _ offset: Int = 0, _ length: Int = 100, roots: [String], granted: Set<String> = []) -> LinkedData {
            let u = URL(fileURLWithPath: root + "/" + p)
            return Daemon.linkedFile(u, request: LinkedRequest(address: u.absoluteString, offset: offset, length: length), roots: roots, granted: granted)
        }
        let part = read("page/app.js", 4, 3, roots: [root])
        #expect(part.status == 200 && part.total == 10 && part.offset == 4 && Data(base64Encoded: part.data) == Data("456".utf8))
        #expect(part.mediaType.hasPrefix("text/javascript"))
        #expect(read("page/app.js", 50, 3, roots: [root]).data.isEmpty)
        #expect(read("page", roots: [root]).mediaType.hasPrefix("text/html"))
        #expect(read("page/none.js", roots: [root]).status == 404)
        #expect(read("page/.env", roots: [root]).status == 403)
        // A linked page outside the agent's folders brings its scripts, not everything near it.
        let page: Set<String> = [root + "/page/index.html"]
        #expect(read("page/app.js", roots: Array(page), granted: page).status == 200)
        #expect(read("page/notes.txt", roots: Array(page), granted: page).status == 403)
        #expect(read("other/b.js", roots: Array(page), granted: page).status == 403)
    }

    @Test func bigPicturesAreScaledAndOpaqueOnesBecomeJPEG() throws {
        let root = try folder(["a.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        func picture(_ name: String, clear: Bool) throws -> URL {
            let ctx = try #require(CGContext(data: nil, width: 1200, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: clear ? 600 : 1200, height: 600))
            let u = URL(fileURLWithPath: root + "/" + name)
            let dest = try #require(CGImageDestinationCreateWithURL(u as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
            #expect(CGImageDestinationFinalize(dest))
            return u
        }
        for (name, clear, type) in [("solid.png", false, "image/jpeg"), ("clear.png", true, "image/png")] {
            let small = try #require(ScaledPictures.shared.scaled(try picture(name, clear: clear), roots: [root], maxPixels: 300))
            #expect(small.mediaType == type)
            let source = try #require(CGImageSourceCreateWithData(small.data as CFData, nil)), image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == 300 && image.height == 150)
        }
        #expect(ScaledPictures.shared.scaled(URL(fileURLWithPath: root + "/a.txt"), roots: [root], maxPixels: 300) == nil)
        #expect(ScaledPictures.shared.scaled(URL(fileURLWithPath: root + "/solid.png"), roots: ["/nowhere"], maxPixels: 200) == nil)
    }

    @Test func onlyLoopbackAddressesAreLocal() {
        for a in ["http://localhost:3000", "http://127.0.0.1", "http://[::1]:80/", "https://app.localhost/x"] { #expect(URL(string: a).map(LinkedRequest.isLocal) == true, "\(a)") }
        for a in ["http://localhost.evil.com", "http://192.168.1.2", "ftp://localhost", "file:///localhost", "http://127.0.0.1.nip.io"] {
            #expect(URL(string: a).map(LinkedRequest.isLocal) == false, "\(a)")
        }
    }
}

/// Over the socket, as the apps ask.
@Suite(.serialized) struct LinksDaemonTests {
    @Test func aPhoneFollowsALinkAndLoadsThePage() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ld\(UInt32.random(in: 0..<1_000_000))").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir.appending(path: "shots"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let page = dir.appending(path: "gallery.html").path
        try Data(#"<img src="shots/a.js">"#.utf8).write(to: URL(fileURLWithPath: page))
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })
        try big.write(to: dir.appending(path: "shots/a.js"))

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl))
        var n = 0
        func reply(_ c: Command) -> (ok: Bool, error: String?, payload: String?) {
            n += 1
            let id = "r\(n)"
            ctl.send(c, id: id)
            let e = ctl.waitEvent { if case .reply(id, _, _, _) = $0 { return true }; return false }
            guard case .reply(_, let ok, let error, let p)? = e else { return (false, "no answer", nil) }
            return (ok, error, p)
        }
        func decode<T: Decodable>(_ t: T.Type, _ c: Command) throws -> T {
            try JoinerWire.decoder.decode(t, from: Data((reply(c).payload ?? "").utf8))
        }

        let target = try decode(LinkTarget.self, .resolveLink(sessionID: s.id, tap: LinkTap(rows: ["open \(page)"], row: 0, offset: 12)))
        #expect(target.kind == .file && target.path == page)
        #expect(reply(.resolveLink(sessionID: s.id, tap: LinkTap(rows: ["nothing here"], row: 0, offset: 2))).payload == "null")
        #expect(try decode([AgentLink].self, .listLinks(sessionID: s.id)).isEmpty)
        #expect(try decode(LinkedFolder.self, .listLinkedFolder(sessionID: s.id, path: dir.path)).entries.map(\.name) == ["shots", "gallery.html"])
        #expect(!reply(.listLinkedFolder(sessionID: s.id, path: NSHomeDirectory())).ok)

        var got = Data()
        let address = dir.appending(path: "shots/a.js").absoluteString
        repeat {
            let part = try decode(LinkedData.self, .readLinked(sessionID: s.id, request: LinkedRequest(address: address, offset: got.count)))
            let bytes = try #require(Data(base64Encoded: part.data))
            #expect(part.status == 200 && part.total == big.count && !bytes.isEmpty)
            got += bytes
            if bytes.isEmpty { break }
        } while got.count < big.count
        #expect(got == big)

        // A server the agent never linked, and one that isn't on this computer.
        #expect(!reply(.readLinked(sessionID: s.id, request: LinkedRequest(address: "http://localhost:9/"))).ok)
        #expect(!reply(.readLinked(sessionID: s.id, request: LinkedRequest(address: "https://example.com/"))).ok)
        #expect(reply(.resolveLink(sessionID: s.id, tap: LinkTap(address: "http://localhost:9/"))).ok)
        #expect(!reply(.readLinked(sessionID: s.id, request: LinkedRequest(address: "http://localhost:9/"))).ok)
    }
}

/// Run by hand with JOINER_REAL_ROLLOUT=<codex rollout or Claude transcript> and JOINER_REAL_BASE=<folder>.
@Suite struct RealLinks {
    static var file: String? { ProcessInfo.processInfo.environment["JOINER_REAL_ROLLOUT"] }
    @Test(.enabled(if: file != nil)) func real() throws {
        let lines = try String(contentsOfFile: Self.file ?? "", encoding: .utf8).split(separator: "\n")
        var texts: [String] = []
        for l in lines {
            guard let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any], let p = o["payload"] as? [String: Any],
                  p["type"] as? String == "message", p["role"] as? String == "assistant", let c = p["content"] as? [[String: Any]] else { continue }
            texts.append(c.compactMap { $0["text"] as? String }.joined(separator: "\n"))
        }
        let links = texts.enumerated().flatMap { LinkIndex.links(inText: $1, at: Date(timeIntervalSince1970: Double($0))) }
        let r = LinkResolver(bases: [ProcessInfo.processInfo.environment["JOINER_REAL_BASE"] ?? "/"])
        let start = Date()
        for row in ["  Review all 25 full-resolution screenshots", "Open the full-resolution screenshot gallery"] {
            print("REAL", row, "->", r.resolve(LinkTap(rows: ["", row, ""], row: 1, offset: 12), links: links)?.path ?? "nil")
        }
        print("REAL two taps took", Date().timeIntervalSince(start))
        for l in r.list(links).prefix(12) { print("REAL list", l.target.kind, l.target.title ?? "-", l.id) }
    }
}
