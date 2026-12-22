import Foundation
import Testing
import JoinerProtocol
@testable import JoinerAppDev

@Suite struct AgentMoveTests {
    static let talk = "87623efa-93fc-4163-abb2-8b9abe7b5d3d"

    @discardableResult
    private func git(_ dir: URL, _ words: String...) async throws -> String {
        let r = try await RemoteCommand.run(["/usr/bin/git", "-C", dir.path, "-c", "user.name=t", "-c", "user.email=t@localhost"] + words, timeout: .seconds(30))
        #expect(r.exitCode == 0, "\(words): \(r.stderrText)")
        return r.stdoutText
    }

    /// A project with a commit, a staged change, an unstaged one, a deletion, untracked files and secrets.
    private func project(in home: URL) async throws -> (root: URL, transcript: URL) {
        let root = home.appending(path: "work/My App")
        try FileManager.default.createDirectory(at: root.appending(path: "ios"), withIntermediateDirectories: true)
        func put(_ p: String, _ t: String) throws { try Data(t.utf8).write(to: root.appending(path: p)) }
        try await git(root, "init", "-q", "-b", "feature/x")
        try put("a.txt", "one\n"); try put("b.txt", "two\n"); try put("gone.txt", "x\n"); try put("ios/Main.swift", "let a = 1\n")
        try put(".gitignore", "ignored/\n"); try put("release.keystore", "committed\n")
        try await git(root, "add", "-A"); try await git(root, "commit", "-qm", "first")
        try await git(root, "remote", "add", "origin", "git@example.com:me/app.git")
        try put("a.txt", "staged\n"); try await git(root, "add", "a.txt")
        try put("b.txt", "unstaged\n"); try put("ios/New.swift", "let n = 2\n")
        try FileManager.default.removeItem(at: root.appending(path: "gone.txt"))
        try put(".env", "TOKEN=1\n"); try put(".env.example", "TOKEN=\n"); try put("AuthKey.p8", "k\n")
        try FileManager.default.createDirectory(at: root.appending(path: "ignored"), withIntermediateDirectories: true)
        try put("ignored/big.bin", "zzz")
        let t = home.appending(path: "talk/\(Self.talk).jsonl")
        try FileManager.default.createDirectory(at: t.deletingLastPathComponent().appending(path: Self.talk + "/subagents"), withIntermediateDirectories: true)
        let p = root.path
        try Data("""
        {"type":"user","cwd":"\(p)/ios","message":{"content":"look at \(p)/a.txt, not \(p)2"}}
        {"type":"assistant","cwd":"\(p)","message":{"content":[{"type":"thinking","thinking":"\(p)/a.txt","signature":"s"}]}}

        """.utf8).write(to: t)
        try Data("{\"cwd\":\"\(p)\"}\n".utf8).write(to: t.deletingLastPathComponent().appending(path: Self.talk + "/subagents/x.jsonl"))
        return (root, t)
    }

    @Test func movesWorkAndConversationAndCanBeTakenBack() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let (root, transcript) = try await project(in: mac.home)
        let before = try await git(root, "status", "--porcelain")
        let objects = try await git(root, "count-objects", "-v")
        let talkBefore = try Data(contentsOf: transcript)
        let moves = AgentMoves(service: try mac.service())
        let source = AgentMoves.Source(sessionID: "s1", title: "Worker", cwd: root.path + "/ios", conversationID: Self.talk, transcript: transcript)
        let stopped = Flag()
        let out = try await moves.move(source, to: "MINI") { stopped.set() }
        #expect(stopped.isSet)

