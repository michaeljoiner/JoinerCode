import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic transcripts only; nothing here is copied from a real conversation.

private func j(_ obj: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}

private func userText(_ uuid: String, _ text: String) -> Data {
    j(["type": "user", "uuid": uuid, "timestamp": "2026-10-19T10:00:00.000Z", "message": ["role": "user", "content": text]])
}
private func assistant(_ uuid: String, _ blocks: [[String: Any]]) -> Data {
    j(["type": "assistant", "uuid": uuid, "timestamp": "2026-10-19T10:00:01.000Z", "message": ["role": "assistant", "content": blocks]])
}
private func toolResult(_ uuid: String, id: String, _ content: String, error: Bool = false) -> Data {
    j(["type": "user", "uuid": uuid, "message": ["role": "user", "content": [
        ["type": "tool_result", "tool_use_id": id, "content": content, "is_error": error]]]])
}
private func text(_ t: String) -> [String: Any] { ["type": "text", "text": t] }
private func tool(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
    ["type": "tool_use", "id": id, "name": name, "input": input]
}

private func parse(_ lines: [Data]) -> ClaudeTurnParser {
    var p = ClaudeTurnParser()
    for l in lines { p.feed(line: l) }
    return p
}

@Suite struct ReadableParserTests {
    @Test func buildsOwnerAgentAndToolTurns() {
        let p = parse([
            userText("u1", "Add a paywall"),
            assistant("a1", [["type": "thinking", "thinking": "hmm"], text("Looking at it.")]),
            assistant("a2", [text("Found the file.")]),
            assistant("a3", [tool("t1", "Edit", ["file_path": "/repo/Sources/Paywall.swift", "old_string": "a\nb", "new_string": "a\nb\nc\nd"])]),
            toolResult("r1", id: "t1", "ok"),
            assistant("a4", [text("Done.")]),
        ])
        #expect(p.turns.map(\.kind) == [.owner, .tool, .agent, .tool, .agent])
        #expect(p.turns[0].text == "Add a paywall")
        #expect(p.turns[1].tool == "Thinking" && p.turns[1].call?.output == "hmm")
        #expect(p.turns[2].text == "Looking at it.\n\nFound the file.")   // consecutive text merges
        #expect(p.turns[3].text == "Edited Sources/Paywall.swift +4 -2")
        #expect(!p.turns[3].failed)
        #expect(p.turns[4].text == "Done.")
        #expect(p.toolCount == 1)   // thinking isn't a tool call
    }

    /// Slash commands show as events now (see ReadableEventTests); this covers what stays hidden.
    @Test func skipsNoiseSidechainsAndMeta() {
        let p = parse([
            userText("u1", "<command-name>/clear</command-name>"),
            userText("u2", "<local-command-stdout>x</local-command-stdout>"),
            userText("u3", "Real question <system-reminder>secret</system-reminder>"),
            j(["type": "user", "uuid": "u4", "isMeta": true, "message": ["role": "user", "content": "meta"]]),
            j(["type": "assistant", "uuid": "a1", "isSidechain": true, "message": ["role": "assistant", "content": [text("side")]]]),
            j(["type": "summary", "summary": "x"]),
            Data("not json".utf8),
        ])
        #expect(p.turns.map(\.kind) == [.event, .owner])
        #expect(p.turns[0].text == "/clear" && p.turns[0].event?.body == "x")
        #expect(p.turns[1].text == "Real question")
    }

    @Test func toolResultOnlyUserLinesAreNotOwnerMessages() {
        let p = parse([
            assistant("a1", [tool("t1", "Read", ["file_path": "/a/b/c/File.swift"])]),
            toolResult("r1", id: "t1", "contents"),
        ])
        #expect(p.turns.count == 1)
        #expect(p.turns[0].text == "Read c/File.swift")
    }

    @Test func bashSuccessAndFailure() {
        let p = parse([
            assistant("a1", [tool("t1", "Bash", ["command": "swift build"])]),
            toolResult("r1", id: "t1", "Build complete"),
            assistant("a2", [tool("t2", "Bash", ["command": "swift test"])]),
            toolResult("r2", id: "t2", "Exit code 1\nerror: boom\nline2", error: true),
            assistant("a3", [tool("t3", "Bash", ["command": "ls"])]),
            toolResult("r3", id: "t3", "Exit code 2\nnope"),   // failure without is_error
        ])
        #expect(p.turns[0].text == "Ran swift build, passed")
        #expect(p.turns[1].text == "Ran swift test, failed")
        #expect(p.turns[1].failed)
        #expect(p.turns[1].detail?.contains("error: boom") == true)
        #expect(p.turns[2].failed)
    }

