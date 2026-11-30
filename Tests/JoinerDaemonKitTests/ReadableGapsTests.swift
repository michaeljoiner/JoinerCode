import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic transcripts only; nothing here is copied from a real conversation.

private func j(_ obj: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}
private func user(_ uuid: String, _ text: String) -> Data {
    j(["type": "user", "uuid": uuid, "timestamp": "2026-10-19T10:00:00.000Z", "message": ["role": "user", "content": text]])
}
private func agentTool(_ uuid: String, _ id: String, _ command: String) -> Data {
    j(["type": "assistant", "uuid": uuid, "timestamp": "2026-10-19T10:00:01.000Z", "message": ["role": "assistant", "content": [
        ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": command]]]]])
}
private func result(_ uuid: String, _ id: String, _ output: String) -> Data {
    j(["type": "user", "uuid": uuid, "timestamp": "2026-10-19T10:00:02.000Z", "message": ["role": "user", "content": [
        ["type": "tool_result", "tool_use_id": id, "content": output, "is_error": false]]]])
}
private func agentText(_ uuid: String, _ text: String) -> Data {
    j(["type": "assistant", "uuid": uuid, "timestamp": "2026-10-19T10:00:03.000Z",
       "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
}
private func tempDir(_ tag: String) throws -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "\(tag)\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@Suite struct ReadableConfigDirTests {
    @Test func inheritsClaudeConfigDir() {
        #expect(ReadableHub(environment: ["CLAUDE_CONFIG_DIR": "/Users/me/.claude-3"]).defaultConfigDir == "/Users/me/.claude-3")
        #expect(ReadableHub(environment: ["CLAUDE_CONFIG_DIR": ""]).defaultConfigDir == nil)
        #expect(ReadableHub(environment: [:]).defaultConfigDir == nil)
    }

    /// A session without an account dir finds its transcript under the inherited config dir, not `~/.claude`.
    @Test func findsTranscriptUnderInheritedDir() throws {
        let dir = try tempDir("rcd")
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appending(path: "projects/-tmp-proj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "c-1.jsonl"))
        let hub = ReadableHub(environment: ["CLAUDE_CONFIG_DIR": dir.path])
        let p = Daemon.claudeTranscriptPath(configDir: nil, cwd: "/tmp/proj", conversationID: "c-1",
                                            defaultConfigDir: hub.defaultConfigDir)
        #expect(p == folder.appending(path: "c-1.jsonl").path)
        // An account's own dir still wins.
        let other = Daemon.claudeTranscriptPath(configDir: "/nowhere", cwd: "/tmp/proj", conversationID: "c-1",
                                                defaultConfigDir: hub.defaultConfigDir)
        #expect(other?.hasPrefix("/nowhere/projects/") == true)
    }
}

@Suite struct ReadableChunkBoundaryTests {
    /// Every exchange is a command whose result is the next line. With 1 KB chunks, many calls sit at
    /// the end of a chunk with their result in the next one; paging back must still show every output.
    @Test func toolResultsAcrossChunkBoundaries() throws {
        let dir = try tempDir("rcb")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        var data = Data()
        for i in 0..<80 {
            data.append(user("u\(i)", "question \(i)")); data.append(0x0A)
            data.append(agentTool("a\(i)", "t\(i)", "echo \(i)")); data.append(0x0A)
            data.append(result("r\(i)", "t\(i)", "out \(i)")); data.append(0x0A)
            data.append(agentText("x\(i)", "answer \(i)")); data.append(0x0A)
        }
        try data.write(to: file)
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.windowSize = 1500
        src.chunkSize = 1000
        src.refresh()
        var all = src.page(after: nil).turns
        var before = try #require(all.first).id
        for _ in 0..<200 {
            let p = src.earlier(before: before, limit: 5)
            all = p.turns + all
            guard let f = p.turns.first, p.hasEarlier == true else { break }
            before = f.id
        }
        let tools = all.filter { $0.kind == .tool }
        #expect(tools.count == 80)
        for (i, t) in tools.enumerated() {
            #expect(t.call?.output == "out \(i)", "tool \(i) has no output")
        }
        // The lookahead adds no turns of its own and doesn't merge text across the boundary.
        #expect(all.filter { $0.kind == .agent }.map(\.text) == (0..<80).map { "answer \($0)" })
    }
}
