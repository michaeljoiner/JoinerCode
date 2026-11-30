import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Starts the installed Claude Code with hooks that call the built `joiner` binary, as the real
/// launcher's settings do (the shapes are pinned in PromptHookSettingsTests).
private struct LiveClaudeLauncher: SessionLauncher {
    let claude: String
    let joiner: String
    let settingsDir: URL

    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        func command(_ event: String, failClosed: Bool = false) -> String {
            let missing = failClosed ? "{ echo \"joiner is missing\" >&2; exit 2; }" : "exit 0"
            return "[ -x '\(joiner)' ] || \(missing); exec '\(joiner)' hook \(event) --session '\(session.id)'"
        }
        func handler(_ event: String, async: Bool, timeout: Int, failClosed: Bool = false) -> [String: Any] {
            var h: [String: Any] = ["type": "command", "command": command(event, failClosed: failClosed), "timeout": timeout]
            if async { h["async"] = true }
            return h
        }
        var hooks: [String: Any] = [:]
        for e in ["SessionStart", "Notification", "Stop", "StopFailure", "PostToolUseFailure", "PermissionDenied", "ElicitationResult"] {
            hooks[e] = [["hooks": [handler(e, async: true, timeout: 5)]]]
        }
        hooks["UserPromptSubmit"] = [["hooks": [handler("UserPromptSubmit", async: false, timeout: 5)]]]
        hooks["PostToolUse"] = [["matcher": "*", "hooks": [handler("PostToolUse", async: false, timeout: 5)]]]
        hooks["PreToolUse"] = [["matcher": "Bash", "hooks": [handler("PreToolUse", async: false, timeout: 600, failClosed: true)]],
                               ["matcher": "^(?!(Bash)$).+", "hooks": [handler("PreToolUse", async: true, timeout: 5)]]]
        hooks["SessionEnd"] = [["hooks": [handler("SessionEnd", async: false, timeout: 5)]]]
        for e in ["PermissionRequest", "Elicitation"] {
            hooks[e] = [["matcher": "*", "hooks": [handler(e, async: false, timeout: 600)]]]
        }
        let settings: [String: Any] = ["hooks": hooks, "preferredNotifChannel": "ghostty",
                                       "env": ["CLAUDE_CODE_FORCE_TERMINAL_IMAGES": "1"]]
        let file = settingsDir.appending(path: "claude-settings-\(session.id).json")
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: file)
        // The owner's own settings, hooks and MCP servers stay out of it: only this file applies. Manual
        // permission mode, so Claude asks before it writes (its default is auto mode, which doesn't).
        return LaunchSpec(executable: claude, arguments: ["--settings", file.path, "--model", "haiku", "--strict-mcp-config",
                                                          "--setting-sources", "project,local", "--permission-mode", "default"],
                          cwd: project.rootPath)
    }
}

/// One live run against the installed Claude Code: the real `joiner hook` binary, a daemon in a temp
/// folder (never the live one), a scratch project, the haiku model, one process, killed at the end.
/// Runs only with `JOINER_LIVE_CLAUDE=<scratch folder>`; it writes its notes and the terminal output there.
@Suite(.serialized) struct LiveClaudeHookTests {
    private static let joiner = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/debug/joiner").path

