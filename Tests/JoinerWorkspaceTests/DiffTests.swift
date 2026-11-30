import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

@Suite struct DiffTests {
    @Test func numstatParsing() {
        let text = "3\t1\tsrc/a.swift\0-\t-\timg.png\0" + "0\t0\t\0old name.txt\0new name.txt\0" + "5\t0\tz.txt\0"
        let e = GitDiff.parseNumstat(text)
        #expect(e.count == 4)
        #expect(e[0] == .init(path: "src/a.swift", oldPath: nil, insertions: 3, deletions: 1, binary: false))
        #expect(e[1].binary && e[1].path == "img.png")
        #expect(e[2].oldPath == "old name.txt" && e[2].path == "new name.txt")
        #expect(e[3].insertions == 5)
    }

    @Test func nameStatusParsing() {
        let k = GitDiff.parseNameStatus("A\0a\0M\0b\0D\0c\0R100\0old\0new\0")
        #expect(k["a"] == .added && k["b"] == .modified && k["c"] == .deleted && k["new"] == .renamed)
    }

    @Test func capTruncates() {
        let big = Data(repeating: 0x61, count: 500)
        let s = GitDiff.cap(big + Data("\n".utf8) + big, limit: 600)
        #expect(s.contains("truncated"))
    }

    @Test func realRepoChanges() async throws {
        let root = await makeRepo()
        let diff = GitDiff(git: Git(runner: realRunner))
        write(root + "/a.txt", "one\ntwo\nthree\n")                  // modified, +1
        write(root + "/b.txt", "x\ny\n")                             // untracked, +2
        FileManager.default.createFile(atPath: root + "/bin.dat", contents: Data([0, 1, 2]))
        FileManager.default.createFile(atPath: root + "/big.txt", contents: Data(repeating: 0x61, count: 1_100_000))
        await sh(root, "mv", "a.txt", "renamed.txt")
        write(root + "/renamed.txt", "one\ntwo\nthree\n")
        let changes = try await diff.list(cwd: root, base: nil)
        let by = Dictionary(uniqueKeysWithValues: changes.map { ($0.path, $0) })
        #expect(by["b.txt"]?.kind == .added && by["b.txt"]?.insertions == 2)
        #expect(by["bin.dat"]?.binary == true)
        #expect(by["big.txt"]?.binary == true)
        #expect(by["renamed.txt"]?.kind == .renamed && by["renamed.txt"]?.oldPath == "a.txt")
        #expect(by["renamed.txt"]?.insertions == 1)
        let sum = try #require(await diff.summary(cwd: root, base: nil))
        #expect(sum.filesChanged == changes.count)

        let d = try await diff.fileDiff(cwd: root, base: nil, path: "b.txt")
        #expect(d.contains("+x"))
        await #expect(throws: WorkspaceError.self) { try await diff.fileDiff(cwd: root, base: nil, path: "../etc/passwd") }
    }

    @Test func trackedFileDiff() async throws {
        let root = await makeRepo()
        write(root + "/a.txt", "one\nTWO\n")
        let d = try await GitDiff(git: Git(runner: realRunner)).fileDiff(cwd: root, base: "HEAD", path: "a.txt")
        #expect(d.contains("-two") && d.contains("+TWO"))
    }
}
