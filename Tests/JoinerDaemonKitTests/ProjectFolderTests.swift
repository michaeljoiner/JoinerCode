import Foundation
import Testing
@testable import JoinerDaemonKit
import JoinerProtocol

private func ask(_ c: TestClient, _ cmd: Command, id: String) -> (ok: Bool, error: String?, payload: String?)? {
    c.send(cmd, id: id)
    var out: (Bool, String?, String?)?
    _ = c.waitEvent { e in
        if case .reply(let rid, let ok, let err, let payload) = e, rid == id { out = (ok, err, payload); return true }
        return false
    }
    return out
}

@Suite struct ProjectFolderTests {
    @Test func listsHomeAndRefusesOutside() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let start = try #require(ask(c, .listFolders(path: nil), id: "l1"))
        #expect(start.ok)
        let listing = try JSONDecoder().decode(FolderListing.self, from: Data(try #require(start.payload).utf8))
        #expect(listing.shortcuts.first?.name == "Home")
        let home = try #require(ask(c, .listFolders(path: NSHomeDirectory()), id: "l2"))
        let inHome = try JSONDecoder().decode(FolderListing.self, from: Data(try #require(home.payload).utf8))
        #expect(inHome.parent == nil)
        #expect(!inHome.folders.contains { $0.name.hasPrefix(".") || $0.name == "Library" })
        let outside = try #require(ask(c, .listFolders(path: "/etc"), id: "l3"))
        #expect(!outside.ok)
        let escape = try #require(ask(c, .listFolders(path: NSHomeDirectory() + "/../.."), id: "l4"))
        #expect(!escape.ok)
    }

    @Test func addsAFolderOnceAndRefusesOutsideHome() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        // This repository: a folder in home that exists.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let first = try #require(ask(c, .addProject(path: repo, create: false), id: "a1"))
        #expect(first.ok)
        let p1 = try JoinerWire.decoder.decode(Project.self, from: Data(try #require(first.payload).utf8))
        #expect(p1.name == "JoinerCode" && p1.kind == .ios)
        let again = try #require(ask(c, .addProject(path: repo, create: false), id: "a2"))
        let p2 = try JoinerWire.decoder.decode(Project.self, from: Data(try #require(again.payload).utf8))
        #expect(p2.id == p1.id)
        #expect(try #require(ask(c, .addProject(path: "/tmp/nope", create: true), id: "a3")).ok == false)
        #expect(try #require(ask(c, .addProject(path: NSHomeDirectory(), create: false), id: "a4")).ok == false)
    }
}

@Suite struct FilePreviewTests {
    @Test func pagesComeWithTheirPicturesAndSecretsStayHome() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "fp\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir.appending(path: "cards"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dir.appending(path: "cards/a.png"))
        try Data(#"<html><img src="cards/a.png"><img src="https://x.y/b.png"></html>"#.utf8).write(to: dir.appending(path: "review.html"))
        try Data("# Report\nAll good.".utf8).write(to: dir.appending(path: "report.md"))
        try Data("k".utf8).write(to: dir.appending(path: "api-token.txt"))

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let c = try TestClient(path: path)
        let s = try #require(startSession(c))

        c.send(.readFile(sessionID: s.id, path: dir.appending(path: "review.html").path), id: "r1")
        var page: FilePreview?
        _ = c.waitEvent { e in
            if case .reply("r1", let ok, let err, let p) = e {
                if !ok { Issue.record("refused: \(err ?? "")") }
                page = p.flatMap { try? JSONDecoder().decode(FilePreview.self, from: Data($0.utf8)) }; return true
            }
            return false
        }
        let html = try #require(page)
        #expect(html.kind == .html)
        #expect(html.text?.contains("src=\"data:image/png;base64,") == true)
        #expect(html.text?.contains("https://x.y/b.png") == true)

        c.send(.readFile(sessionID: s.id, path: dir.appending(path: "report.md").path), id: "r2")
        var md: FilePreview?
        _ = c.waitEvent { e in
            if case .reply("r2", true, _, let p?) = e { md = try? JSONDecoder().decode(FilePreview.self, from: Data(p.utf8)); return true }
            return false
        }
        #expect(md?.kind == .markdown && md?.text == "# Report\nAll good.")

        for (id, bad) in [("r3", dir.appending(path: "api-token.txt").path), ("r4", "/etc/hosts"), ("r5", dir.appending(path: "review.exe").path)] {
            c.send(.readFile(sessionID: s.id, path: bad), id: id)
            var refused = false
            _ = c.waitEvent { e in if case .reply(id, let ok, _, _) = e { refused = !ok; return true }; return false }
            #expect(refused, "\(bad)")
        }
    }
}
