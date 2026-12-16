import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Background shells and subagents a chat agent starts: read from Claude's stream-json lines, published on
/// `Session.backgroundTasks`, and their output read back by `.backgroundTaskOutput`.
@Suite(.serialized) struct BackgroundTaskTests {
    // Lines in the shapes Claude Code 2.1.341 writes.
    static func bashUse(_ id: String, command: String, background: Bool = true, description: String? = nil) -> String {
        let desc = description.map { #","description":"\#($0)""# } ?? ""
        return #"{"type":"assistant","message":{"id":"m-\#(id)","role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"Bash","input":{"command":"\#(command)"\#(desc),"run_in_background":\#(background)}}]},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    }
    static func result(_ id: String, _ text: String, isError: Bool = false) -> String {
        #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"\#(id)","type":"tool_result","content":"\#(text)","is_error":\#(isError)}]},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    }
    static func started(_ shell: String, path: String) -> String {
        "Command running in background with ID: \(shell). Output is being written to: \(path). You will be notified when it completes."
    }
    static func notification(task: String, use: String, status: String, summary: String) -> String {
        let body = "<task-notification>\\n<task-id>\(task)</task-id>\\n<tool-use-id>\(use)</tool-use-id>\\n<output-file>/tmp/x/tasks/\(task).output</output-file>\\n<status>\(status)</status>\\n<summary>\(summary)</summary>\\n</task-notification>"
        return #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"\#(body)"}]},"session_id":"cid-1"}"#
    }
    static func kill(_ id: String, shell: String) -> String {
        #"{"type":"assistant","message":{"id":"m-\#(id)","role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"KillShell","input":{"shell_id":"\#(shell)"}}]},"parent_tool_use_id":null,"session_id":"cid-1"}"#
    }

    func feed(_ lines: [String]) -> ChatStreamParser {
        var p = ChatStreamParser()
        _ = p.feed(Data((lines.joined(separator: "\n") + "\n").utf8))
        return p
    }

    // MARK: Parser

    @Test func aBackgroundBashStartsATaskWithItsShellIDAndOutputFile() throws {
        var p = feed([Self.bashUse("toolu_1", command: "swift test", description: "Run the full test suite"),
                      Self.result("toolu_1", Self.started("b2ek0621k", path: "/private/tmp/c/tasks/b2ek0621k.output"))])
        let taken = p.takeBackgroundTasks()
        let list = try #require(taken)
        #expect(list.count == 1)
        let t = try #require(list.first)
        #expect(t.task.id == "toolu_1" && t.task.taskID == "b2ek0621k")
        #expect(t.task.title == "Run the full test suite" && t.task.command == "swift test")
        #expect(t.task.status == .running && t.task.kind == .shell && t.task.hasOutput == true)
        #expect(t.outputPath == "/private/tmp/c/tasks/b2ek0621k.output")
        // Nothing new: nothing to take.
        #expect(p.takeBackgroundTasks() == nil)
    }

    @Test func aForegroundBashIsNotATask() {
        var p = feed([Self.bashUse("toolu_1", command: "ls", background: false), Self.result("toolu_1", "a b c")])
        #expect(p.takeBackgroundTasks() == nil)
    }

    @Test func aCommandMovedToTheBackgroundBecomesATask() throws {
        let moved = "Command did not complete within its 120s timeout and was moved to the background (ID: b9). Output is being written to: /tmp/t/tasks/b9.output. You will be notified when it completes."
        var p = feed([Self.bashUse("toolu_2", command: "make all", background: false), Self.result("toolu_2", moved)])
        let taken = p.takeBackgroundTasks()
        let t = try #require(taken?.first)
        #expect(t.task.taskID == "b9" && t.task.isRunning && t.outputPath == "/tmp/t/tasks/b9.output")
        #expect(t.task.title == "make all")
    }

    @Test func aRefusedBackgroundCallLeavesNoTask() throws {
        var p = feed([Self.bashUse("toolu_3", command: "rm -rf build"), Self.result("toolu_3", "Permission denied", isError: true)])
        let taken = p.takeBackgroundTasks()
        #expect(taken?.isEmpty == true)
    }

    @Test func aTaskNotificationEndsTheTaskWithItsExitCode() throws {
        var p = feed([Self.bashUse("toolu_1", command: "swift test"),
                      Self.result("toolu_1", Self.started("b1x", path: "/tmp/t/tasks/b1x.output")),
                      Self.notification(task: "b1x", use: "toolu_1", status: "failed",
                                        summary: "Background command &quot;swift test&quot; failed with exit code 144")])
        let taken = p.takeBackgroundTasks()
        let t = try #require(taken?.first)
        #expect(t.task.status == .failed && t.task.exitCode == 144 && t.task.endedAt != nil)
        #expect(t.task.summary == #"Background command "swift test" failed with exit code 144"#)
    }

    @Test func aSystemTaskNotificationEndsItToo() throws {
        let done = #"{"type":"system","subtype":"task_notification","task_id":"b1x","tool_use_id":"toolu_1","status":"completed","output_file":"/tmp/t/tasks/b1x.output","summary":"Background command completed (exit code 0)","session_id":"cid-1"}"#
        var p = feed([Self.bashUse("toolu_1", command: "swift test"),
                      Self.result("toolu_1", Self.started("b1x", path: "/tmp/t/tasks/b1x.output")), done])
        let taken = p.takeBackgroundTasks()
        let t = try #require(taken?.first)
        #expect(t.task.status == .completed && t.task.exitCode == 0)
    }

    @Test func killShellStopsItAndALaterNoticeKeepsTheKill() throws {
        var p = feed([Self.bashUse("toolu_1", command: "npm run dev"),
                      Self.result("toolu_1", Self.started("b7", path: "/tmp/t/tasks/b7.output")),
                      Self.kill("toolu_9", shell: "b7"),
                      Self.notification(task: "b7", use: "toolu_1", status: "failed", summary: "Background command was killed")])
        let taken = p.takeBackgroundTasks()
        let t = try #require(taken?.first)
        #expect(t.task.status == .killed)
    }

    @Test func aTaskTheAgentNoLongerListsHasEnded() throws {
        let level = #"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"other"}],"session_id":"cid-1"}"#
        var p = feed([Self.bashUse("toolu_1", command: "sleep 100"),
                      Self.result("toolu_1", Self.started("b5", path: "/tmp/t/tasks/b5.output")), level])
        let ended = p.takeBackgroundTasks()?.first
        #expect(ended?.task.status == .ended)
    }

    @Test func aBackgroundAgentIsATask() throws {
        let use = #"{"type":"assistant","message":{"id":"m","role":"assistant","content":[{"type":"tool_use","id":"toolu_a","name":"Agent","input":{"description":"Review the diff","prompt":"Look at it","run_in_background":true}}]},"parent_tool_use_id":null}"#
        var p = feed([use, Self.result("toolu_a", "Async agent launched successfully. agentId: a1b2c3 (use it to message the agent)")])
        let taken = p.takeBackgroundTasks()
        let t = try #require(taken?.first)
        #expect(t.task.kind == .agent && t.task.taskID == "a1b2c3" && t.task.title == "Review the diff")
    }

    @Test func aProcessExitEndsWhatStillRuns() throws {
        var tracker = BackgroundTaskTracker()
        let line = Self.bashUse("toolu_1", command: "sleep 100")
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        tracker.apply(obj, now: Date())
        _ = tracker.take()
        tracker.endAllRunning(now: Date())
        #expect(tracker.take()?.first?.task.status == .ended)
    }

    // MARK: Daemon

    @Test func endedTasksLingerThenLeave() {
        let now = Date()
        let running = TrackedBackgroundTask(task: SessionBackgroundTask(id: "a", title: "a", startedAt: now))
        var ended = TrackedBackgroundTask(task: SessionBackgroundTask(id: "b", title: "b", status: .completed, startedAt: now))
        ended.task.endedAt = now.addingTimeInterval(-60)
        var old = ended
        old.task.id = "c"; old.task.endedAt = now.addingTimeInterval(-3600)
        let merged = Daemon.mergeBackgroundTasks([old, ended], [running], now: now)
        #expect(merged.map(\.task.id) == ["b", "a"])
    }

    @Test func outputIsReadOnlyFromTheTasksOwnFile() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bgout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "b42.output")
        let text = (1...20_000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        var t = TrackedBackgroundTask(task: SessionBackgroundTask(id: "toolu_1", taskID: "b42", title: "x", startedAt: Date()),
                                      outputPath: file.path)
        let out = Daemon.readBackgroundOutput(t, limit: 1024)
        #expect(out.available && out.truncated && out.size == text.utf8.count)
        #expect(out.text.hasSuffix("line 20000\n") && out.text.hasPrefix("line ") && out.text.utf8.count <= 1024)
        // A path that isn't the task's own file is never read.
        let secret = dir.appending(path: "notes.txt")
        try "secret".write(to: secret, atomically: true, encoding: .utf8)
        t.outputPath = secret.path
        #expect(Daemon.readBackgroundOutput(t, limit: 1024) == BackgroundTaskOutput(taskID: "toolu_1", text: "", size: 0, truncated: false, available: false))
        #expect(!Daemon.backgroundOutputPathAllowed("/tmp/x/b42.output", taskID: nil))
        #expect(!Daemon.backgroundOutputPathAllowed("relative/b42.output", taskID: "b42"))
        #expect(Daemon.backgroundOutputPathAllowed("/tmp/x/b42.output", taskID: "b42"))
    }

    // MARK: End to end

    /// A fake `claude`: "bg" starts a background command, "done" reports it finished, "quit" exits.
    static func fakeClaude(outputFile: String) -> String {
        // "bg2" before "bg": the first pattern that matches wins.
        let lines = [
            ("bg2", [bashUse("toolu_2", command: "sleep 100"), result("toolu_2", started("b43", path: "/tmp/none/b43.output")),
                     ChatFixtures.result]),
            ("bg", [bashUse("toolu_1", command: "swift test", description: "Run the tests"),
                    result("toolu_1", started("b42", path: outputFile)), ChatFixtures.result]),
            ("done", [notification(task: "b42", use: "toolu_1", status: "completed", summary: "Background command completed (exit code 0)"),
                      ChatFixtures.result]),
        ]
        var cases = ""
        for (word, out) in lines {
            cases += "    *\(word)*) " + out.map { "printf '%s\\n' '\($0)'" }.joined(separator: "; ") + " ;;\n"
        }
        return """
        printf '%s\\n' '\(ChatFixtures.initLine)'
        while IFS= read -r line; do
          case "$line" in
            *quit*) exit 0 ;;
        \(cases)  esac
        done
        """
    }

    @Test func theDaemonPublishesTasksServesOutputAndEndsThemWithTheProcess() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let outputFile = dir.appending(path: "b42.output")
        try "compiling\nall 12 tests pass\n".write(to: outputFile, atomically: true, encoding: .utf8)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: LifecycleLauncher(script: Self.fakeClaude(outputFile: outputFile.path)),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        defer { d.stop() }
        let root = dir.appending(path: "repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "T", kind: .other, rootPath: root.path)
        d.queue.sync { d.projects[project.id] = project }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Result<SessionID, Daemon.StartFailure>, Never>) in
            d.startNewSession(NewSessionRequest(projectID: project.id, harnessID: "claude", title: "chat"), project) { cont.resume(returning: $0) }
        }
        guard case .success(let id) = result else { Issue.record("start failed: \(result)"); return }
        func tasks() -> [SessionBackgroundTask] { d.queue.sync { d.sessions[id]?.backgroundTasks ?? [] } }
        func waitFor(_ cond: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline { if cond() { return true }; usleep(30_000) }
            return cond()
        }
        let c = try TestClient(path: sock.path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        #expect(waitFor { d.queue.sync { d.chat.sessions[id] != nil } })

        c.send(.message(sessionID: id, text: "bg"))
        #expect(waitFor { tasks().first?.isRunning == true })
        #expect(tasks().first?.taskID == "b42")

        // The tail of its output, by tool call id or shell id.
        func output(_ task: String) -> (ok: Bool, payload: BackgroundTaskOutput?) {
            let rid = UUID().uuidString
            c.send(.backgroundTaskOutput(sessionID: id, taskID: task, maxBytes: nil), id: rid)
            var out: (Bool, BackgroundTaskOutput?) = (false, nil)
            _ = c.waitEvent { e in
                guard case .reply(let r, let ok, _, let payload) = e, r == rid else { return false }
                out = (ok, payload.flatMap { try? JoinerWire.decoder.decode(BackgroundTaskOutput.self, from: Data($0.utf8)) })
                return true
            }
            return out
        }
        let read = output("b42")
        #expect(read.ok && read.payload?.text == "compiling\nall 12 tests pass\n" && read.payload?.available == true)
        // A task the session doesn't have is refused; nothing names a path.
        #expect(output("nope").ok == false)

        c.send(.message(sessionID: id, text: "done"))
        #expect(waitFor { tasks().first?.status == .completed })
        #expect(tasks().first?.exitCode == 0)

        // The next message clears what ended; a new one runs until the process goes.
        c.send(.message(sessionID: id, text: "bg2"))
        #expect(waitFor { tasks().map(\.id) == ["toolu_2"] })
        #expect(output("toolu_2").payload?.available == false)
        c.send(.message(sessionID: id, text: "quit"))
        #expect(waitFor { tasks().first?.status == .ended })
    }
}