        let dest = mac.home.appending(path: "JoinerMoved/" + out.move.name)
        #expect(out.move.cwd == dest.path + "/ios")
        #expect(Set(out.work.leftOut) == [".env", "AuthKey.p8"])
        #expect(out.work.committedSecrets == ["release.keystore"])
        func text(_ p: String) -> String? { try? String(contentsOf: dest.appending(path: p), encoding: .utf8) }
        #expect(text("a.txt") == "staged\n" && text("b.txt") == "unstaged\n" && text("ios/New.swift") == "let n = 2\n" && text(".env.example") == "TOKEN=\n")
        #expect(text("gone.txt") == nil && text(".env") == nil && text("AuthKey.p8") == nil && text("ignored/big.bin") == nil)
        // The commit and branch are the same, and the work is uncommitted there too.
        #expect(try await git(dest, "rev-parse", "HEAD", "--abbrev-ref", "HEAD") == git(root, "rev-parse", "HEAD", "--abbrev-ref", "HEAD"))
        #expect(try await git(dest, "status", "--porcelain").split(separator: "\n").map { $0.suffix(from: $0.index($0.startIndex, offsetBy: 3)) }.sorted()
                == [".env.example", "a.txt", "b.txt", "gone.txt", "ios/New.swift"])
        #expect(try await git(dest, "remote", "get-url", "origin") == "git@example.com:me/app.git\n")

        let folder = mac.home.appending(path: ".claude/projects/" + MovePack.claudeFolder(out.move.cwd))
        let lines = try String(contentsOf: folder.appending(path: Self.talk + ".jsonl"), encoding: .utf8).split(separator: "\n")
        #expect(lines.first == "{\"type\":\"user\",\"cwd\":\"\(dest.path)/ios\",\"message\":{\"content\":\"look at \(dest.path)/a.txt, not \(root.path)2\"}}")
        #expect(lines.last?.contains("\"cwd\":\"\(dest.path)\"") == true && lines.last?.contains("\"thinking\":\"\(root.path)/a.txt\"") == true)
        #expect(try String(contentsOf: folder.appending(path: Self.talk + "/subagents/x.jsonl"), encoding: .utf8).contains(dest.path))

        // Nothing here changed: not the files, the index, the object store or the conversation.
        #expect(try await git(root, "status", "--porcelain") == before)
        #expect(try await git(root, "count-objects", "-v") == objects)
        #expect(try Data(contentsOf: transcript) == talkBefore)
        let argv = try moves.resumeArgv(out.move)
        #expect(argv.last?.contains("claude --resume") == true)

        // Work done there stops a cancel.
        try await Task.sleep(for: .milliseconds(1100))
        try Data("new\n".utf8).write(to: dest.appending(path: "there.txt"))
        let e = await #expect(throws: BuildHostError.self) { try await moves.cancel(out.move.id) }
        #expect(e?.message.contains("already worked") == true)
        try FileManager.default.removeItem(at: dest.appending(path: "there.txt"))
        #expect(try await moves.cancel(out.move.id).state == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await moves.all().map(\.state) == [.cancelled])
    }

    @Test func nothingStopsWhenTheOtherComputerCannotTakeIt() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let (root, transcript) = try await project(in: mac.home)
        try mac.tool("claude", "exit 0")
        let moves = AgentMoves(service: try mac.service())
        let stopped = Flag()
        let e = await #expect(throws: BuildHostError.self) {
            try await moves.move(.init(sessionID: "s", title: "W", cwd: root.path, conversationID: Self.talk, transcript: transcript), to: "mini") { stopped.set() }
        }
        #expect(e?.message.contains("Claude Code is not installed on mini") == true)
        #expect(!stopped.isSet)
    }

    @Test func aBigHistoryIsLeftOutWithItsSecrets() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let (root, _) = try await project(in: mac.home)
        var bytes = Data(count: 300_000)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        try bytes.write(to: root.appending(path: "old.bin"))
        try await git(root, "add", "old.bin"); try await git(root, "commit", "-qm", "big")
        try await git(root, "rm", "-q", "old.bin"); try await git(root, "commit", "-qm", "small again")
        let work = mac.home.appending(path: "pack")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let w = try await MovePack.bundle(project: root, into: work, cap: 100_000)
        #expect(w.head == nil && w.bytes < 100_000 && w.committedSecrets.isEmpty)
        #expect(w.leftOut == [".env", "AuthKey.p8", "release.keystore"])
    }

    @Test func pathsAreReplacedWholeOnly() {
        func r(_ s: String) -> String { MovePack.replacePath(s, "/a/app", "/n") }
        #expect(r("/a/app/x /a/app /a/app. \"/a/app\"") == "/n/x /n /n. \"/n\"")
        #expect(r("/a/app2 /a/app-old /a/app.old /z/a/app") == "/a/app2 /a/app-old /a/app.old /z/a/app")
        #expect(r(#"x\n/a/app/y"#) == #"x\n/n/y"#)
        #expect(MovePack.rewrite(line: #"{"p":"\/a\/app\/x"}"#, old: "/a/app", new: "/n") == #"{"p":"/n\/x"}"#)
    }

    @Test func secretNames() {
        for s in [".env", "a/.env.local", "k/AuthKey_1.p8", "id_rsa", "x/keystore.properties", "up.jks", "my-service-account.json", ".claude/settings.local.json"] {
            #expect(MovePack.looksSecret(s), "\(s)")
        }
        for s in [".env.example", "id_rsa.pub", "Environment.swift", "keys.swift", "package.json", "monkey"] { #expect(!MovePack.looksSecret(s), "\(s)") }
    }

    final class Flag: @unchecked Sendable {
        private let l = NSLock(); private var v = false
        func set() { l.withLock { v = true } }
        var isSet: Bool { l.withLock { v } }
    }
}
