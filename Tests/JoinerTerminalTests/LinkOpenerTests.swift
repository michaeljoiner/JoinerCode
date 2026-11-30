import Foundation
import Testing
@testable import JoinerTerminal

private let base = "/work/app"
private let files: Set<String> = ["/work/app/Sources/Foo.swift", "/work/app/README.md", "/work/app/odd:name.txt",
                                  "/work/app/Sources", "/tmp/shot.png"]
private func resolve(_ s: String) -> LinkOpener.Target? {
    LinkOpener.resolve(s, base: base, exists: { files.contains($0) })
}

@Test func webLinksOpenAsIs() {
    #expect(resolve("https://example.com/a?b=1")?.url.absoluteString == "https://example.com/a?b=1")
    #expect(resolve("mailto:me@example.com")?.url.scheme == "mailto")
}

@Test func relativePathsResolveAgainstTheAgentFolder() {
    #expect(resolve("Sources/Foo.swift")?.url.path == "/work/app/Sources/Foo.swift")
    #expect(resolve("./README.md")?.url.path == "/work/app/README.md")
    #expect(resolve("Sources/../README.md")?.url.path == "/work/app/README.md")
    #expect(resolve("Sources")?.url.path == "/work/app/Sources")
}

@Test func lineAndColumnAreSplitOff() {
    let t = resolve("Sources/Foo.swift:42:7")
    #expect(t?.url.path == "/work/app/Sources/Foo.swift")
    #expect(t?.line == 42 && t?.column == 7)
    #expect(resolve("Sources/Foo.swift:42")?.line == 42)
    #expect(resolve("Sources/Foo.swift:42:")?.line == 42)
    #expect(resolve("README.md#L10-L20")?.line == 10)
}

@Test func absoluteAndFileURLs() {
    #expect(resolve("/tmp/shot.png")?.url.path == "/tmp/shot.png")
    #expect(resolve("file:///tmp/shot.png")?.url.path == "/tmp/shot.png")
    #expect(resolve("`Sources/Foo.swift`")?.url.path == "/work/app/Sources/Foo.swift")
}

@Test func colonInARealFileNameStillOpens() {
    #expect(resolve("odd:name.txt")?.url.path == "/work/app/odd:name.txt")
}

@Test func missingPathsAndNoBaseGiveNil() {
    #expect(resolve("Sources/Missing.swift:3") == nil)
    #expect(LinkOpener.resolve("README.md", base: nil, exists: { _ in true }) == nil)
    #expect(resolve("") == nil)
}

@Test func looseWordsTrimPunctuationAndFindBareNames() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "jc-links-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let duo = root.appending(path: "marketing/youtube/duo")
    try FileManager.default.createDirectory(at: duo, withIntermediateDirectories: true)
    try Data().write(to: duo.appending(path: "thumb_a_1280x720.jpg"))
    try FileManager.default.createDirectory(at: root.appending(path: "node_modules/x"), withIntermediateDirectories: true)
    try Data().write(to: root.appending(path: "node_modules/x/dupe.js"))
    let base = root.path

    #expect(LinkOpener.resolveLoose("marketing/youtube/duo/", base: base)?.url.lastPathComponent == "duo")
    #expect(LinkOpener.resolveLoose("marketing/youtube/duo/.", base: base)?.url.lastPathComponent == "duo")
    #expect(LinkOpener.resolveLoose("thumb_a_1280x720.jpg", base: base)?.url.path.hasSuffix("duo/thumb_a_1280x720.jpg") == true)
    #expect(LinkOpener.resolveLoose("thumb_a_1280x720.jpg:3", base: base)?.line == 3)
    #expect(LinkOpener.resolveLoose("dupe.js", base: base) == nil)          // only inside a skipped folder
    #expect(LinkOpener.resolveLoose("hello", base: base) == nil)            // a plain word
    #expect(LinkOpener.resolveLoose("missing.png", base: base) == nil)

    try Data().write(to: root.appending(path: "marketing/thumb_a_1280x720.jpg"))
    #expect(LinkOpener.resolveLoose("thumb_a_1280x720.jpg", base: base) == nil)  // two matches: don't guess
}
