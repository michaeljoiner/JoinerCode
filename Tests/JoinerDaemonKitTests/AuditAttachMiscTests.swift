import Foundation
import Darwin
import Testing
@testable import JoinerDaemonKit

@Suite struct AuditAttachPreviewTests {
    private func resolved(_ u: URL) -> String { u.standardizedFileURL.resolvingSymlinksInPath().path }

    private func makeDirs() throws -> (a: URL, b: URL, cleanup: () -> Void) {
        let base = FileManager.default.temporaryDirectory.appending(path: "auditfp\(UInt32.random(in: 0..<1_000_000))")
        let a = base.appending(path: "session"), b = base.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        return (a, b, { try? FileManager.default.removeItem(at: base) })
    }

    @Test func imageInlinerResolvesSymlinksBeforeTheCheck() throws {
        let (a, b, cleanup) = try makeDirs()
        defer { cleanup() }
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        try png.write(to: a.appending(path: "ok.png"))
        try png.write(to: b.appending(path: "secret.png"))
        try FileManager.default.createSymbolicLink(at: a.appending(path: "pic.png"), withDestinationURL: b.appending(path: "secret.png"))
        let roots = [resolved(a)]
        let out = Daemon.inlineLocalImages(#"<img src="pic.png"><img src="ok.png">"#, folder: a, roots: roots)
        #expect(out.contains(#"src="pic.png""#), "a link out of the session's folders must not be inlined")
        #expect(out.contains("src=\"data:image/png;base64,"))
        #expect(!out.contains(#"src="ok.png""#))
    }

    @Test func previewsStayInsideTheSessionsFolders() throws {
        let (a, b, cleanup) = try makeDirs()
        defer { cleanup() }
        try Data("# hi".utf8).write(to: a.appending(path: "report.md"))
        try Data("# away".utf8).write(to: b.appending(path: "other.md"))
        try FileManager.default.createSymbolicLink(at: a.appending(path: "link.md"), withDestinationURL: b.appending(path: "other.md"))
        let roots = [resolved(a)]
        #expect((try? Daemon.buildPreview("report.md", base: a.path, roots: roots).get())?.text == "# hi")
        #expect((try? Daemon.buildPreview(b.appending(path: "other.md").path, base: a.path, roots: roots).get()) == nil)
        #expect((try? Daemon.buildPreview("link.md", base: a.path, roots: roots).get()) == nil)

        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath()
        let homeRoots = [home.path]
        #expect(Daemon.previewAllowed(home.appending(path: "Websites/x/README.md"), roots: homeRoots))
        #expect(!Daemon.previewAllowed(home.appending(path: ".config/gh/hosts.md"), roots: homeRoots))
        #expect(!Daemon.previewAllowed(home.appending(path: "Library/Application Support/JoinerCode/devices.txt"), roots: homeRoots))
        #expect(!Daemon.previewAllowed(URL(fileURLWithPath: "/etc/hosts.txt"), roots: Daemon.previewRoots([a.path])))
        #expect(Daemon.previewRoots([nil, ""]) == Daemon.previewTempRoots)
    }
}

@Suite struct AuditAttachProcessTests {
    @Test func residentBytesWalksTheRootsDescendants() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["5"]
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        #expect(ProcessStats.children(of: getpid()).contains(p.processIdentifier))
        let rss = ProcessStats.residentBytes(roots: [getpid(), p.processIdentifier])
        #expect((rss[getpid()] ?? 0) > (rss[p.processIdentifier] ?? 0))
        #expect((rss[p.processIdentifier] ?? 0) > 0)
    }

    @Test func loginPATHTakesTheLastPathLine() {
        #expect(LoginEnvironment.parsePATH(Data("Welcome!\n/opt/homebrew/bin:/usr/bin \n".utf8)) == "/opt/homebrew/bin:/usr/bin")
        #expect(LoginEnvironment.parsePATH(Data("no path here\n".utf8)) == nil)
    }

    @Test func sideQuestionsAreReadOnlyAndCapped() {
        let a = Daemon.sideQuestionArguments(claudeID: "abc", question: "why?")
        #expect(a.contains("--no-session-persistence"))
        #expect(a.contains("--strict-mcp-config"))
        if let i = a.firstIndex(of: "--tools") { #expect(a[i + 1] == "Read,Grep,Glob") } else { Issue.record("no --tools") }
        #expect(a.last == "why?")
        let slots = SideQuestionSlots(limit: 2)
        #expect(slots.take() && slots.take())
        #expect(!slots.take())
        slots.release()
        #expect(slots.take())
    }
}