    @Test func summaryFormats() {
        func line(_ n: String, _ i: [String: Any]) -> String { ToolSummary.line(name: n, input: i, result: nil) }
        #expect(line("Write", ["file_path": "/x/y/New.swift", "content": "1\n2\n3\n"]) == "Edited y/New.swift +3 -0")
        #expect(line("MultiEdit", ["file_path": "/x/F.swift", "edits": [["old_string": "a", "new_string": "b\nc"], ["old_string": "d", "new_string": ""]]]) == "Edited x/F.swift +2 -2")
        #expect(line("Grep", ["pattern": "TODO"]) == "Searched TODO")
        #expect(line("Glob", ["pattern": "**/*.swift"]) == "Searched **/*.swift")
        #expect(line("WebFetch", ["url": "https://example.com"]) == "Searched the web")
        #expect(line("Task", ["description": "Audit tests"]) == "Ran a subagent: Audit tests")
        #expect(line("Agent", [:]) == "Ran a subagent")
        #expect(line("TodoWrite", [:]) == "Updated the plan")
        #expect(line("mcp__ledger__work_items_list", [:]) == "Used ledger work_items_list")
        #expect(line("Skill", [:]) == "Used Skill")
        let long = String(repeating: "x", count: 100)
        #expect(line("Bash", ["command": long]) == "Ran " + String(repeating: "x", count: 60) + "…")
        #expect(line("Bash", ["command": "echo a\necho b"]) == "Ran echo a")
    }

    @Test func pagesAreUpsertsAndIncludePendingTools() {
        var p = parse([
            userText("u1", "go"),
            assistant("a1", [text("start")]),
            assistant("a2", [tool("t1", "Bash", ["command": "swift build"])]),
            assistant("a3", [tool("t2", "Read", ["file_path": "/a/b.swift"])]),
        ])
        let first = p.page(after: nil)
        #expect(first.turns.count == 4)
        #expect(first.cursor == p.turns.last?.id)
        // t1 is still unfinished, so a page "after" the newest turn still carries it.
        let again = p.page(after: first.cursor)
        #expect(again.turns.map(\.id).contains("t1"))
        p.feed(line: toolResult("r1", id: "t1", "Exit code 1\nbad", error: true))
        p.feed(line: toolResult("r2", id: "t2", "x"))
        let done = p.page(after: first.cursor)
        #expect(done.turns.map(\.id) == [first.cursor!])
        #expect(p.turns.first { $0.id == "t1" }?.failed == true)
        #expect(p.page(after: nil, limit: 2).turns.count == 2)
    }

    @Test func duplicateLinesFromResumeAreSkipped() {
        let p = parse([userText("u1", "hi"), userText("u1", "hi"), assistant("a1", [text("yo")]), assistant("a1", [text("yo")])])
        #expect(p.turns.count == 2)
    }

