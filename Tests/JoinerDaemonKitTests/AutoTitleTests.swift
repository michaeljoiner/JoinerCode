import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Records naming jobs and answers from a list (the last answer repeats).
private final class FakeNamer: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String?]
    private(set) var jobs: [AutoTitleJob] = []
    init(_ answers: [String?]) { self.answers = answers }
    var count: Int { lock.withLock { jobs.count } }
    var runner: AutoTitleRunner {
        { job in
            self.lock.withLock {
                self.jobs.append(job)
                return self.answers.count > 1 ? self.answers.removeFirst() : self.answers.first ?? nil
            }
        }
    }
}

@Suite(.serialized) struct AutoTitleTests {
    // MARK: When

    private func session(_ source: TitleSource? = nil, task: TaskID? = nil, role: SessionRole? = nil,
                         harness: HarnessID = "claude", state: SessionState = .working) -> Session {
        var s = Session(projectID: "p", harnessID: harness, title: "Agent 3", cwd: "/tmp", state: state, role: role, taskID: task)
        s.titleSource = source
        return s
    }

    @Test func firstNamingWaitsForSomethingToNameFrom() {
        let now = Date()
        #expect(AutoTitle.reason(session: session(), state: AutoTitleState(), hasContext: false, now: now) == nil)
        #expect(AutoTitle.reason(session: session(), state: AutoTitleState(), hasContext: true, now: now) == .first)
        #expect(AutoTitle.reason(session: session(.spawn), state: AutoTitleState(), hasContext: true, now: now) == .first)
    }

    @Test func pinnedCoordinatorsTerminalsAndEndedAgentsAreNeverNamed() {
        let now = Date()
        for s in [session(.owner), session(role: .coordinator), session(harness: "generic"), session(state: .exited)] {
            #expect(AutoTitle.reason(session: s, state: AutoTitleState(), hasContext: true, now: now) == nil)
        }
    }

    @Test func refreshOnlyWhenTheWorkMovedOn() {
        let now = Date()
        var st = AutoTitleState()
        st.named = true; st.lastNamedAt = now.addingTimeInterval(-60); st.namedTaskID = "t1"
        // Idle with nothing new: nothing.
        #expect(AutoTitle.reason(session: session(.auto, task: "t1"), state: st, hasContext: true, now: now) == nil)
        // Five prompts, but only a minute since the last name.
        st.promptsSinceNaming = 5
        #expect(AutoTitle.reason(session: session(.auto, task: "t1"), state: st, hasContext: true, now: now) == nil)
        // Five prompts and half an hour.
        st.lastNamedAt = now.addingTimeInterval(-31 * 60)
        #expect(AutoTitle.reason(session: session(.auto, task: "t1"), state: st, hasContext: true, now: now) == .movedOn)
        st.promptsSinceNaming = 4
        #expect(AutoTitle.reason(session: session(.auto, task: "t1"), state: st, hasContext: true, now: now) == nil)
        // A new board task renames, after a short gap.
        #expect(AutoTitle.reason(session: session(.auto, task: "t2"), state: st, hasContext: true, now: now) == .taskChanged)
        st.lastNamedAt = now.addingTimeInterval(-30)
        #expect(AutoTitle.reason(session: session(.auto, task: "t2"), state: st, hasContext: true, now: now) == nil)
        // Pinned beats everything.
        st.lastNamedAt = now.addingTimeInterval(-3600); st.promptsSinceNaming = 50
        #expect(AutoTitle.reason(session: session(.owner, task: "t2"), state: st, hasContext: true, now: now) == nil)
    }

    @Test func failuresBackOffThenStop() {
        let now = Date()
        var st = AutoTitleState()
        st.failures = 1; st.lastFailureAt = now.addingTimeInterval(-60)
        #expect(AutoTitle.reason(session: session(), state: st, hasContext: true, now: now) == nil)
        st.lastFailureAt = now.addingTimeInterval(-10 * 60)
        #expect(AutoTitle.reason(session: session(), state: st, hasContext: true, now: now) == .first)
        st.failures = AutoTitle.maxFailures
        #expect(AutoTitle.reason(session: session(), state: st, hasContext: true, now: now) == nil)
    }

    @Test func onlyTheOwnersPromptsCount() {
        #expect(AutoTitle.ownerPrompt("  Fix the login bug ") == "Fix the login bug")
        #expect(AutoTitle.ownerPrompt("Message from kernel (another agent, not the user): hi") == nil)
        #expect(AutoTitle.ownerPrompt("Message from JoinerCode: digest") == nil)
        #expect(AutoTitle.ownerPrompt("/compact") == nil)
        #expect(AutoTitle.ownerPrompt("<command-name>/clear</command-name>") == nil)
        #expect(AutoTitle.ownerPrompt("   ") == nil)
    }