    @Test func aRealPermissionRequestAndQuestionAreAnsweredFromTheDaemon() throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["JOINER_LIVE_CLAUDE"], !out.isEmpty else { return }
        let scratch = URL(fileURLWithPath: out)
        let project = scratch.appending(path: "proj")
        try? FileManager.default.removeItem(at: project)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let path = env["PATH"] ?? "/usr/bin:/bin"
        let claude = try #require(path.split(separator: ":").map { "\($0)/claude" }.first { FileManager.default.isExecutableFile(atPath: $0) },
                                  "claude is not on PATH")
        try #require(FileManager.default.isExecutableFile(atPath: Self.joiner), "build the joiner product first")
        var notes: [String] = []
        let began = Date()
        func note(_ s: String) {
            let line = String(format: "%6.1fs  ", Date().timeIntervalSince(began)) + s
            notes.append(line)
            print("LIVE: " + line)
        }
        defer { try? notes.joined(separator: "\n").write(to: scratch.appending(path: "live-notes.txt"), atomically: true, encoding: .utf8) }

        // The daemon's socket needs a short path; everything Claude touches is in the scratch folder.
        let dir = FileManager.default.temporaryDirectory.appending(path: "jlive\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let d = Daemon(launcher: LiveClaudeLauncher(claude: claude, joiner: Self.joiner, settingsDir: scratch),
                       configuration: .init(socketURL: dir.appending(path: "s.sock"), stateURL: dir.appending(path: "state.json"),
                                            loginPATH: path, stopGrace: 1, cttyHelperPath: Self.joiner))
        try d.start()
        defer { d.stop() }
        let ctl = try TestClient(path: dir.appending(path: "s.sock").path)
        ctl.send(.hello(ClientHello(client: .cli, clientVersion: "live")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        let p = Project(name: "Live", kind: .other, rootPath: project.path)
        ctl.send(.upsertProject(p))
        ctl.send(.newSession(NewSessionRequest(projectID: p.id, harnessID: "claude")), id: "new")
        var session: Session?
        _ = ctl.waitEvent { e in
            if case .sessionUpserted(let s) = e { session = s }
            if case .reply("new", _, _, _) = e { return true }
            return false
        }
        let sid = try #require(session?.id)
        note("started claude (haiku) in \(project.path)")

        func state() -> SessionState? { d.queue.sync { d.sessions[sid]?.state } }
        func screen() -> String {
            d.queue.sync { d.live[sid]?.model?.screenText() ?? "" }.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.suffix(14).joined(separator: " / ")
        }
        // Whatever happens, keep what the terminal showed.
        defer {
            let output = d.queue.sync { d.live[sid]?.ring.contents() ?? Data() }
            try? output.write(to: scratch.appending(path: "live-pty.bin"))
        }
        /// Waits for `done`, answering the folder trust question if Claude asks it (after a moment, as
        /// a person would: its menu drops keys that arrive while it is still drawing).
        func wait(_ what: String, timeout: TimeInterval, _ done: (ServerEvent) -> Bool) -> Bool {
            let found = ctl.waitEvent(timeout: timeout) { e in
                if case .attentionRaised(let a) = e, a.title.hasPrefix("Trust this folder") {
                    note("trust question on screen; answering it through its card")
                    Thread.sleep(forTimeInterval: 1.5)
                    ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "yes", text: nil))
                }
                return done(e)
            } != nil
            if !found { note("TIMED OUT waiting for \(what); state \(state()?.rawValue ?? "nil"); screen: \(screen())") }
            return found
        }

        // 1. At its prompt, with hooks live.
        guard wait("the first prompt", timeout: 60, { if case .sessionUpserted(let s) = $0, s.id == sid { return s.state == .ready }; return false }) else {
            Issue.record("Claude never reached its prompt"); return
        }
        #expect(d.queue.sync { d.status.sessions[sid]?.promptHooks } == true, "the real joiner says it holds prompts")
        note("ready; hooks live (prompts flag \(d.queue.sync { d.status.sessions[sid]?.promptHooks ?? false }))")

        // 2. A message from a client: followed until Claude's UserPromptSubmit reports it.
        let ask = "Run this exact shell command with the Bash tool and nothing else: printf joiner-live-check > live-out.txt"
        ctl.send(.message(sessionID: sid, text: ask), id: "m1")
        var deliveryID: String?
        var delivered: MessageDelivery?
        var turnStart: TurnMarker?
        var card: Attention?
        guard wait("the Bash approval card", timeout: 90, { e in
            if case .reply("m1", _, _, let payload) = e { deliveryID = ReadableFeedMerge.deliveryID(reply: payload); note("message reply: \(payload ?? "nil")") }
            if case .messageDelivery(let x) = e, x.state == .delivered { delivered = x; note("delivered, prompt_id \(x.promptID ?? "nil")") }
            if case .turnMarker(let m) = e, m.kind == .start { turnStart = m; note("turn start, prompt_id \(m.promptID ?? "nil")") }
            if case .attentionRaised(let a) = e, a.request?.tool == "Bash" { card = a; return true }
            return false
        }) else { Issue.record("no approval card from the PermissionRequest hook"); return }
        #expect(deliveryID != nil && delivered?.id == deliveryID)
        #expect(delivered?.promptID != nil && delivered?.promptID == turnStart?.promptID)
        let bash = try #require(card)
        note("card: \(bash.title) | \(bash.detail ?? "") | options \(bash.options.map { "\($0.id):\($0.role?.rawValue ?? "-")" }) | risk \(bash.risk?.rawValue ?? "nil") | prompt_id \(bash.request?.promptID ?? "nil")")
        #expect(bash.request?.command?.contains("live-out.txt") == true)
        #expect(bash.request?.promptID == turnStart?.promptID)
        #expect(state() == .needsInput)
        let held = d.queue.sync { d.permissions.held[bash.id] }
        #expect(held?.hookPID.map { kill($0, 0) == 0 } == true, "the joiner hook process is waiting")
        #expect(!FileManager.default.fileExists(atPath: project.appending(path: "live-out.txt").path), "nothing ran before the answer")
        #expect(d.queue.sync { d.attention.count } == 1, "one card: the hook's, not one read off the screen")

        // Left unanswered for a few seconds: Claude notifies through the terminal (OSC 777 to Ghostty) and
        // runs its late permission_prompt notification hook. Neither may add a second card.
        var notified: AgentNotification?
        _ = ctl.waitEvent(timeout: 9) { if case .agentNotification(let n) = $0 { notified = n; return true }; return false }
        note(notified.map { "terminal notification: title \($0.title ?? "nil") | body \($0.body)" } ?? "no terminal notification within 9 s")
        Thread.sleep(forTimeInterval: 1)
        #expect(d.queue.sync { d.attention.count } == 1, "still one card after Claude's own notification")
        #expect(d.queue.sync { d.permissions.held[bash.id] != nil })

        // 3. Allow from the daemon. Claude runs the command without a key being typed at its dialog.
        ctl.send(.answer(attentionID: bash.id, version: bash.version, optionID: "allow", text: nil), id: "allow")
        var turnEnd: TurnMarker?
        #expect(wait("the turn to end", timeout: 90) { e in
            if case .reply("allow", let ok, let err, _) = e { note("answer allow: ok \(ok) \(err ?? "")") }
            if case .attentionResolved(let id, let by) = e, id == bash.id { note("card resolved by \(by.rawValue)") }
            if case .turnMarker(let m) = e, m.kind == .end { turnEnd = m; return true }
            return false
        })
        let wrote = (try? String(contentsOf: project.appending(path: "live-out.txt"), encoding: .utf8)) ?? ""
        note("live-out.txt: \"\(wrote)\"; turn end prompt_id \(turnEnd?.promptID ?? "nil")")
        #expect(wrote == "joiner-live-check", "Claude took the hook's allow and ran the command")
        #expect(turnEnd?.promptID == turnStart?.promptID)

        // 4. AskUserQuestion in the same process: the answer goes back as allow plus updatedInput.answers.
        ctl.send(.message(sessionID: sid, text: "Use the AskUserQuestion tool to ask me exactly one question, \"Which color?\", with the two options Red and Blue. Then reply with only the color I picked."), id: "m2")
        var question: Attention?
        #expect(wait("the question card", timeout: 90) { e in
            if case .attentionRaised(let a) = e, a.request?.tool == "AskUserQuestion" { question = a; return true }
            return false
        })
        if let q = question {
            note("question card: \(q.title) | options \(q.options.map(\.label)) | acceptsText \(q.acceptsText)")
            let blue = q.options.first { $0.label.localizedCaseInsensitiveContains("blue") } ?? q.options.last
            ctl.send(.answer(attentionID: q.id, version: q.version, optionID: blue?.id, text: nil), id: "pick")
            #expect(wait("the turn to end", timeout: 90) { e in
                if case .reply("pick", let ok, let err, _) = e { note("answer \(blue?.label ?? "?"): ok \(ok) \(err ?? "")") }
                if case .turnMarker(let m) = e, m.kind == .end { return true }
                return false
            })
            Thread.sleep(forTimeInterval: 0.5)
            let shown = screen()
            note("after the question: \(shown.suffix(260))")
            #expect(shown.contains("→ Blue") || shown.contains("Blue"), "Claude got the answer the card gave")
            #expect(shown.contains("Allowed by PermissionRequest hook"))
        }

        // 5. What the terminal saw, for the notes.
        let output = d.queue.sync { d.live[sid]?.ring.contents() ?? Data() }
        let text = String(decoding: output, as: UTF8.self)
        func seen(_ s: String) -> Bool { text.contains(s) }
        note("terminal output \(output.count) bytes: OSC 7501 \(seen("\u{1b}]7501;")), OSC 9;4 progress \(seen("\u{1b}]9;4;")), OSC 777 notify \(seen("\u{1b}]777;notify")), kitty keys push \(seen("\u{1b}[>1u")), sync output \(seen("\u{1b}[?2026h")), kitty graphics \(seen("\u{1b}_G"))")
        ctl.send(.stopSession(id: sid))
        _ = ctl.waitEvent(timeout: 10) { if case .sessionUpserted(let s) = $0, s.id == sid { return s.state == .exited }; return false }
        note("stopped; state \(state()?.rawValue ?? "nil")")
    }
}