    @Test func partialLastLineWaitsForTheRest() throws {
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: "/nonexistent",
                                 queue: DispatchQueue(label: "t")) { _ in }
        let line = userText("u1", "hello there")
        let cut = line.count / 2
        src.consume(line.prefix(cut))
        #expect(src.parser.turns.isEmpty)
        var rest = Data(line.suffix(from: line.startIndex + cut))
        rest.append(0x0A)
        rest.append(assistant("a1", [text("hi")]))   // second line still partial
        src.consume(rest)
        #expect(src.parser.turns.map(\.text) == ["hello there"])
        src.consume(Data("\n".utf8))
        #expect(src.parser.turns.map(\.text) == ["hello there", "hi"])
    }

    // A 2x3 PNG: signature plus IHDR, then a few filler bytes (only the header is read).
    private static let tinyPNG: String = {
        var b: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
                          0, 0, 0, 2, 0, 0, 0, 3, 8, 6, 0, 0, 0]
        b += [UInt8](repeating: 0, count: 8)
        return Data(b).base64EncodedString()
    }()
    private func image(_ data: String = tinyPNG) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": data]]
    }

    @Test func pastedAndToolImagesGetIdsThatFindThemAgain() throws {
        let pasted = j(["type": "user", "uuid": "u1", "message": ["role": "user", "content": [
            text("look [Image #1]"), image()]]])
        let shot = j(["type": "user", "uuid": "r1", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "t1", "content": [text("ok"), image()]]]]])
        var p = ClaudeTurnParser()
        p.feed(line: pasted, offset: 0)
        p.feed(line: assistant("a1", [tool("t1", "mcp__joiner__sim_screenshot", ["udid": "X"])]), offset: 500)
        p.feed(line: shot, offset: 900)
        let owner = try #require(p.turns.first)
        let img = try #require(owner.images?.first)
        #expect(img.width == 2 && img.height == 3 && img.mediaType == "image/png")
        #expect(img.id == "0-\(pasted.count)-0")
        let toolImg = try #require(p.turns.last?.images?.first)
        #expect(toolImg.id == "900-\(shot.count)-0")
        let loc = try #require(ClaudeTurnParser.imageLocation(toolImg.id))
        #expect(loc.offset == 900 && loc.length == shot.count)
        #expect(ClaudeTurnParser.image(in: shot, index: loc.index)?.data == Self.tinyPNG)
        #expect(ClaudeTurnParser.image(in: shot, index: 1) == nil)
        #expect(ClaudeTurnParser.imageLocation("../etc") == nil)
        // Without an offset (another harness, a test) images are left out rather than unfindable.
        var q = ClaudeTurnParser()
        q.feed(line: pasted)
        #expect(q.turns.first?.images == nil)
    }

    @Test func imageOnlyMessageIsKept() {
        var p = ClaudeTurnParser()
        p.feed(line: j(["type": "user", "uuid": "u1", "message": ["role": "user", "content": [image()]]]), offset: 0)
        #expect(p.turns.count == 1 && p.turns[0].text.isEmpty && p.turns[0].images?.count == 1)
    }

    @Test func toolCallsCarryInputOutputAndPatch() {
        var p = parse([
            assistant("a1", [tool("t1", "Bash", ["command": "swift build\n--target X", "description": "Build the target"]),
                             tool("t2", "Edit", ["file_path": "/r/a.swift", "old_string": "a\nb\nc", "new_string": "a\nB\nc"])]),
            toolResult("r1", id: "t1", "\u{1B}[1mBuild complete\u{1B}[0m"),
            assistant("a2", [tool("t3", "TodoWrite", ["todos": [["content": "One", "status": "completed"],
                                                               ["content": "Two", "status": "in_progress"]]])]),
        ])
        let bash = p.turns[0].call
        #expect(bash?.input == "swift build\n--target X")
        #expect(bash?.summary == "Build the target")
        #expect(bash?.output == "Build complete")
        let edit = p.turns[1].call
        #expect(edit?.path == "/r/a.swift")
        #expect(edit?.patch?.first?.lines == [" a", "-b", "+B", " c"])
        #expect(p.turns[2].call?.todos?.map(\.status) == [.completed, .inProgress])
        // Claude Code's own patch (real line numbers) replaces the guess.
        p.feed(line: j(["type": "user", "uuid": "r2", "toolUseResult": ["structuredPatch": [
            ["oldStart": 40, "oldLines": 1, "newStart": 40, "newLines": 1, "lines": ["-b", "+B"]]], "agentId": "x"],
            "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t2", "content": "ok"]]]]))
        #expect(p.turns[1].call?.patch == [ReadablePatchHunk(oldStart: 40, newStart: 40, lines: ["-b", "+B"])])
        #expect(p.turns[1].call?.subagentID == nil)   // only Task and Agent calls start subagents
    }

    @Test func patchesSplitIntoHunksWithContext() {
        let old = (1...20).map(String.init).joined(separator: "\n")
        var lines = (1...20).map(String.init)
        lines[1] = "two"; lines[17] = "eighteen"
        let hunks = ToolSummary.patch(old: old, new: lines.joined(separator: "\n"))
        #expect(hunks.count == 2)
        #expect(hunks[0].oldStart == 1 && hunks[0].lines.first == " 1" && hunks[0].lines.contains("+two"))
        #expect(hunks[1].lines.contains("-18") && hunks[1].lines.last == " 20")
        #expect(ToolSummary.patch(old: "", new: "x\ny\n").first?.lines == ["+x", "+y"])
        #expect(ToolSummary.patch(old: "same", new: "same").isEmpty)
        let big = (0..<(ToolSummary.maxPatchLines + 100)).map { "l\($0)" }.joined(separator: "\n")
        #expect(ToolSummary.patch(old: "", new: big).reduce(0) { $0 + $1.lines.count } == ToolSummary.maxPatchLines)
    }

    @Test func jpegSizeComesFromItsFrameHeader() {
        // SOI, an APP0 segment, then SOF0 with height 480 and width 640.
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46,
                             0xFF, 0xC0, 0x00, 0x11, 0x08, 0x01, 0xE0, 0x02, 0x80, 0x03, 0x01, 0x22, 0x00]
        let size = ClaudeTurnParser.imageSize(base64: Data(jpeg).base64EncodedString())
        #expect(size?.0 == 640 && size?.1 == 480)
        #expect(ClaudeTurnParser.imageSize(base64: "AAAA") == nil)
    }

    @Test func otherToolsListTheirArguments() {
        let c = ToolSummary.call(name: "mcp__joiner__sim_tap", input: ["udid": "X", "x": 10, "wait": true, "opts": ["a": 1]])
        #expect(c.input == "opts: {\"a\":1}\nudid: X\nwait: true\nx: 10")
    }

    @Test func longOutputIsCut() {
        var c = ReadableToolCall()
        ToolSummary.fill(&c, tool: "Bash", output: (1...(ToolSummary.maxOutputLines + 40)).map(String.init).joined(separator: "\n"), extra: nil)
        #expect(c.truncated == true && c.output?.split(separator: "\n").count == ToolSummary.maxOutputLines)
        var r = ReadableToolCall()
        ToolSummary.fill(&r, tool: "Read", output: "     1→secret file body", extra: nil)
        #expect(r.output == nil)
    }

    @Test func lineOffsetsSurviveSplitReads() throws {
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: "/nonexistent",
                                 queue: DispatchQueue(label: "t")) { _ in }
        let first = userText("u1", "hello")
        let second = j(["type": "user", "uuid": "u2", "message": ["role": "user", "content": [image()]]])
        var all = first; all.append(0x0A); all.append(second); all.append(0x0A)
        let cut = first.count + 10
        src.consume(all.prefix(cut))
        src.consume(Data(all.suffix(from: all.startIndex + cut)))
        let id = try #require(src.parser.turns.last?.images?.first?.id)
        #expect(id == "\(first.count + 1)-\(second.count)-0")
    }

    @Test func transcriptPathEncodesCwd() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "rd\(UInt32.random(in: 0..<1_000_000))")
        let folder = dir.appending(path: "projects/-Users-me-My-App-v2-x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "abc-123.jsonl"))
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = Daemon.claudeTranscriptPath(configDir: dir.path, cwd: "/Users/me/My App/v2.x", conversationID: "abc-123")
        #expect(p == folder.appending(path: "abc-123.jsonl").path)
        #expect(Daemon.claudeTranscriptPath(configDir: dir.path, cwd: "/x", conversationID: "../evil") == nil)
    }
}