    @Test func promptStaysSmall() {
        let long = String(repeating: "word ", count: 2000)
        let p = AutoTitle.prompt(currentTitle: "Agent 1", task: "#4 Map info box", firstPrompt: long,
                                 recent: [long, "second", "third", "fourth", "fifth"], reply: long)
        #expect(p.count < 2400)
        #expect(p.contains("Board task: #4 Map info box") && p.contains("- fourth") && !p.contains("- second"))
    }

    // MARK: Command lines

    @Test func argumentsPerProvider() {
        let c = AutoTitle.claudeArguments(model: "haiku", prompt: "-x name this")
        #expect(Array(c.prefix(3)) == ["-p", "--model", "haiku"])
        #expect(c.contains("--no-session-persistence") && c.contains("--strict-mcp-config") && c.contains("--disable-slash-commands"))
        let tools = c.firstIndex(of: "--tools").map { c[$0 + 1] }
        #expect(tools == "")
        #expect(c.suffix(2) == ["--", "-x name this"])
        #expect(c.firstIndex(of: "--output-format").map { c[$0 + 1] } == "json")

        let x = AutoTitle.codexArguments(model: "gpt-6-luna", cwd: "/tmp/a", outputFile: "/tmp/a/o.txt")
        #expect(x.first == "exec" && x.last == "-")
        #expect(x.contains("--ephemeral") && x.contains("--skip-git-repo-check"))
        #expect(x.firstIndex(of: "--sandbox").map { x[$0 + 1] } == "read-only")
        #expect(x.firstIndex(of: "-m").map { x[$0 + 1] } == "gpt-6-luna")
        #expect(x.firstIndex(of: "-o").map { x[$0 + 1] } == "/tmp/a/o.txt")

        let a = AutoTitle.agyArguments(model: "gemini-4-hydrogen-low", prompt: "--evil")
        #expect(a.firstIndex(of: "--model").map { a[$0 + 1] } == "gemini-4-hydrogen-low")
        #expect(a.suffix(2) == ["--print", " --evil"])

        #expect(AutoTitle.accountVariable("claude") == "CLAUDE_CONFIG_DIR")
        #expect(AutoTitle.accountVariable("codex") == "CODEX_HOME")
        #expect(AutoTitle.accountVariable("agy") == "HOME")
        #expect(AutoTitle.accountVariable("pi") == nil)
    }

    @Test func modelPerProviderIsASetting() {
        #expect(LaunchDefaultsResolver.titleModel(harness: "claude", project: nil, global: nil) == "haiku")
        #expect(LaunchDefaultsResolver.titleModel(harness: "codex", project: nil, global: nil) == "gpt-6-luna")
        #expect(LaunchDefaultsResolver.titleModel(harness: "agy", project: nil, global: nil) == "gemini-4-hydrogen-low")
        #expect(LaunchDefaultsResolver.titleModel(harness: "pi", project: nil, global: nil) == nil)
        let global = HarnessLaunchDefaults(titleModel: "sonnet")
        #expect(LaunchDefaultsResolver.titleModel(harness: "claude", project: nil, global: global) == "sonnet")
        #expect(LaunchDefaultsResolver.titleModel(harness: "claude", project: HarnessLaunchDefaults(titleModel: ""), global: global) == nil)
        #expect(HarnessLaunchDefaults(titleModel: "--bad").problem(effortLevels: []) != nil)
        #expect(!HarnessLaunchDefaults(titleModel: "").isEmpty)
    }

    // MARK: Output

    @Test func sanitisesTheModelsAnswer() {
        #expect(AutoTitle.sanitize("\"Fix map info box\"") == "Fix map info box")
        #expect(AutoTitle.sanitize("**Widget Jank Pass**\n") == "Widget jank pass")
        #expect(AutoTitle.sanitize("Name: fix iOS API timeout.") == "Fix iOS API timeout")
        #expect(AutoTitle.sanitize("\n\n  “Reader scroll fix”  \nBecause the agent...") == "Reader scroll fix")
        #expect(AutoTitle.sanitize("Simulator memory cap for SwiftUI previews and tests") == nil)  // 8 words
        #expect(AutoTitle.sanitize("Supercalifragilistic expialidocious refactoring marathon") .map { $0.count <= AutoTitle.maxLength } == true)
        #expect(AutoTitle.sanitize("") == nil)
        #expect(AutoTitle.sanitize("...") == nil)
        #expect(AutoTitle.sanitize("Untitled") == nil)
        #expect(AutoTitle.sanitize("I can't name this session") == nil)
        #expect(AutoTitle.sanitize("Sorry, not enough context") == nil)
        #expect(AutoTitle.sanitize("Error: rate limit") == nil)
        #expect(AutoTitle.sanitize("See https://x.y") == nil)
    }

