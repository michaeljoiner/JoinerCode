import Testing
import Foundation
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// The daemon's mode policy on its launch paths, and the
/// chat lifecycle fixes (model changes, auto-updates, idle-only deliveries, the queue across a restart).
/// Chat sessions run the fake `claude` of `ChatDriverProcessTests`; terminal ones run `sleep`.
@Suite(.serialized) struct ChatLifecycleTests {
    struct Rig {
        let d: Daemon
        let sock: String
        let log: String
        let project: Project
        let dir: URL
    }

    func rig() throws -> Rig {
        let log = NSTemporaryDirectory() + "chatlog-\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: LifecycleLauncher(script: ChatDriverProcessTests.fakeClaude(log: log)[1]),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"),
                                            loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        let root = dir.appending(path: "repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project(name: "T", kind: .other, rootPath: root.path)
        d.queue.sync { d.projects[project.id] = project }
        return Rig(d: d, sock: sock.path, log: log, project: project, dir: dir)
    }

    func client(_ r: Rig) throws -> TestClient {
        let c = try TestClient(path: r.sock)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        return c
    }

    func start(_ r: Rig, _ req: NewSessionRequest) async -> SessionID? {
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Result<SessionID, Daemon.StartFailure>, Never>) in
            let project = r.d.queue.sync { r.d.projects[r.project.id] } ?? r.project
            r.d.startNewSession(req, project) { cont.resume(returning: $0) }
        }
        if case .success(let id) = result { return id }
        Issue.record("start failed: \(result)")
        return nil
    }

    func waitFor(_ timeout: TimeInterval = 8, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            usleep(30_000)
        }
        return cond()
    }

    func reply(_ c: TestClient, _ id: String, timeout: TimeInterval = 8) -> (ok: Bool, error: String?)? {
        var out: (Bool, String?)?
        _ = c.waitEvent(timeout: timeout) { e in
            if case .reply(let rid, let ok, let err, _) = e, rid == id { out = (ok, err); return true }
            return false
        }
        return out
    }

    func written(_ r: Rig) -> String { (try? String(contentsOfFile: r.log, encoding: .utf8)) ?? "" }

    func session(_ r: Rig, _ id: SessionID) -> Session? { r.d.queue.sync { r.d.sessions[id] } }

    /// A started chat session whose conversation id is known (the fake prints it at launch).
    func chatSession(_ r: Rig) async -> SessionID? {
        guard let id = await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "claude", title: "chat")) else { return nil }
        #expect(waitFor { session(r, id)?.canResumeConversation == true })
        return id
    }

    /// Sends "ask": the fake starts a turn that stops at a permission card.
    func askAndWaitForCard(_ r: Rig, _ c: TestClient, _ id: SessionID) -> Attention? {
        c.send(.message(sessionID: id, text: "ask"), id: "ask-\(UUID().uuidString)")
        let raised = c.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == id { return true }; return false }
        guard case .attentionRaised(let card)? = raised else { Issue.record("no card"); return nil }
        return card
    }

    // MARK: Launch paths

    @Test func newSessionsAndSpawnedWorkersFollowThePolicy() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let claude = try #require(await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "claude", title: "a")))
        let generic = try #require(await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "generic", title: "b")))
        #expect(session(r, claude)?.chatMode == true)
        #expect(session(r, generic)?.chatMode == nil)
        #expect(r.d.queue.sync { r.d.chat.sessions[claude] != nil && r.d.chat.sessions[generic] == nil })

        // Workers a coordinator spawns send no chatMode.
        let w1 = await r.d.spawnWorker(project: r.project.id, request: SpawnRequest(harnessID: "claude", title: "w1", prompt: "p", useWorktree: false),
                                       spawnedBy: nil)
        let w2 = await r.d.spawnWorker(project: r.project.id, request: SpawnRequest(harnessID: "generic", title: "w2", prompt: "p", useWorktree: false),
                                       spawnedBy: nil)
        guard case .success(let worker) = w1, case .success(let plain) = w2 else { Issue.record("spawn failed: \(w1) \(w2)"); return }
        #expect(session(r, worker)?.chatMode == true)
        #expect(session(r, plain)?.chatMode == nil)

        // The Start in setting, global then per project.
        r.d.queue.sync {
            if let i = r.d.harnessInfos.firstIndex(where: { $0.id == "claude" }) {
                r.d.harnessInfos[i].launchDefaults = HarnessLaunchDefaults(startIn: HarnessLaunchDefaults.startInTerminal)
            } else {
                var h = HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "C", colorHex: "#fff", statusStrategy: .hooks,
                                    supportsAccounts: true)
                h.launchDefaults = HarnessLaunchDefaults(startIn: HarnessLaunchDefaults.startInTerminal)
                r.d.harnessInfos.append(h)
            }
        }
        let byGlobal = try #require(await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "claude", title: "c")))
        #expect(session(r, byGlobal)?.chatMode == nil)
        r.d.queue.sync {
            var p = r.project
            p.launchDefaults = ["claude": HarnessLaunchDefaults(startIn: HarnessLaunchDefaults.startInChat)]
            r.d.projects[p.id] = p
        }
        let byProject = try #require(await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "claude", title: "d")))
        #expect(session(r, byProject)?.chatMode == true)
        // A coordinator starts in chat unless coordinator chat is off (JOINER_COORDINATOR_CHAT=0).
        let boss = try #require(await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "claude", title: "boss", role: .coordinator)))
        #expect(session(r, boss)?.chatMode == (ChatModePolicy.coordinatorChat ? true : nil))
    }

    @Test func anExplicitTerminalSessionStaysInTheTerminalAcrossAResume() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await start(r, NewSessionRequest(projectID: r.project.id, harnessID: "codex", title: "t", chatMode: false)))
        #expect(session(r, id)?.chatMode == false)
        r.d.queue.sync { r.d.status.conversationIDs[id] = "thread-1" }
        c.send(.stopSession(id: id), id: "stop")
        #expect(waitFor { session(r, id)?.state == .exited })
        c.send(.resumeSession(id: id), id: "resume")
        #expect(reply(c, "resume")?.ok == true)
        #expect(waitFor { session(r, id)?.state != .exited })
        #expect(session(r, id)?.chatMode == false)
        #expect(r.d.queue.sync { r.d.chat.sessions[id] == nil && r.d.live[id] != nil })
        c.send(.stopSession(id: id), id: "stop2")
    }

    /// An ended legacy session (chatMode nil), as a daemon from before chat-first left it.
    func legacySession(_ r: Rig, harness: HarnessID, conversation: String?, transcriptOnDisk: Bool) throws -> SessionID {
        let config = r.dir.appending(path: "claude-config-\(UUID().uuidString)").path
        let account = Account(harnessID: harness, label: "Seat", configDir: config)
        let s = Session(projectID: r.project.id, harnessID: harness, accountID: account.id, title: "old",
                        cwd: r.project.rootPath, state: .exited)
        if transcriptOnDisk, let conversation,
           let path = Daemon.claudeTranscriptPath(configDir: config, cwd: s.cwd, conversationID: conversation) {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: URL(fileURLWithPath: path))
        }
        r.d.queue.sync {
            r.d.accounts[account.id] = account
            r.d.sessions[s.id] = s
            if let conversation { r.d.status.conversationIDs[s.id] = conversation }
        }
        return s.id
    }

    func resume(_ r: Rig, _ id: SessionID) -> Bool {
        let problem = Mutex<String??>(nil)
        r.d.queue.sync { r.d.resume(id) { p in problem.withLock { $0 = .some(p) } } }
        let ok = waitFor { session(r, id)?.state != .exited }
        if let p = problem.withLock({ $0 }), let p { Issue.record("resume: \(p)") }
        if !ok, let s = session(r, id) {
            Issue.record("still ended: runs \(String(describing: s.runs)) reason \(String(describing: s.endReason)) message \(s.lastMessage ?? "-") chatMode \(String(describing: s.chatMode)) answered \(problem.withLock { $0 } != nil)")
        }
        return ok
    }

    @Test func aLegacyClaudeSessionResumesInChatOnlyWhenItsTranscriptIsOnDisk() throws {
        let r = try rig()
        defer { r.d.stop() }
        let saved = try legacySession(r, harness: "claude", conversation: "conv-saved", transcriptOnDisk: true)
        #expect(resume(r, saved))
        #expect(session(r, saved)?.chatMode == true)
        #expect(r.d.queue.sync { r.d.chat.sessions[saved] != nil })

        // Opened and never used: Claude never saved it, so there is nothing to pick up. Terminal, as before.
        let unsaved = try legacySession(r, harness: "claude", conversation: "conv-unsaved", transcriptOnDisk: false)
        #expect(resume(r, unsaved))
        #expect(session(r, unsaved)?.chatMode == nil)
        #expect(r.d.queue.sync { r.d.chat.sessions[unsaved] == nil && r.d.live[unsaved] != nil })

        // A harness that can't adopt a terminal conversation stays in the terminal.
        let pi = try legacySession(r, harness: "pi", conversation: "s1", transcriptOnDisk: false)
        #expect(resume(r, pi))
        #expect(session(r, pi)?.chatMode == nil)
        for id in [saved, unsaved, pi] { r.d.queue.sync { if r.d.chat.sessions[id] != nil { r.d.chatStop(id) } } }
    }

    @Test func harnessInfosCarryTheDriverAndWhereNewAgentsStart() throws {
        let r = try rig()
        defer { r.d.stop() }
        func info(_ id: HarnessID, startIn: String? = nil) -> HarnessInfo {
            var h = HarnessInfo(id: id, displayName: id, glyph: "x", colorHex: "#fff", statusStrategy: .hooks, supportsAccounts: false)
            if let startIn { h.launchDefaults = HarnessLaunchDefaults(startIn: startIn) }
            return h
        }
        let out = r.d.queue.sync {
            r.d.decorateHarnessInfos([info("claude"), info("codex", startIn: "terminal"), info("pi"), info("pi", startIn: "chat"),
                                      info("generic", startIn: "chat")])
        }
        #expect(out[0].chatDriver == "claudePipe" && out[0].startsInChat == true)
        #expect(out[1].chatDriver == "codexStdio" && out[1].startsInChat == false)
        #expect(out[2].chatDriver == "piRPC" && out[2].startsInChat == false)
        #expect(out[3].startsInChat == true)
        #expect(out[4].chatDriver == nil && out[4].startsInChat == false)
        #expect(Daemon.allWelcomeFeatures.contains(DaemonFeature.chatFirst))
    }

    @Test func codexOnASubscriptionGetsAModelItTakes() throws {
        let r = try rig()
        defer { r.d.stop() }
        let req = NewSessionRequest(projectID: r.project.id, harnessID: "codex")
        let sub = Account(harnessID: "codex", label: "ChatGPT", auth: .subscription)
        let key = Account(harnessID: "codex", label: "Key", auth: .apiKey)
        r.d.queue.sync {
            #expect(r.d.launchModelChoice(req, project: r.project, account: sub).model == ChatModePolicy.codexChatGPTModel)
            #expect(r.d.launchModelChoice(req, project: r.project, account: key).model == nil)
            #expect(r.d.launchModelChoice(req, project: r.project, account: nil).model == nil)
            var named = req; named.model = "gpt-6-astra"
            #expect(r.d.launchModelChoice(named, project: r.project, account: sub).model == "gpt-6-astra")
            var p = r.project
            p.launchDefaults = ["codex": HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "gpt-6-terra"))]
            #expect(r.d.launchModelChoice(req, project: p, account: sub).model == "gpt-6-terra")
            // Not Claude: its model comes from Claude's own defaults.
            let claude = NewSessionRequest(projectID: r.project.id, harnessID: "claude")
            #expect(r.d.launchModelChoice(claude, project: r.project, account: sub).model != ChatModePolicy.codexChatGPTModel)
        }
    }

    // MARK: Lifecycle

    @Test func aModelChangeRestartsAnIdleChatSession() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await chatSession(r))
        c.send(.message(sessionID: id, text: "finish"), id: "m")
        #expect(waitFor { session(r, id)?.state == .done })
        let runs = session(r, id)?.runs ?? 1
        c.send(.setSessionModel(id: id, model: "sonnet", effort: nil), id: "model")
        #expect(reply(c, "model")?.ok == true)
        #expect(waitFor { (session(r, id)?.runs ?? 1) > runs && r.d.queue.sync { r.d.chat.sessions[id] != nil } })
        #expect(session(r, id)?.model == "sonnet" && session(r, id)?.chatMode == true)
        c.send(.stopSession(id: id), id: "stop")
    }

    @Test func aModelChangeGoesToADriverThatCanSwitchLive() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await chatSession(r))
        let fake = LiveModelDriver()
        try r.d.chatDrivers.attach(sessionID: id, driver: fake, callbacks: .init())
        r.d.queue.sync {
            guard var s = r.d.sessions[id] else { return }
            s.driverCapabilities = Daemon.wireCapabilities(fake.capabilities, kind: .claudePipe, harness: "claude")
            r.d.sessions[id] = s
        }
        #expect(session(r, id)?.driverCapabilities?.liveModel == true)
        let runs = session(r, id)?.runs
        c.send(.setSessionModel(id: id, model: "haiku", effort: nil), id: "model")
        #expect(reply(c, "model")?.ok == true)
        #expect(fake.models.withLock { $0 } == ["haiku"])
        #expect(session(r, id)?.runs == runs)
        r.d.queue.sync { r.d.chatStop(id) }
    }

    @Test func aWorkingChatSessionHoldsAnUpdateAndRestartsAfterItsTurn() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await chatSession(r))
        #expect(r.d.queue.sync { r.d.workingSessionCount("claude") } == 0)
        let card = try #require(askAndWaitForCard(r, c, id))
        #expect(r.d.queue.sync { r.d.workingSessionCount("claude") } == 1)
        let runs = session(r, id)?.runs
        r.d.queue.sync {
            guard var s = r.d.sessions[id] else { return }
            s.updateWaiting = true
            r.d.sessions[id] = s
            r.d.restartSessionsOntoNewVersion("claude")
        }
        #expect(r.d.queue.sync { r.d.chat.sessions[id]?.restartWhenIdle == true })
        #expect(session(r, id)?.restartPending == true)
        #expect(session(r, id)?.runs == runs)
        // The turn ends: the restart follows, onto the new version.
        c.send(.answer(attentionID: card.id, version: card.version, optionID: "allow", text: nil), id: "a")
        #expect(waitFor { (session(r, id)?.runs ?? 1) > (runs ?? 1) && session(r, id)?.state != .exited })
        #expect(session(r, id)?.updateWaiting == nil)
        c.send(.stopSession(id: id), id: "stop")
    }

    @Test func anIdleOnlyDeliveryToABusyChatSessionFailsAndSendsNothing() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await chatSession(r))
        _ = try #require(askAndWaitForCard(r, c, id))
        let outcome = r.d.queue.sync { r.d.deliver(text: "/cost", to: id, from: .user, requireIdle: true) }
        #expect(outcome == .failed("The agent is busy. Try again when it is idle."))
        usleep(200_000)
        #expect(!written(r).contains("/cost"))
        c.send(.stopSession(id: id), id: "stop")
    }

    @Test func aQueuedMessageSurvivesADriverRestartAndIsSent() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await chatSession(r))
        _ = try #require(askAndWaitForCard(r, c, id))
        c.send(.messageWithMode(sessionID: id, text: "later note", mode: .queue), id: "q")
        #expect(reply(c, "q")?.ok == true)
        #expect(session(r, id)?.queuedMessages?.count == 1)
        let runs = session(r, id)?.runs ?? 1
        c.send(.restartSession(id: id, whenIdle: false), id: "restart")
        #expect(reply(c, "restart")?.ok == true)
        #expect(waitFor { (session(r, id)?.runs ?? 1) > runs })
        #expect(waitFor { written(r).contains("later note") })
        #expect(waitFor { session(r, id)?.queuedMessages == nil })
        c.send(.stopSession(id: id), id: "stop")
    }

    @Test func aProcessThatGoesAwayMidTurnIsRestartedWithItsQueueAndAStopDropsIt() async throws {
        let r = try rig()
        defer { r.d.stop() }
        let c = try client(r)
        let id = try #require(await chatSession(r))
        _ = try #require(askAndWaitForCard(r, c, id))
        c.send(.messageWithMode(sessionID: id, text: "keep me", mode: .queue), id: "q")
        #expect(reply(c, "q")?.ok == true)
        let runs = session(r, id)?.runs ?? 1
        // The driver's process dies under it mid-turn (not a stop). The fake's command line carries the log path.
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", r.log]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        try pgrep.run()
        pgrep.waitUntilExit()
        let pids = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").compactMap { pid_t($0) }
        #expect(!pids.isEmpty)
        for pid in pids { kill(pid, SIGKILL) }
        // Section 4.5: a stop mid-turn is restarted once by itself, and the held message goes out on the new run.
        #expect(waitFor { (session(r, id)?.runs ?? 1) > runs && session(r, id)?.state != .exited })
        #expect(waitFor { written(r).contains("keep me") })
        #expect(r.d.queue.sync { r.d.attention.values.contains { $0.failure != nil } } == false)
        c.send(.stopSession(id: id), id: "stop")
        #expect(waitFor { session(r, id)?.state == .exited })
        #expect(session(r, id)?.queuedMessages == nil)
    }
}