@Suite struct ReadableDaemonTests {
    @Test func servesTurnsAndPushesChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "rdd\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir.appending(path: "projects/-tmp"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "projects/-tmp/conv-1.jsonl")
        var initial = userText("u1", "first question"); initial.append(0x0A)
        initial.append(assistant("a1", [text("first answer")])); initial.append(0x0A)
        try initial.write(to: file)

        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        d.queue.sync { d.readable.defaultConfigDir = dir.path }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))

        // No conversation id yet.
        ctl.send(.readableTurns(sessionID: s.id, after: nil), id: "r0")
        var page = try pageFrom(ctl, "r0")
        #expect(page.available == false)

        d.queue.sync { d.noteConversationID("conv-1", for: s.id) }
        ctl.send(.readableTurns(sessionID: s.id, after: nil), id: "r1")
        page = try pageFrom(ctl, "r1")
        #expect(page.available)
        #expect(page.turns.map(\.text) == ["first question", "first answer"])

        // Append a tool call and a half line; only the whole line shows up.
        var more = assistant("a2", [tool("t1", "Bash", ["command": "swift build"])]); more.append(0x0A)
        let tail = toolResult("r1", id: "t1", "ok")
        more.append(tail.prefix(10))
        let h = try FileHandle(forWritingTo: file)
        try h.seekToEnd(); try h.write(contentsOf: more)
        let changed = ctl.waitEvent { if case .turnsChanged(let id) = $0, id == s.id { return true }; return false }
        #expect(changed != nil)
        ctl.send(.readableTurns(sessionID: s.id, after: page.cursor), id: "r2")
        page = try pageFrom(ctl, "r2")
        #expect(page.turns.last?.text == "Ran swift build")

        var rest = Data(tail.dropFirst(10)); rest.append(0x0A)
        try h.write(contentsOf: rest); try h.close()
        _ = ctl.waitEvent { if case .turnsChanged = $0 { return true }; return false }
        ctl.send(.readableTurns(sessionID: s.id, after: page.cursor), id: "r3")
        page = try pageFrom(ctl, "r3")
        #expect(page.turns.last?.text == "Ran swift build, passed")
    }

    private func pageFrom(_ c: TestClient, _ id: String) throws -> ReadableTurnsPage {
        let e = c.waitEvent { if case .reply(let r, _, _, _) = $0, r == id { return true }; return false }
        guard case .reply(_, true, _, let payload?)? = e else { throw ReadableTestError.noReply }
        return try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data(payload.utf8))
    }
    enum ReadableTestError: Error { case noReply }
}
