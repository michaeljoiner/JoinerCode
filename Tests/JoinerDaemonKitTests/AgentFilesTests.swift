import Foundation
import Testing
@testable import JoinerDaemonKit
import JoinerProtocol

/// The Files list a phone shows for an agent, and the wider file previews behind it.
struct AgentFilesTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "af\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    @Test func listsDocumentsChangedWhileTheAgentRanAndWhatItWrote() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appending(path: "node_modules/x"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appending(path: "docs"), withIntermediateDirectories: true)
        let started = Date()
        try Data("<p>plan</p>".utf8).write(to: dir.appending(path: "docs/plan.html"))
        try Data("x".utf8).write(to: dir.appending(path: "node_modules/x/readme.md"))
        try Data("let a = 1".utf8).write(to: dir.appending(path: "main.swift"))     // code: in Changes, not here
        try Data("{}".utf8).write(to: dir.appending(path: "package-lock.json"))
        try Data("old".utf8).write(to: dir.appending(path: "old.md"))
        try fm.setAttributes([.modificationDate: started.addingTimeInterval(-3600)], ofItemAtPath: dir.appending(path: "old.md").path)
        try Data("k".utf8).write(to: dir.appending(path: "secret-token.txt"))
        let written = dir.appending(path: "main.swift").path

        let files = Daemon.agentFiles(written: [written: Date()], scan: [dir.path], since: started.addingTimeInterval(-1))
        let names = Set(files.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        #expect(names == ["plan.html", "main.swift"])
        #expect(files.first { $0.path.hasSuffix("plan.html") }?.kind == .html)
        #expect(files.first { $0.path.hasSuffix("main.swift") }?.written == true)
    }

    @Test func readsTheWrittenPathFromAPayloadTooBigToParse() {
        let raw = Data(#"{"session_id":"x","tool_name":"Write","tool_input":{"file_path":"\/Users\/o\/Desktop\/réport.html","content":"<html>... cut"#.utf8)
        #expect(Daemon.writtenPath(rawHook: raw) == "/Users/o/Desktop/réport.html")
        #expect(Daemon.writtenPath(rawHook: Data(#"{"tool_name":"Read","tool_input":{"file_path":"/a"#.utf8)) == nil)
    }

    @Test func pagesBringTheirOwnStylesAndScripts() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("body{color:red}".utf8).write(to: dir.appending(path: "style.css"))
        try Data("window.ok=1".utf8).write(to: dir.appending(path: "app.js"))
        let html = #"<head><link rel="stylesheet" href="style.css"><link href="https://cdn.x/y.css" rel="stylesheet"></head><script src="app.js"></script>"#
        let out = Daemon.inlineLocalAssets(html, folder: dir, roots: [dir.path])
        #expect(out.contains("<style>\nbody{color:red}\n</style>"))
        #expect(out.contains("<script>\nwindow.ok=1\n</script>"))
        #expect(out.contains("https://cdn.x/y.css"))
    }

    @Test func filesWithNoKnownExtensionGoAsTextOrData() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("plain notes".utf8).write(to: dir.appending(path: "NOTES"))
        try Data([0, 1, 2, 3]).write(to: dir.appending(path: "blob.bin"))
        try Data("PK".utf8).write(to: dir.appending(path: "plan.docx"))
        let roots = [dir.path]
        #expect(try Daemon.buildPreview(dir.appending(path: "NOTES").path, base: dir.path, roots: roots).get().kind == .text)
        let blob = try Daemon.buildPreview(dir.appending(path: "blob.bin").path, base: dir.path, roots: roots).get()
        #expect(blob.kind == .file && blob.data == Data([0, 1, 2, 3]).base64EncodedString())
        #expect(try Daemon.buildPreview(dir.appending(path: "plan.docx").path, base: dir.path, roots: roots).get().kind == .file)
    }
}