/// Chat sessions run the fake `claude`, terminal ones `sleep`. A third argument keeps the daemon's test-only
/// `--resume` suffix (`launchSpecFor`) off the end of the multi-line script.
struct LifecycleLauncher: SessionLauncher {
    let script: String
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        if session.chatMode == true {
            return LaunchSpec(executable: "/bin/sh", arguments: ["-c", script, "claude"], cwd: project.rootPath, chatDriver: .claudePipe)
        }
        return LaunchSpec(executable: "/bin/sh", arguments: ["-c", "sleep 30", "sh"], cwd: project.rootPath)
    }
}

/// A driver that can switch models while it runs, and records what it was asked.
final class LiveModelDriver: ChatDriver, @unchecked Sendable {
    let capabilities = DriverCapabilities(streaming: true, liveModel: true)
    let events: AsyncStream<DriverEvent>
    private let continuation: AsyncStream<DriverEvent>.Continuation
    let models = Mutex<[String?]>([])

    init() {
        var cont: AsyncStream<DriverEvent>.Continuation?
        events = AsyncStream { cont = $0 }
        guard let cont else { fatalError("AsyncStream did not hand over its continuation") }
        continuation = cont
    }

    func start() throws {}
    func sendUserMessage(_ text: String) throws {}
    func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws {}
    func interrupt() throws {}
    func stop() { continuation.finish() }
    func setModel(_ model: String?, effort: String?) throws { models.withLock { $0.append(model) } }
}
