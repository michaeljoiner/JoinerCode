import Foundation
import CryptoKit
@testable import JoinerRemoteKit
import JoinerProtocol

/// One line of `Tests/Fixtures/wire.tsv`: a name, a tab, and the value as the Swift code writes it.
struct FixtureLine {
    let name: String
    let value: String
    /// Reads `value` back into its type and writes it again. A clean round trip returns `value` unchanged.
    let reencode: (String) throws -> String
}

/// The samples behind `Tests/Fixtures/wire.tsv`. The first 62 lines are the ones Android has checked
/// since before the shared file (`Apps/Android/app/src/test/resources/fixtures.tsv`), same names, same
/// values. Everything is built from fixed values (dates from `t0`, fixed keys and nonces), so the file
/// only changes when an encoder or a sample does.
///
/// Names: `command.*` is a `CommandEnvelope`, `event.*` a `ServerEvent`, `remote.*` a `RemoteMessage`,
/// `model.<Type>[.variant]` one model value. `page.*`, `imageData` and `filePreview` are the older
/// model names Android already uses. `pairing.*` and `push.*` are not JSON (see each sample).
enum WireFixtures {
    static let t0 = Date(timeIntervalSince1970: 1_794_000_000)

    static func encode<T: Encodable>(_ v: T) throws -> String {
        String(decoding: try JoinerWire.encoder.encode(v), as: UTF8.self)
    }

    static func json<T: Codable>(_ name: String, _ v: T) -> FixtureLine {
        let value: String
        do { value = try encode(v) } catch { value = "ENCODE FAILED: \(error)" }
        return FixtureLine(name: name, value: value) { text in
            try encode(try JoinerWire.decoder.decode(T.self, from: Data(text.utf8)))
        }
    }

    // MARK: Shared samples