    @Test func readsEachProvidersOutput() {
        #expect(AutoTitle.answerText(provider: "claude", output: #"{"type":"result","is_error":false,"result":"Fix map info box"}"#) == "Fix map info box")
        #expect(AutoTitle.answerText(provider: "claude", output: #"{"type":"result","is_error":true,"result":"Credit balance too low"}"#) == "")
        #expect(AutoTitle.answerText(provider: "codex", output: "Widget jank pass\n") == "Widget jank pass\n")
    }

    @Test func formerTitlesKeepTheNewestFew() {
        #expect(AutoTitle.formerTitles(adding: "Agent 1", to: nil, newTitle: "Fix map") == ["Agent 1"])
        let many = (1...7).map { "n\($0)" }
        #expect(AutoTitle.formerTitles(adding: "x", to: many, newTitle: "y")?.count == AutoTitle.maxFormerTitles)
        #expect(AutoTitle.formerTitles(adding: "Fix map", to: ["Agent 1"], newTitle: "fix map") == ["Agent 1"])
    }

    // MARK: Wire

    @Test func oldShapesStillDecode() throws {
        let old = #"{"id":"s","projectID":"p","harnessID":"claude","title":"Agent 1","cwd":"/","state":"working","startedAt":0,"updatedAt":0,"tools":[]}"#
        let s = try JSONDecoder().decode(Session.self, from: Data(old.utf8))
        #expect(s.titleSource == nil && s.formerTitles == nil)
        let newer = old.replacingOccurrences(of: #""tools":[]"#, with: #""tools":[],"titleSource":"robot","formerTitles":["a"]"#)
        let n = try JSONDecoder().decode(Session.self, from: Data(newer.utf8))
        #expect(n.titleSource == .owner && n.formerTitles == ["a"])
        let d = try JSONDecoder().decode(HarnessLaunchDefaults.self, from: Data(#"{"scoutModel":"sonnet"}"#.utf8))
        #expect(d.titleModel == nil && d.scoutModel == "sonnet")
        // The new command round-trips.
        let line = try JoinerWire.line(CommandEnvelope(requestID: "r", command: .setSessionAutoTitle(id: "s", enabled: true)))
        let back = try JoinerWire.decoder.decode(CommandEnvelope.self, from: line.dropLast())
        guard case .setSessionAutoTitle(let id, let on) = back.command else { Issue.record("decoded \(back.command)"); return }
        #expect(id == "s" && on)
    }

    // MARK: Daemon

    private func makeNamingDaemon(_ fake: FakeNamer) throws -> (Daemon, String) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        var config = Daemon.Configuration(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                          loginPATH: "/usr/bin:/bin", stopGrace: 1)
        config.autoTitle = true
        let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/cat", []) }, configuration: config)
        d.autoTitle.runner = fake.runner
        try d.start()
        return (d, sock.path)
    }

    private func waitSession(_ c: TestClient, _ id: SessionID, _ ok: (Session) -> Bool) -> Session? {
        var found: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, s.id == id, ok(s) { found = s; return true }
            return false
        }
        return found
    }

    private func prompt(_ d: Daemon, _ sid: SessionID, _ text: String) {
        let payload = try! JSONSerialization.data(withJSONObject: ["prompt": text, "session_id": "c-1"])
        d.queue.sync { d.applyHook(sessionID: sid, event: "UserPromptSubmit", payload: payload) }
    }

    @Test func namesPinsUnpinsAndKeepsOldNamesAddressable() throws {
        let fake = FakeNamer(["\"Fix map info box\"", "Widget jank pass", "Legend overlap follow-up"])
        let (d, path) = try makeNamingDaemon(fake)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude",
                                             initialPrompt: "The map info box overlaps the legend on small screens")), id: "new")
        var started: Session?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, started == nil { started = s }
            if case .reply(let id, _, _, _) = e, id == "new" { return true }
            return false
        }
        let s0 = try #require(started)
        #expect(s0.titleSource == nil)

        // Named within moments of starting, from the first prompt, on the session's own harness.
        let named = try #require(waitSession(c, s0.id) { $0.titleSource == .auto })
        #expect(named.title == "Fix map info box" && named.formerTitles == [s0.title])
        let job = try #require(fake.jobs.first)
        #expect(job.provider == "claude" && job.model == "haiku" && job.prompt.contains("overlaps the legend"))

        // The old name still reaches it.
        #expect(d.queue.sync { d.resolvePeer(s0.title, in: project.id)?.id } == s0.id)
        let all = d.queue.sync { Array(d.sessions.values) }
        if case .success(let r) = Daemon.resolveStrict(s0.title.uppercased(), among: all) { #expect(r.id == s0.id) }
        else { Issue.record("old name did not resolve") }

        // Prompts right after a naming don't rename (half an hour has not passed).
        for i in 0..<6 { prompt(d, s0.id, "step \(i)") }
        d.queue.sync {}
        #expect(fake.count == 1)

        // The owner renames it: pinned, and nothing renames it again however much happens.
        c.send(.renameSession(id: s0.id, title: "My map work"))
        let pinned = try #require(waitSession(c, s0.id) { $0.title == "My map work" })
        #expect(pinned.titleSource == .owner && pinned.formerTitles?.first == "Fix map info box")
        d.queue.sync { d.autoTitle.states[s0.id]?.lastNamedAt = Date().addingTimeInterval(-3600) }
        for i in 0..<6 { prompt(d, s0.id, "more \(i)") }
        d.queue.sync {}
        #expect(fake.count == 1)
        #expect(d.queue.sync { d.resolvePeer("fix map info box", in: project.id)?.id } == s0.id)

        // Auto-name hands it back: renamed right away.
        c.send(.setSessionAutoTitle(id: s0.id, enabled: true))
        let again = try #require(waitSession(c, s0.id) { $0.titleSource == .auto })
        #expect(again.title == "Widget jank pass" && fake.count == 2)
        #expect(fake.jobs.last?.prompt.contains("more 5") == true)

        // Five prompts and half an hour: refreshed once.
        d.queue.sync { d.autoTitle.states[s0.id]?.lastNamedAt = Date().addingTimeInterval(-31 * 60) }
        for i in 0..<5 { prompt(d, s0.id, "later \(i)") }
        let third = try #require(waitSession(c, s0.id) { $0.title == "Legend overlap follow-up" })
        #expect(third.titleSource == .auto && fake.count == 3)

        // Turning it off pins the current name.
        c.send(.setSessionAutoTitle(id: s0.id, enabled: false))
        #expect(waitSession(c, s0.id) { $0.titleSource == .owner } != nil)
    }

    /// A refusal, and a CLI that failed (the runner's failure report, which must never become a name).
    @Test(arguments: ["I'm sorry, I can't help with that.", AutoTitle.failureMarker + "exit 1: Not logged in"])
    func junkAnswersLeaveTheNameAndRetryLater(_ answer: String) throws {
        let fake = FakeNamer([answer])
        let (d, path) = try makeNamingDaemon(fake)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude", initialPrompt: "Do the thing")), id: "new")
        var sid: SessionID?
        _ = c.waitEvent { e in
            if case .sessionUpserted(let s) = e, sid == nil { sid = s.id }
            if case .reply(let id, _, _, _) = e, id == "new" { return true }
            return false
        }
        let id = try #require(sid)
        let deadline = Date().addingTimeInterval(5)
        while d.queue.sync(execute: { d.autoTitle.states[id]?.failures ?? 0 }) == 0, Date() < deadline { usleep(20_000) }
        let s = try #require(d.queue.sync { d.sessions[id] })
        #expect(s.titleSource == nil && s.title.hasPrefix("Agent"))
        // Backing off: another prompt doesn't run it again at once.
        prompt(d, id, "and another thing")
        d.queue.sync {}
        #expect(fake.count == 1)
    }

    @Test func coordinatorSpawnedAndOwnerGivenNamesAreMarked() throws {
        let fake = FakeNamer([nil])
        let (d, path) = try makeNamingDaemon(fake)
        defer { d.stop() }
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        let project = Project(name: "T", kind: .other, rootPath: "/tmp")
        c.send(.upsertProject(project))
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude", title: "Log in: Max")), id: "a")
        _ = c.waitEvent { if case .reply(let id, _, _, _) = $0 { return id == "a" }; return false }
        let given = try #require(d.queue.sync { d.sessions.values.first { $0.title == "Log in: Max" } })
        #expect(given.titleSource == .owner)
        c.send(.newSession(NewSessionRequest(projectID: project.id, harnessID: "claude", title: "kernel", spawnedBy: given.id)), id: "b")
        _ = c.waitEvent { if case .reply(let id, _, _, _) = $0 { return id == "b" }; return false }
        let spawned = try #require(d.queue.sync { d.sessions.values.first { $0.title == "kernel" } })
        #expect(spawned.titleSource == .spawn)
        #expect(fake.count == 0)  // neither had anything to name it from yet
    }

    @Test func picksASmallGeminiFromAgysOwnList() {
        let list = "Fetching available models...\ngemini-4-neon-low\tNeon\ngemini-4-hydrogen-high\tH\ngemini-4-hydrogen-low\tH\nclaude-opus-5-5-low\tOpus\n"
        #expect(AutoTitle.smallestGemini(in: list) == "gemini-4-hydrogen-low")
        #expect(AutoTitle.smallestGemini(in: "error") == nil)
    }
}