    static var project: Project {
        var p = Project(id: "p1", name: "JoinerCode", kind: .mac, rootPath: "/Users/o/JoinerCode", createdAt: t0, lastActiveAt: t0)
        p.sortIndex = 2
        return p
    }
    static var s1: Session {
        var s = Session(id: "s1", projectID: "p1", harnessID: "claude", accountID: "a1", title: "kernel", cwd: "/x", state: .ready,
                        lastMessage: "Done.", startedAt: t0, updatedAt: t0.addingTimeInterval(60), pid: 42, residentBytes: 123_456_789_012)
        s.metrics = SessionMetrics(model: "claude-opus-5-5", contextPercent: 41.5)
        s.usageLimit = UsageLimitHold(since: t0, resetsAt: t0.addingTimeInterval(3600))
        s.titleSource = .auto
        s.chatMode = true
        return s
    }
    static var s2: Session {
        var s = Session(id: "s2", projectID: "p1", harnessID: "claude", title: "Coordinator", cwd: "/x", state: .working, startedAt: t0,
                        updatedAt: t0, role: .coordinator)
        s.endReason = nil
        return s
    }
    static var att: Attention {
        var a = Attention(id: "at1", sessionID: "s1", kind: .permission, title: "Bash", detail: "rm -rf build",
                          options: [AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true, role: .allow),
                                    AttentionOption(id: "always", label: "Yes, don't ask again", keystrokes: "2", role: .allowAlways),
                                    AttentionOption(id: "no", label: "No", keystrokes: "\u{1b}", role: .deny)],
                          acceptsText: false, createdAt: t0, version: 3)
        a.risk = .high
        return a
    }
    static var chatSession: Session {
        var s = s1
        s.driverCapabilities = SessionDriverCapabilities(streaming: true, thinking: true, approvals: true, questions: true, planning: true,
                                                         subagents: true, checkpoints: true, interrupt: true, resume: true, steer: true,
                                                         canHandoffToTerminal: true, permissionModes: ["default", "acceptEdits", "plan"])
        s.cacheHitRate = 0.92
        s.permissionMode = "plan"
        s.queuedMessages = [QueuedUserMessage(id: "q1", text: "also add tests", mode: .queue, queuedAt: t0),
                            QueuedUserMessage(id: "q2", text: "use the new API", mode: .steer, queuedAt: t0.addingTimeInterval(5))]
        return s
    }
    /// A chat session with one background command running and one that failed.
    static var backgroundSession: Session {
        var s = s1
        s.chatMode = true
        s.backgroundTasks = [
            SessionBackgroundTask(id: "toolu_1", taskID: "b42", kind: .shell, title: "Run the full test suite", command: "swift test",
                                  status: .running, startedAt: t0, hasOutput: true),
            SessionBackgroundTask(id: "toolu_2", taskID: "b43", kind: .shell, title: "npm run build", command: "npm run build",
                                  status: .failed, startedAt: t0, endedAt: t0.addingTimeInterval(42), exitCode: 1,
                                  summary: "Background command failed with exit code 1", hasOutput: true),
        ]
        return s
    }
    static var planAttention: Attention {
        var a = Attention(id: "at4", sessionID: "s1", kind: .permission, title: "Ready to code?", options: [
            AttentionOption(id: "allow", label: "Approve", keystrokes: "", isPrimary: true, role: .allow),
            AttentionOption(id: "deny", label: "Keep planning", keystrokes: "", role: .deny)], createdAt: t0)
        a.responseCapability = "live"
        a.planMarkdown = "## Plan\n1. Add the wire types\n2. Wire the store"
        return a
    }
    static var showcasePage: SavedPage {
        SavedPage(id: "pg3", title: "Launch plan", path: "launch-plan.md", kind: .html, size: 5_200, createdAt: t0, updatedAt: t0, projectID: "p1",
                  projectName: "app", agentTitle: "Reader", type: "plan", summary: "Three steps to ship", version: 2,
                  versions: [.init(number: 2, at: t0, size: 5_200), .init(number: 1, at: t0, size: 4_100)], sessionID: "s1")
    }
    static var tournamentRun: TournamentRunSummary {
        TournamentRunSummary(
            prompt: "Fix the flaky parser test",
            ranked: [TournamentCandidateSummary(slot: tournamentRequest.slots[0], worktreePath: "/x/.joiner/worktrees/t1", branch: "tournament/slot1",
                                                diffBytes: 812, testPassed: true, elapsedSeconds: 94.5, estimatedCostUSD: 0.42, judgeScore: 88, judgeNotes: "Smallest fix."),
                     TournamentCandidateSummary(slot: tournamentRequest.slots[1], worktreePath: "/x/.joiner/worktrees/t2", branch: "tournament/slot2",
                                                diffBytes: 0, testPassed: false, failureReason: "Candidate produced an empty diff.")],
            winnerID: "slot1", judgeInvokedCount: 1, cleanedWorktrees: ["/x/.joiner/worktrees/t2"],
            runID: "run1", status: "done", projectID: "p1")
    }
    static var telemetry: TelemetryReport {
        TelemetryReport(rows: [
            TelemetryReportRow(key: "s1", kind: "session", harnessID: "claude", cacheHitPercent: 92.5, harnessTaxPercent: 6.1, costUSD: 1.25,
                               passes: 5, costPerPass: 0.25, meanTurnLatencyMs: 2300, turns: 12, inputTokens: 1200, outputTokens: 800, cacheReadTokens: 15000),
            TelemetryReportRow(key: "codex", kind: "harness", cacheHitPercent: 40)], since: t0)
    }
    static let tournamentRequest = TournamentRequest(
        projectID: "p1", prompt: "Fix the flaky parser test",
        slots: [TournamentSlot(id: "slot1", harnessID: "claude", model: "opus", effort: "high"), TournamentSlot(id: "slot2", harnessID: "codex")],
        maxParallel: 2, cleanupLosers: true)
    static let checkpoint = TurnCheckpointSummary(sessionID: "s1", turn: 2, refName: "refs/joiner/turns/s1/000002", commitSHA: "9fceb02d0ae598e95dc970b74767f19372d61af8",
                                                  treeSHA: "4b825dc642cb6eb9a060e54bf8d69288fbee4904", createdAt: t0, filesChanged: 3, additions: 40, deletions: 7)
    static let harness = HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "sparkle", colorHex: "#D97757", installed: true,
                                     installedVersion: "2.1.0", statusStrategy: .hooks, supportsAccounts: true)
    static var chatHarness: HarnessInfo {
        var h = HarnessInfo(id: "agy", displayName: "Antigravity", glyph: "a.circle", colorHex: "#4285F4", installed: true,
                            installedVersion: "1.4.2", statusStrategy: .hooks, supportsAccounts: false)
        h.chatDriver = "acp"
        h.startsInChat = true
        h.launchDefaults = HarnessLaunchDefaults(startIn: "chat")
        return h
    }
    static var failureCard: Attention {
        var a = Attention(id: "auth-a1", sessionID: "s1", kind: .error, title: "Max is not logged in", detail: "2 agents are waiting",
                          options: [AttentionOption(id: ChatFailure.retryOption, label: "Retry", keystrokes: "", isPrimary: true, role: .other),
                                    AttentionOption(id: ChatFailure.dismissOption, label: "Dismiss", keystrokes: "", role: .other)],
                          createdAt: t0, version: 2)
        a.failure = ChatFailure(kind: ChatFailure.auth, accountID: "a1", detail: "Invalid API key. Please run /login")
        return a
    }
    static let account = Account(id: "a1", harnessID: "claude", label: "Max", colorHex: "#D97757")
    static var proposal: Proposal {
        Proposal(id: "pr1", projectID: "p1", sessionID: "s2", kind: .idea, title: "Start two workers", body: "Why",
                 tasks: ["A"], spawn: [SpawnRequest(harnessID: "claude", title: "worker", prompt: "do it")], createdAt: t0)
    }
    static let sub = Subagent(id: "sa1", sessionID: "s1", title: "Research", kind: "Explore", startedAt: t0, toolCount: 3)
    static var state: FullState {
        FullState(projects: [project], accounts: [account], sessions: [s1, s2], attention: [att], harnesses: [harness],
                  proposals: [proposal], subagents: ["s1": [sub]])
    }
    static var task: BoardTask {
        BoardTask(id: "t1", projectID: "p1", number: 4, title: "Add the Builds page", body: "See PLAN", status: .inProgress,
                  assignee: "s1", createdBy: "s2", createdAt: t0, updatedAt: t0.addingTimeInterval(5))
    }
    static let claim = FileClaim(id: "c1", projectID: "p1", sessionID: "s1", pattern: "Sources/JoinerProtocol/**",
                                 expiresAt: Date(timeIntervalSince1970: 1_794_000_600))
    static let device = DeviceInfo(id: "dev1", name: "Sam's iPhone", model: "iPhone18,1", pairedAt: t0,
                                   lastSeenAt: Date(timeIntervalSince1970: 1_794_000_300), lastAddress: "100.64.0.7",
                                   readOnly: false, pushEnabled: true, online: true)
    static var system: SystemSnapshot {
        SystemSnapshot(timestamp: t0, memoryTotalBytes: 25_769_803_776, memoryUsedBytes: 17_179_869_184, memoryPressure: .normal,
                       swapUsedBytes: 0, cpuUsage: 0.25, loadAverage1m: 2.5, thermal: .nominal, diskFreeBytes: 24_000_000_000,
                       devices: [DeviceLease(id: "sim1", platform: .ios, name: "iPhone 18", holderSessionID: "s1", since: t0)],
                       maxDevices: 2,
                       heavyJobs: [HeavyJob(id: "j1", kind: .xcodebuild, command: "xcodebuild test", sessionID: "s1", phase: .running,
                                            startedAt: t0)],
                       verdict: AdmissionVerdict(level: .caution, reasons: ["RAM 16 of 24 GB"]))
    }

    // Remote builds.
    static let host = HostInfo(os: HostInfo.mac, osVersion: "26.1", name: "Mac mini", arch: "arm64")
    static let buildHost = BuildHost(name: "studio", hostname: "STUDIO-PC.local", user: "sam", keyPath: "~/.ssh/joinercode_buildhost",
                                     port: 22, enabled: true, remoteRoot: "~/JoinerBuilds", os: HostInfo.windows, shell: "pwsh")
    static let health = BuildHostHealth(name: "studio", reachable: true, checkedAt: t0, freeDiskBytes: 512_000_000_000,
                                        memoryFreePercent: 63, memoryTotalBytes: 68_719_476_736, onACPower: true, thermal: "nominal",
                                        busyWith: "cargo build", busySince: t0, home: "C:\\Users\\sam", warnings: ["no Xcode"],
                                        os: HostInfo.windows, osVersion: "10.0.26100", cpuCount: 24, cpuLoadPercent: 37,
                                        tools: ["cargo": "1.91.0", "dotnet": "9.0.100", "msvc": "19.44", "node": "24.1.0"],
                                        mirrorBytes: 3_221_225_472)
    static let job = RemoteJob(id: "job1", host: "studio", projectID: "p1", sessionID: "s1", sessionTitle: "kernel",
                               label: "cargo build", command: "cargo build --release", cwd: "/Users/o/JoinerCode", phase: .succeeded,
                               queuedAt: t0, startedAt: t0.addingTimeInterval(2), endedAt: t0.addingTimeInterval(95), exitCode: 0,
                               syncFiles: 412, syncBytes: 8_388_608, pulled: ["target/release/joinerd.exe"], error: nil,
                               tail: "Finished `release` profile in 1m 31s")
    static let queuedJob = RemoteJob(id: "job2", host: "studio", label: "xcodebuild test", command: "xcodebuild test -scheme App",
                                     cwd: "/Users/o/App", queuedAt: t0.addingTimeInterval(100))
    static let hostState = BuildHostState(host: buildHost, health: health, activeJobID: "job1")
    static let routing = BuildRouting(mode: .prefer, host: "studio")

    static var pushKey: Data { Data(repeating: 7, count: 32) }
    static var pushContent: PushContent {
        PushContent(title: "kernel", body: "Wants to run rm", category: "PERMISSION", attentionID: "at1", attentionVersion: 3,
                    sessionID: "s1", risk: .low, options: [.init(id: "yes", label: "Yes")], allowOptionID: "yes", denyOptionID: "no")
    }
    /// The nonce of the `push.sealed` line Android has always checked, so that value stays the same.
    static let pushNonce = Data([0x8a, 0x2f, 0x64, 0x27, 0x7c, 0x88, 0x78, 0x38, 0x05, 0x50, 0x8b, 0x17])
    static var macKey: Data { Data((0..<32).map { UInt8($0) }) }

    // MARK: Lines

    static var lines: [FixtureLine] {
        androidLines + commandLines.map { json($0.0, $0.1) } + eventLines.map { json($0.0, $0.1) }
            + remoteLines.map { json($0.0, $0.1) } + modelLines + cryptoLines
    }

    /// The 62 lines from `Apps/Android/app/src/test/resources/make-fixtures.swift`, in its order.
    static var androidLines: [FixtureLine] {
        var hookCard = Attention(id: "at2", sessionID: "s1", kind: .permission, title: "Allow Edit?", detail: "/x/a.swift\n-old\n+new",
                                 options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "", isPrimary: true, role: .allow),
                                           AttentionOption(id: "always", label: "Always allow", keystrokes: "", role: .allowAlways),
                                           AttentionOption(id: "deny", label: "Deny", keystrokes: "", role: .deny)],
                                 acceptsText: false, createdAt: t0, version: 1)
        hookCard.risk = .high
        hookCard.request = AttentionRequest(tool: "Edit", path: "/x/a.swift", diff: "-old\n+new", agentID: "ag1", agentType: "Explore",
                                            promptID: "pr-1")
        var question = Attention(id: "at3", sessionID: "s1", kind: .question, title: "Which color?",
                                 options: [AttentionOption(id: "o0", label: "☐ Red", keystrokes: ""),
                                           AttentionOption(id: "done", label: "Done", keystrokes: "")],
                                 acceptsText: true, createdAt: t0, version: 2)
        question.pageID = "pg3"; question.pageTitle = "Launch plan"
        question.risk = .low
        question.request = AttentionRequest(tool: "AskUserQuestion", promptID: "pr-1", multiSelect: true)

        var tool = ReadableTurn(id: "t1", kind: .tool, text: "Bash ls", at: t0, tool: "Bash",
                                images: [ReadableImage(id: "img1", mediaType: "image/png", width: 10, height: 20)],
                                call: ReadableToolCall(input: "ls", output: "a\nb", truncated: true))
        tool.call?.peer = nil
        var peerOut = ReadableTurn(id: "t2", kind: .tool, text: "message_send", at: t0, tool: "mcp__joiner__message_send",
                                   call: ReadableToolCall(input: "Ship it"))
        peerOut.call?.peer = ReadablePeer(name: "kernel", direction: .outgoing)
        let turns = [
            ReadableTurn(id: "u1", kind: .owner, text: "Hello", at: t0),
            ReadableTurn(id: "a1", kind: .agent, text: "**Hi** there", at: t0, streaming: true),
            tool, peerOut,
            ReadableTurn(id: "e1", kind: .event, text: "From kernel", at: t0,
                         event: ReadableEvent(style: .peer, peer: ReadablePeer(name: "kernel", direction: .incoming))),
            ReadableTurn(id: "e2", kind: .event, text: "/model opus", at: t0, event: ReadableEvent(style: .command, body: "Set model")),
        ]

        let ev: [(String, ServerEvent)] = [
            ("event.snapshot", .snapshot(state)),
            ("event.sessionUpserted", .sessionUpserted(s2)),
            ("event.sessionRemoved", .sessionRemoved(id: "s2")),
            ("event.attentionRaised", .attentionRaised(att)),
            ("event.attentionResolved", .attentionResolved(id: "at1", by: .mac)),
            ("event.reply", .reply(requestID: "r1", ok: true, error: nil, payloadJSON: #"{"delivery":"queued"}"#)),
            ("event.replyError", .reply(requestID: "r2", ok: false, error: "stale answer")),
            ("event.turnsChanged", .turnsChanged(sessionID: "s1")),
            ("event.subagents", .subagents(sessionID: "s1", [sub])),
            ("event.proposalUpserted", .proposalUpserted(proposal)),
            ("event.claims", .claims(projectID: "p1", [])),
            ("event.hookPermission", .attentionRaised(hookCard)),
            ("event.hookQuestion", .attentionRaised(question)),
            ("event.deliverySending", .messageDelivery(MessageDelivery(id: "d1", sessionID: "s1", text: "hi", sentAt: t0))),
            ("event.deliveryDelivered", .messageDelivery(MessageDelivery(id: "d1", sessionID: "s1", state: .delivered, text: "hi",
                                                                         sentAt: t0, updatedAt: t0.addingTimeInterval(2), promptID: "pr-1"))),
            ("event.deliveryNotDelivered", .messageDelivery(MessageDelivery(id: "d2", sessionID: "s1", state: .notDelivered, text: "yo",
                                                                            sentAt: t0, updatedAt: t0.addingTimeInterval(20),
                                                                            reason: "The agent never took it."))),
            ("event.turnStart", .turnMarker(TurnMarker(sessionID: "s1", kind: .start, at: t0, promptID: "pr-1"))),
            ("event.turnEndFailed", .turnMarker(TurnMarker(sessionID: "s1", kind: .end, at: t0.addingTimeInterval(30), promptID: "pr-1",
                                                           failed: true))),
            ("event.agentNotification", .agentNotification(AgentNotification(sessionID: "s1", title: "Claude Code",
                                                                             body: "Claude needs your permission", at: t0))),
            ("event.agentNotificationOSC9", .agentNotification(AgentNotification(sessionID: "s1", body: "Build done", at: t0))),
            ("event.replyDelivery", .reply(requestID: "r1", ok: true, error: nil, payloadJSON: #"{"delivery":"typed","deliveryID":"d1"}"#)),
            ("event.replyReadOnly", .reply(requestID: "r9", ok: false, error: "this device is read-only")),
            ("event.snapshotDeliveries", .snapshot(FullState(deliveries: [MessageDelivery(id: "d1", sessionID: "s1", text: "hi", sentAt: t0)]))),
        ]
        var out = ev.map { json($0.0, $0.1) }
        out.append(json("command.sendInput", CommandEnvelope(requestID: "r20", command: .sendInput(sessionID: "s1", text: "\u{1b}[A"))))
        let remote: [(String, RemoteMessage)] = [
            ("remote.welcomeReadOnly", .welcome(RemoteWelcome(runID: "run1", resumed: true, readOnly: true))),
            ("remote.welcome", .welcome(RemoteWelcome(runID: "run1", resumed: false, readOnly: false))),
            ("remote.event", .event(seq: 7, event: .turnsChanged(sessionID: "s1"))),
            ("remote.notPaired", .error(RemoteMessage.notPairedReason)),
            ("remote.pairingAccepted", .pairingAccepted(deviceID: "dev1", pushKey: pushKey)),
            ("remote.pairingRejected", .pairingRejected(reason: "Declined on the Mac.")),
            ("remote.pong", .pong(id: 5)),
            ("remote.attachFailed", .attachFailed(sessionID: "s1", reason: "limit")),
            ("remote.hello", .hello(RemoteHello(appVersion: "1.1.0", resume: RemoteResume(runID: "run1", seq: 7)))),
            ("remote.helloFresh", .hello(RemoteHello(appVersion: "1.1.0"))),
            ("remote.ping", .ping(id: 9)),
            ("remote.pairingProof", .pairingProof),
            ("remote.command", .command(CommandEnvelope(requestID: "r1", command: .message(sessionID: "s1", text: "hi")))),
        ]
        out += remote.map { json($0.0, $0.1) }
        let cmd: [(String, CommandEnvelope)] = [
            ("command.message", CommandEnvelope(requestID: "r1", command: .message(sessionID: "s1", text: "hi"))),
            ("command.answer", CommandEnvelope(requestID: "r2", command: .answer(attentionID: "at1", version: 3, optionID: "no", text: nil))),
            ("command.answerText", CommandEnvelope(requestID: "r3", command: .answer(attentionID: "at1", version: 3, optionID: nil, text: "go"))),
            ("command.readableTurns", CommandEnvelope(requestID: "r4", command: .readableTurns(sessionID: "s1",
                                                                                               after: ReadableCursor.delta(since: "e.4", after: "t1")))),
            ("command.readableTurnsFirst", CommandEnvelope(requestID: "r5", command: .readableTurns(sessionID: "s1", after: nil))),
            ("command.subagentTurns", CommandEnvelope(requestID: "r6", command: .subagentTurns(sessionID: "s1", subagentID: "sa1", after: nil))),
            ("command.readableImage", CommandEnvelope(requestID: "r7", command: .readableImage(sessionID: "s1", subagentID: nil, imageID: "img1"))),
            ("command.readFile", CommandEnvelope(requestID: "r8", command: .readFile(sessionID: "s1", path: "out/index.html"))),
            ("command.listAgentFiles", CommandEnvelope(requestID: "r8b", command: .listAgentFiles(sessionID: "s1"))),
            ("command.resolveProposal", CommandEnvelope(requestID: "r9", command: .resolveProposal(id: "pr1", approve: true))),
            ("command.stopSession", CommandEnvelope(requestID: "r10", command: .stopSession(id: "s1"))),
            ("command.restartSession", CommandEnvelope(requestID: "r11", command: .restartSession(id: "s1", whenIdle: false))),
            ("command.resumeSession", CommandEnvelope(requestID: "r12", command: .resumeSession(id: "s1"))),
            ("command.renameSession", CommandEnvelope(requestID: "r13", command: .renameSession(id: "s1", title: "new"))),
            ("command.sessionAction", CommandEnvelope(requestID: "r14", command: .sessionAction(sessionID: "s1", action: .handOff))),
            ("command.revokeDevice", CommandEnvelope(requestID: "r15", command: .revokeDevice(id: "dev1"))),
            ("command.newSession", CommandEnvelope(requestID: "r16", command: .newSession(NewSessionRequest(projectID: "p1", harnessID: "claude",
                                                                                                           initialPrompt: "go")))),
        ]
        out += cmd.map { json($0.0, $0.1) }
        out += [
            json("page.full", ReadableTurnsPage(available: true, turns: turns, cursor: "e2", hasEarlier: true, revision: "e.1")),
            json("page.delta", ReadableTurnsPage(available: true,
                                                 turns: [ReadableTurn(id: "a1", kind: .agent, text: " more", at: t0, streaming: true, textFrom: 12)],
                                                 cursor: "e2", revision: "e.2", order: ["u1", "a1", "t1", "t2", "e1", "e2"])),
            json("page.unavailable", ReadableTurnsPage.unavailable("No transcript yet.")),
            json("imageData", ReadableImageData(mediaType: "image/png", data: "iVBORw0KGgo=")),
            json("filePreview", FilePreview(path: "out/a.md", kind: .markdown, mediaType: "text/markdown", text: "# Hi")),
            json("model.FilePreview.file", FilePreview(path: "/Users/o/Desktop/plan.docx", kind: .file,
                                                       mediaType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                                                       data: "UEsDBA==")),
            json("model.AgentFile", [AgentFile(path: "/Users/o/Code/app/report.html", size: 18_432, modified: t0, kind: .html, written: true),
                                     AgentFile(path: "/Users/o/Code/app/out/chart.png", size: 90_112, modified: t0, kind: .image)]),
        ]
        // Pairing QR and code, as JoinerRemoteKit makes them.
        let qr = PairingPayload(macName: "Mac mini", macPublicKey: macKey, hosts: ["mac.tail1.ts.net", "100.64.0.1"], port: 7651,
                                secret: Data((0..<32).map { UInt8(255 - $0) }), expiresAt: Date(timeIntervalSince1970: 1_794_000_120))
        out.append(qrLine("pairing.qr", qr))
        let hh = Data((0..<32).map { UInt8($0 * 3 % 256) })
        out.append(FixtureLine(name: "pairing.code", value: PairingCode.code(handshakeHash: hh)) { _ in PairingCode.code(handshakeHash: hh) })
        out.append(FixtureLine(name: "pairing.fingerprint", value: PairingCode.computerID(publicKey: macKey)) { _ in
            PairingCode.computerID(publicKey: macKey)
        })
        out.append(sealedLine("push.sealed", pushContent))
        return out
    }

    static func qrLine(_ name: String, _ p: PairingPayload) -> FixtureLine {
        FixtureLine(name: name, value: p.qrString) { text in
            guard let back = PairingPayload(qrString: text) else { throw FixtureError.unreadable(name) }
            return back.qrString
        }
    }

    /// Base64 of nonce + ciphertext + tag (`RemotePush.seal`) under `pushKey` with `pushNonce`. The
    /// round trip opens it with the key and seals the content again with the nonce it carries.
    static func sealedLine(_ name: String, _ content: PushContent) -> FixtureLine {
        let value: String
        do {
            value = try RemotePush.seal(content, pushKey: pushKey, nonce: try AES.GCM.Nonce(data: pushNonce))
        } catch { value = "SEAL FAILED: \(error)" }
        return FixtureLine(name: name, value: value) { text in
            guard let opened = RemotePush.open([RemotePush.sealedKey: text], pushKey: pushKey),
                  let combined = Data(base64Encoded: text), combined.count > 12 else { throw FixtureError.unreadable(name) }
            return try RemotePush.seal(opened, pushKey: pushKey, nonce: try AES.GCM.Nonce(data: combined.prefix(12)))
        }
    }

    enum FixtureError: Error { case unreadable(String) }

    // MARK: One line per case

    static var commandLines: [(String, CommandEnvelope)] {
        let cmds: [(String, Command)] = [
            ("hello", .hello(ClientHello(client: .ios, clientVersion: "1.4.0", live: true))),
            ("helloWindows", .hello(ClientHello(client: .windows, clientVersion: "0.1.0", live: true, subscribe: true))),
            ("upsertProject", .upsertProject(project)),
            ("removeProject", .removeProject(id: "p1")),
            ("listFolders", .listFolders(path: "/Users/o/Code")),
            ("addProject", .addProject(path: "/Users/o/Code/new", create: true)),
            ("backgroundWork", .backgroundWork),
            ("upsertAccount", .upsertAccount(account)),
            ("removeAccount", .removeAccount(id: "a1")),
            ("stopSessionAgain", .stopSession(id: "s2")),
            ("removeSession", .removeSession(id: "s2")),
            ("setSessionAutoTitle", .setSessionAutoTitle(id: "s1", enabled: true)),
            ("setSessionModel", .setSessionModel(id: "s1", model: "opus", effort: "high")),
            ("createPairingOffer", .createPairingOffer),
            ("confirmPairing", .confirmPairing(requestID: "pq1", accept: true)),
            ("listDevices", .listDevices),
            ("setDeviceReadOnly", .setDeviceReadOnly(id: "dev1", readOnly: true)),
            ("remoteNetworkStatus", .remoteNetworkStatus),
            ("setVisibility", .setVisibility(visible: false)),
            ("resize", .resize(sessionID: "s1", cols: 120, rows: 40)),
            ("checkHarnessUpdates", .checkHarnessUpdates),
            ("updateHarness", .updateHarness(id: "claude")),
            ("harnessReleaseNotes", .harnessReleaseNotes(id: "claude")),
            ("setHarnessAutoUpdate", .setHarnessAutoUpdate(id: "claude", enabled: false)),
            ("setHarnessLaunchDefaults", .setHarnessLaunchDefaults(id: "claude", defaults: HarnessLaunchDefaults(
                worker: RoleLaunchDefaults(model: "sonnet", effort: "medium"), coordinator: RoleLaunchDefaults(model: "opus", effort: "high")))),
            ("setAdmissionPolicy", .setAdmissionPolicy(.recommended)),
            ("heavyJobAction", .heavyJobAction(id: "j1", action: .moveTop)),
            ("callTool", .callTool(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"device":"iPhone 18"}"#)),
            ("toolResponse", .toolResponse(requestID: "tr1", ok: true, contentJSON: #"[{"type":"text","text":"ok"}]"#)),
            ("upsertTask", .upsertTask(task)),
            ("removeTask", .removeTask(id: "t1")),
            ("editProposal", .editProposal(proposal)),
            ("listChanges", .listChanges(sessionID: "s1")),
            ("fileDiff", .fileDiff(sessionID: "s1", path: "Sources/a.swift")),
            ("sendReview", .sendReview(sessionID: "s1", comments: [ReviewComment(id: "rc1", path: "Sources/a.swift", line: 12, text: "Rename this")],
                                       note: "Two small things")),
            ("prAction", .prAction(sessionID: "s1", action: .create)),
            ("instructionStack", .instructionStack(projectID: "p1", harnessID: "claude", accountID: "a1")),
            ("lintInstructions", .lintInstructions(projectID: "p1")),
            ("applyLintFix", .applyLintFix(projectID: "p1", fixID: "dup-rule")),
            ("sideQuestion", .sideQuestion(sessionID: "s1", text: "Which file holds the parser?")),
            ("writeInstructionFile", .writeInstructionFile(projectID: "p1", path: "CLAUDE.md", content: "# Rules\n")),
            ("instructionHistory", .instructionHistory(projectID: "p1", path: "CLAUDE.md")),
            ("uploadAttachment", .uploadAttachment(name: "photo.jpg", base64: "/9j/4AAQ")),
            ("listTranscripts", .listTranscripts(projectID: "p1", query: "parser")),
            ("transcriptTurns", .transcriptTurns(projectID: "p1", transcriptID: "tx1", after: nil)),
            ("openTranscript", .openTranscript(projectID: "p1", transcriptID: "tx1", fork: true)),
            ("transcriptCheckpoints", .transcriptCheckpoints(projectID: "p1", transcriptID: "tx1")),
            ("rewindTranscript", .rewindTranscript(projectID: "p1", transcriptID: "tx1", checkpointID: "cp1", restoreFiles: true)),
            ("usageReport", .usageReport(UsageReportRequest(from: t0, to: t0.addingTimeInterval(7 * 86400), timeZoneID: "America/Los_Angeles"))),
            ("searchConversation", .searchConversation(ConversationSearchRequest(sessionID: "s1", query: "parser", limit: 20))),
            // Remote builds.
            ("buildHosts", .buildHosts(refresh: true)),
            ("buildHostsCached", .buildHosts(refresh: nil)),
            ("upsertBuildHost", .upsertBuildHost(host: buildHost)),
            ("removeBuildHost", .removeBuildHost(name: "studio")),
            ("testBuildHost", .testBuildHost(name: "studio")),
            ("generateBuildHostKey", .generateBuildHostKey),
            ("remoteJobs", .remoteJobs(limit: 50)),
            ("remoteJobLog", .remoteJobLog(jobID: "job1", fromByte: 4096)),
            ("remoteJobLogStart", .remoteJobLog(jobID: "job1", fromByte: nil)),
            ("watchRemoteJob", .watchRemoteJob(jobID: "job1", on: true)),
            ("cancelRemoteJob", .cancelRemoteJob(jobID: "job1")),
            ("setBuildRouting", .setBuildRouting(projectID: "p1", routing: routing)),
            ("setBuildRoutingDefault", .setBuildRouting(projectID: "p1", routing: nil)),
            ("cleanBuildHostMirrors", .cleanBuildHostMirrors(name: "studio")),
            // Reader v2.
            ("interruptSession", .interruptSession(id: "s1")),
            ("messageWithMode", .messageWithMode(sessionID: "s1", text: "also add tests", mode: .steer)),
            ("editQueuedMessage", .editQueuedMessage(sessionID: "s1", messageID: "q1", text: "also add docs")),
            ("editQueuedMessageCancel", .editQueuedMessage(sessionID: "s1", messageID: "q1", text: nil)),
            ("handoffSession", .handoffSession(id: "s1", toChatMode: false)),
            ("listCheckpoints", .listCheckpoints(sessionID: "s1")),
            ("checkpointDiff", .checkpointDiff(sessionID: "s1", fromRef: "refs/joiner/turns/s1/000001", toRef: "refs/joiner/turns/s1/000002")),
            ("checkpointDiffToWorktree", .checkpointDiff(sessionID: "s1", fromRef: "refs/joiner/turns/s1/000001", toRef: nil)),
            ("restoreCheckpoint", .restoreCheckpoint(sessionID: "s1", refName: "refs/joiner/turns/s1/000001")),
            ("startTournament", .startTournament(tournamentRequest)),
            ("telemetryReport", .telemetryReport(sessionID: "s1")),
            ("telemetryReportAll", .telemetryReport(sessionID: nil)),
            ("listTournaments", .listTournaments),
            ("mergeTournamentWinner", .mergeTournamentWinner(runID: "run1", candidateID: "slot1")),
            ("setPermissionMode", .setPermissionMode(sessionID: "s1", mode: "plan")),
            ("forkFromCheckpoint", .forkFromCheckpoint(sessionID: "s1", refName: "refs/joiner/turns/s1/000002")),
            // Chat first: false asks for a terminal; nil (the older line) leaves it to the daemon.
            ("newSession.terminal", .newSession(NewSessionRequest(projectID: "p1", harnessID: "codex", initialPrompt: "go", chatMode: false))),
            // A phone's first page, capped at 50 turns (the cap rides in the delta cursor's `since` slot).
            ("readableTurnsFirstLimited", .readableTurns(sessionID: "s1", after: ReadableCursor.delta(since: nil, after: nil, limit: 50))),
            ("backgroundTaskOutput", .backgroundTaskOutput(sessionID: "s1", taskID: "b42", maxBytes: 65536)),
            ("listPages", .listPages),
            ("readPage", .readPage(id: "pg1")),
            ("readPage.version", .readPage(id: "pg1", version: 2)),
            ("removePage", .removePage(id: "pg1")),
            ("resolveLink", .resolveLink(sessionID: "s1", tap: LinkTap(rows: ["See the gallery", "below"], row: 0, offset: 8))),
            ("resolveLinkAddress", .resolveLink(sessionID: "s1", tap: LinkTap(address: "out/index.html"))),
            ("listLinks", .listLinks(sessionID: "s1")),
            ("listLinkedFolder", .listLinkedFolder(sessionID: "s1", path: "/Users/o/Code/app/out")),
            ("readLinked", .readLinked(sessionID: "s1", request: LinkedRequest(address: "file:///Users/o/Code/app/out/a.png", offset: 0, length: 1_048_576, maxPixels: 2400))),
        ]
        return cmds.enumerated().map { i, c in ("command." + c.0, CommandEnvelope(requestID: "c\(i + 1)", command: c.1)) }
    }

    static var eventLines: [(String, ServerEvent)] {
        var routed = project
        routed.buildRouting = routing
        // A request in the agent's words, with its rule, for something that can't be undone.
        var destructive = Attention(id: "at9", sessionID: "s1", kind: .permission, title: "Allow Bash?", detail: "rm -rf build",
                                    options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "", role: .allow),
                                              AttentionOption(id: "always", label: "Always allow", keystrokes: "", role: .allowAlways),
                                              AttentionOption(id: "deny", label: "Deny", keystrokes: "", isPrimary: true, role: .deny)],
                                    acceptsText: true, createdAt: t0, version: 1)
        destructive.risk = .high
        destructive.request = AttentionRequest(tool: "Bash", command: "rm -rf build")
        destructive.request?.summary = "Delete the old build folder"
        destructive.request?.reason = "The cached products are from the wrong SDK."
        destructive.request?.alwaysRule = "Bash(rm -rf build) in this project"
        destructive.request?.destructive = true
        let ev: [(String, ServerEvent)] = [
            ("attentionRaisedDestructive", .attentionRaised(destructive)),
            ("welcome", .welcome(wireVersion: 1, daemonVersion: "1.4.0", features: [DaemonFeature.visibility])),
            ("welcomeOld", .welcome(wireVersion: 1, daemonVersion: "1.0.0")),
            ("welcomeV2", .welcome(wireVersion: 1, daemonVersion: "1.5.0",
                                   features: [DaemonFeature.visibility, DaemonFeature.readerDeltaPush, DaemonFeature.chatDriversV2])),
            ("readerDelta", .readerDelta(sessionID: "s1", seq: 12, page: ReadableTurnsPage(
                available: true, turns: [ReadableTurn(id: "a1", kind: .agent, text: " world", at: t0, streaming: true, textFrom: 5)],
                cursor: "a1", revision: "e.12", order: ["u1", "a1"]))),
            ("sessionUpsertedChatV2", .sessionUpserted(chatSession)),
            ("attentionRaisedPlan", .attentionRaised(planAttention)),
            ("tournamentUpdated", .tournamentUpdated(tournamentRun)),
            ("pageUpserted", .pageUpserted(showcasePage)),
            ("pageRemoved", .pageRemoved(id: "pg1")),
            ("snapshotHost", .snapshot(FullState(projects: [routed], host: host, buildHosts: [hostState], remoteJobs: [job, queuedJob]))),
            ("projectUpserted", .projectUpserted(routed)),
            ("projectRemoved", .projectRemoved(id: "p1")),
            ("accountUpserted", .accountUpserted(account)),
            ("accountRemoved", .accountRemoved(id: "a1")),
            ("attentionResolvedWindows", .attentionResolved(id: "at1", by: .windows)),
            ("harnesses", .harnesses([harness])),
            ("system", .system(system)),
            ("policy", .policy(.recommended)),
            ("output", .output(sessionID: "s1", base64: "G1sxbWhpG1swbQ==")),
            ("toolRequest", .toolRequest(requestID: "tq1", sessionID: "s1", name: "browser_open", argumentsJSON: #"{"url":"http://localhost:3000"}"#)),
            ("toolResult", .toolResult(requestID: "c1", ok: true, contentJSON: #"[{"type":"text","text":"booted"}]"#)),
            ("taskUpserted", .taskUpserted(task)),
            ("taskRemoved", .taskRemoved(id: "t1")),
            ("claimsSome", .claims(projectID: "p1", [claim])),
            ("proposalRemoved", .proposalRemoved(id: "pr1")),
            ("devices", .devices([device])),
            ("pairingRequest", .pairingRequest(PairingRequest(id: "pq1", deviceName: "Pixel 10", model: "Pixel 10 Pro", code: "041005", createdAt: t0))),
            ("pairingResolved", .pairingResolved(id: "pq1")),
            ("remoteNetwork", .remoteNetwork(RemoteNetworkStatus(state: .running, dnsName: "mac.tail1.ts.net", addresses: ["100.64.0.1"]))),
            ("subagentTurnsChanged", .subagentTurnsChanged(sessionID: "s1", subagentID: "sa1")),
            ("localNetwork", .localNetwork(LocalNetworkStatus(blocked: true, checkedAt: t0))),
            ("daemonAccess", .daemonAccess(DaemonAccess(fullDiskAccess: false, executablePath: "/Applications/JoinerCode.app/Contents/MacOS/joinerd"))),
            ("buildHosts", .buildHosts(hosts: [hostState, BuildHostState(host: BuildHost(name: "mini", hostname: "mini.local"))])),
            ("remoteJobUpserted", .remoteJobUpserted(job: job)),
            ("remoteJobUpsertedQueued", .remoteJobUpserted(job: queuedJob)),
            ("remoteJobOutput", .remoteJobOutput(jobID: "job1", data: Data("   Compiling jc-protocol v0.1.0\n".utf8).base64EncodedString())),
            ("sessionUpsertedBackgroundTasks", .sessionUpserted(backgroundSession)),
            ("remoteSims", .remoteSims([DeviceLease(id: "mini/11111111-2222-3333-4444-555555555555", platform: .ios, name: "iPhone 17",
                                                    holderSessionID: "s1", since: t0, simMode: "slim")])),
        ]
        return ev.map { ("event." + $0.0, $0.1) }
    }

    static var remoteLines: [(String, RemoteMessage)] {
        let r: [(String, RemoteMessage)] = [
            ("attach", .attach(sessionID: "s1")),
            ("detach", .detach(sessionID: "s1")),
            ("registerPush", .registerPush(token: Data([0xde, 0xad, 0xbe, 0xef, 0x01, 0x02]), environment: "production")),
            ("pushRegistered", .pushRegistered),
            ("welcomeFeatures", .welcome(RemoteWelcome(runID: "run1", resumed: true, readOnly: false,
                                                       features: [DaemonFeature.visibility, DaemonFeature.readerDeltaPush, DaemonFeature.chatDriversV2]))),
            ("error", .error("too many devices")),
            ("eventUnsequenced", .event(seq: 0, event: .reply(requestID: "r1", ok: true, error: nil))),
            ("eventBuildHosts", .event(seq: 8, event: .buildHosts(hosts: [hostState]))),
        ]
        return r.map { ("remote." + $0.0, $0.1) }
    }

    static var modelLines: [FixtureLine] {
        var routed = project
        routed.buildRouting = routing
        let legacyMac = PairedMac(id: PairingCode.computerID(publicKey: macKey), name: "Mac mini", macPublicKey: macKey,
                                  hosts: ["mac.tail1.ts.net", "100.64.0.1"], port: 7651, deviceID: "dev1", pushKey: pushKey)
        var windowsPC = legacyMac
        windowsPC.platform = HostInfo.windows
        return [
            json("model.LinkTarget", [LinkTarget(kind: .file, path: "/Users/o/Code/app/out/index.html", line: 3, column: 1, title: "See the gallery", preview: .html),
                                      LinkTarget(kind: .local, url: "http://localhost:3000/")]),
            json("model.AgentLink", [AgentLink(target: LinkTarget(kind: .web, url: "https://example.com/a", title: "Docs"), at: t0)]),
            json("model.LinkedFolder", LinkedFolder(path: "/Users/o/Code/app/out", entries: [
                LinkedFolder.Entry(name: "img", path: "/Users/o/Code/app/out/img", isFolder: true, size: 0, modified: t0),
                LinkedFolder.Entry(name: "index.html", path: "/Users/o/Code/app/out/index.html", isFolder: false, size: 6178, modified: t0, kind: .html)], truncated: true)),
            json("model.LinkedData", LinkedData(status: 200, mediaType: "text/html; charset=utf-8", data: "PHA+", offset: 0, total: 3, location: "http://localhost:3000/home")),
            json("model.SavedPage", [SavedPage(id: "pg1", title: "Launch report", path: "/Users/o/Code/app/report.html", kind: .html, size: 48_210,
                                               createdAt: t0, updatedAt: t0, projectID: "p1", projectName: "app", agentTitle: "Reader"),
                                     SavedPage(id: "pg2", title: "notes.md", path: "/tmp/notes.md", kind: .markdown, size: 900,
                                               createdAt: t0, updatedAt: t0), showcasePage]),
            json("model.HostInfo", host),
            json("model.HostInfo.windows", HostInfo(os: HostInfo.windows, osVersion: "10.0.26100", name: "STUDIO-PC", arch: "x86_64")),
            json("model.ClientHello", ClientHello(client: .android, clientVersion: "1.4.0", live: false)),
            json("model.FullState", FullState(projects: [routed], accounts: [account], sessions: [s1], attention: [att], harnesses: [harness],
                                              system: system, policy: .recommended, tasks: [task], claims: [claim], proposals: [proposal],
                                              subagents: ["s1": [sub]], deliveries: [], host: host, buildHosts: [hostState], remoteJobs: [job], latestPageAt: t0)),
            json("model.Project", routed),
            json("model.Session", s1),
            json("model.Attention", att),
            json("model.Account", account),
            json("model.HarnessInfo", harness),
            json("model.SystemSnapshot", system),
            json("model.AdmissionPolicy", AdmissionPolicy.recommended),
            json("model.BoardTask", task),
            json("model.Proposal", proposal),
            json("model.FileClaim", claim),
            json("model.FileChange", [FileChange(path: "b.swift", oldPath: "a.swift", kind: .renamed, insertions: 3, deletions: 1)]),
            json("model.InstructionStack", InstructionStack(projectID: "p1", harnessID: "claude", accountID: "a1",
                                                            sources: [InstructionSource(path: "CLAUDE.md", scope: .project, load: .launch,
                                                                                        tokens: 812, lines: 40)],
                                                            launchTokens: 812)),
            json("model.LintFinding", [LintFinding(ruleID: "dup-rule", severity: .warning, path: "CLAUDE.md", line: 12,
                                                   message: "Said twice", fixID: "dup-rule", fixTitle: "Remove the second one")]),
            json("model.InstructionVersion", [InstructionVersion(id: "v1", path: "CLAUDE.md", savedAt: t0, content: "# Old\n")]),
            json("model.TranscriptSummary", [TranscriptSummary(id: "tx1", harnessID: "claude", accountID: "a1", conversationID: "conv1",
                                                               title: "Parser work", cwd: "/x", startedAt: t0, updatedAt: t0.addingTimeInterval(600),
                                                               messageCount: 48, snippet: "Let's split it", canResume: true)]),
            json("model.TranscriptCheckpoint", [TranscriptCheckpoint(id: "cp1", text: "Split the parser", at: t0, hasFileSnapshot: true)]),
            json("model.FolderListing", FolderListing(path: "/Users/o/Code", parent: "/Users/o",
                                                      folders: [FolderEntry(name: "JoinerCode", path: "/Users/o/Code/JoinerCode", projectID: "p1",
                                                                            kind: .mac)],
                                                      shortcuts: [FolderEntry(name: "Home", path: "/Users/o")])),
            json("model.HarnessReleaseNotes", HarnessReleaseNotes(harnessID: "claude", source: "GitHub releases", fetchedAt: t0,
                                                                  notes: [HarnessReleaseNote(version: "2.1.1", publishedAt: t0, body: "- Faster")])),
            json("model.AttachmentUpload", AttachmentUpload(path: "/Users/o/Library/Application Support/JoinerCode/attachments/a.jpg")),
            json("model.DeviceInfo", [device]),
            json("model.PairingOffer", PairingOffer(qrPayload: "JCPAIR1:e30", expiresAt: t0, hosts: ["100.64.0.1"], port: 7651,
                                                    macFingerprint: PairingCode.fingerprint(macKey), reachableRemotely: true)),
            json("model.RemoteNetworkStatus", RemoteNetworkStatus(state: .needsLogin, loginURL: "https://login.tailscale.com/a/x")),
            json("model.UsageReport", UsageReport(from: t0, to: t0.addingTimeInterval(86400), generatedAt: t0,
                                                  totals: UsageRow(id: "all", label: "All", tokens: UsageTokens(requests: 3, input: 100, output: 50),
                                                                   units: 1.5),
                                                  days: [], models: [], roles: [], projects: [], bands: [], topSessions: [], limitStops: [],
                                                  compactions: 1)),
            json("model.ConversationSearchResult", ConversationSearchResult(hits: [ConversationSearchHit(turnID: "u1", snippet: "the parser", at: t0,
                                                                                                         kind: .owner)])),
            json("model.PushContent", pushContent),
            json("model.PairedMac", windowsPC),
            json("model.PairedMac.legacy", legacyMac),
            // Remote builds.
            json("model.BuildHost", buildHost),
            json("model.BuildHost.minimal", BuildHost(name: "mini", hostname: "mini.local")),
            json("model.BuildHostsFile", BuildHostsFile(hosts: [buildHost])),
            json("model.BuildHostHealth", health),
            json("model.BuildHostHealth.unreachable", BuildHostHealth(name: "mini", reachable: false, checkedAt: t0, error: "timed out")),
            json("model.BuildHostState", [hostState]),
            json("model.RemoteJob", [job, queuedJob]),
            json("model.RemoteJob.phases", RemoteJob.Phase.allCases),
            json("model.BuildRouting", routing),
            json("model.BuildRouting.modes", BuildRouting.Mode.allCases),
            json("model.BuildHostCheckStep", [BuildHostCheckStep(id: "ssh", title: "Log in over SSH", ok: true),
                                              BuildHostCheckStep(id: "tools", title: "Find build tools", ok: false, detail: "cargo not found")]),
            json("model.BuildHostKey", BuildHostKey(keyPath: "~/.ssh/joinercode_buildhost",
                                                    publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample joinercode")),
            // Reader v2.
            json("model.SessionDriverCapabilities", chatSession.driverCapabilities),
            json("model.QueuedUserMessage", chatSession.queuedMessages),
            json("model.MessageMode", MessageMode.allCases),
            json("model.MessageWithModeReply", MessageWithModeReply(delivery: "queued", deliveryID: "d1", queuedMessageID: "q1")),
            json("model.HandoffResult", HandoffResult(chatMode: false)),
            json("model.TurnCheckpointSummary", [checkpoint]),
            json("model.CheckpointDiffReply", CheckpointDiffReply(diff: "diff --git a/x b/x\n+hi\n", truncated: false)),
            json("model.CheckpointRestoreResult", CheckpointRestoreResult(filesRestored: true, conversationRolledBack: false, note: "Claude can't roll back the conversation.")),
            json("model.TournamentRequest", tournamentRequest),
            json("model.TournamentRunSummary", tournamentRun),
            json("model.TournamentMergeResult", TournamentMergeResult(merged: true, branch: "tournament/slot1", note: "Merged cleanly.")),
            json("model.ForkResult", ForkResult(sessionID: "s9")),
            json("model.TelemetryReport", telemetry),
            json("model.RemoteJobLogChunk", RemoteJobLogChunk(text: "   Compiling jc-protocol\n", nextByte: 4120, done: false)),
            // Chat first.
            json("model.HarnessInfo.chat", chatHarness),
            json("model.HarnessLaunchDefaults.startIn", HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "gpt-6-astra"), startIn: "terminal")),
            json("model.Attention.failure", failureCard),
            json("model.SessionDriverCapabilities.chatFirst", SessionDriverCapabilities(
                streaming: true, approvals: true, questions: true, interrupt: true, resume: true, canHandoffToTerminal: true,
                permissionModes: ["default", "plan"], compact: true, liveModel: true, images: true)),
        ]
    }

    /// Non-JSON values beyond Android's four: QR codes with `os`, and a whole alert push body.
    static var cryptoLines: [FixtureLine] {
        let secret = Data((0..<32).map { UInt8(255 - $0) })
        let exp = Date(timeIntervalSince1970: 1_794_000_120)
        let mac = PairingPayload(macName: "Mac mini", macPublicKey: macKey, hosts: ["mac.tail1.ts.net", "100.64.0.1"], port: 7651,
                                 secret: secret, expiresAt: exp, os: HostInfo.mac)
        let pc = PairingPayload(macName: "STUDIO-PC", macPublicKey: macKey, hosts: ["studio-pc.tail1.ts.net"], port: 7651,
                                secret: secret, expiresAt: exp, os: HostInfo.windows)
        let computerID = PairingCode.computerID(publicKey: macKey)
        let keyLine = FixtureLine(name: "push.key", value: pushKey.base64EncodedString()) { $0 }
        let alert: FixtureLine = {
            let name = "push.alertPayload"
            func render(_ sealed: String) throws -> String {
                let body = RemotePush.alertPayload(sealed: sealed, computerID: computerID, category: pushContent.category, level: "time-sensitive")
                let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
                return String(decoding: data, as: UTF8.self)
            }
            let sealed = sealedLine("push.sealed", pushContent).value
            let value = (try? render(sealed)) ?? "RENDER FAILED"
            return FixtureLine(name: name, value: value) { text in
                guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      RemotePush.computerID(obj) == computerID,
                      let e = obj[RemotePush.sealedKey] as? String,
                      RemotePush.open(obj, pushKey: pushKey) != nil else { throw FixtureError.unreadable(name) }
                return try render(e)
            }
        }()
        return [
            qrLine("pairing.qrMac", mac),
            qrLine("pairing.qrWindows", pc),
            FixtureLine(name: "pairing.computerID", value: computerID) { _ in computerID },
            keyLine,
            alert,
        ]
    }
}
