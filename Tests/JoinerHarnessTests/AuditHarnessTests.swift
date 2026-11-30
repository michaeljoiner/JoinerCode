import Testing
import Foundation
import JoinerProtocol
@testable import JoinerHarness

/// Audit fixes in JoinerHarness (2026-11-09): option roles, prompt argv, OpenCode resync, heavy-job
/// classifier, Codex thread claims, the process runner and the dormant screen heuristics.
@Suite struct AuditHarnessTests {
    func registry() -> HarnessRegistry {
        HarnessRegistry(paths: HarnessPaths(supportRoot: tempDir("root")), searchDirs: [fakeBin(["claude", "codex", "pi"])],
                        loadUserManifests: false)
    }

    // MARK: p1-1 option roles

    @Test func claudeNotificationPermissionHasRoles() throws {
        let payload = #"{"notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}"#
        let a = try #require(HookParser.parse(harnessID: "claude", event: "Notification", payload: payload, session: makeSession()).attention)
        #expect(a.options.map(\.role) == [.allow, .allowAlways, .deny])
        #expect(a.denyOption?.keystrokes == "\u{1b}")
        #expect(a.allowOption?.keystrokes == "1")
        #expect(!a.isAllowing(try #require(a.denyOption)))
        #expect(a.isAllowing(a.options[1]))
    }

    @Test func openCodePermissionAndQuestionRoles() throws {
        var p = OpenCodeEventParser(sessionID: "s1")
        let perm = #"{"type":"permission.asked","properties":{"id":"r1","permission":"bash","patterns":["ls"]}}"#
        let permOut = p.parse(Data(perm.utf8))
        let a = try #require(permOut?.attention)
        #expect(a.denyOption?.id == OpenCodePermissionReply.reject.rawValue)
        #expect(a.allowOption?.id == OpenCodePermissionReply.once.rawValue)
        let q = #"{"type":"question.asked","properties":{"id":"q1","questions":[{"question":"Pick","options":[{"label":"A"},{"label":"No"}]}]}}"#
        let qOut = p.parse(Data(q.utf8))
        let qa = try #require(qOut?.attention)
        #expect(qa.options.allSatisfy { $0.role == .other })
    }

    @Test func heuristicMenuRoles() throws {
        let h = ScreenHeuristics(sessionID: "s1")
        let screen = ["  Do you want to proceed?", "  ❯ 1. Yes", "    2. Yes, and don't ask again", "    3. No, tell the agent why"]
        let a = try #require(h.evaluate(screenLines: screen, quietFor: 2)?.attention)
        #expect(a.options.map(\.role) == [.allow, .allowAlways, .deny])
        #expect(a.denyOption?.label == "No, tell the agent why")
        #expect(a.allowOption?.label == "Yes")
    }

    @Test func heuristicYesNoRoles() throws {
        let h = ScreenHeuristics(sessionID: "s1")
        let a = try #require(h.evaluate(screenLines: ["Allow the agent to run make? [y/n]"], quietFor: 2)?.attention)
        #expect(a.kind == .permission)
        let deny = try #require(a.denyOption)
        #expect(deny.id == "no" && !a.isAllowing(deny))
        #expect(a.allowOption?.id == "yes")
    }

    // MARK: p1-8 prompt argv

    @Test(arguments: ["- fix X", "--dangerously-skip-permissions"])
    func promptStartingWithADashIsNotAFlag(_ prompt: String) throws {
        for harness in ["claude", "codex"] {
            let spec = try registry().launchSpec(session: makeSession(harness: harness), project: makeProject(), account: nil,
                                                 initialPrompt: prompt, joinerCLIPath: "/j")
            #expect(spec.arguments.contains(" " + prompt), "\(harness): \(spec.arguments)")
            #expect(!spec.arguments.contains(prompt), "\(harness): \(spec.arguments)")
            #expect(!spec.arguments.contains("--dangerously-skip-permissions"))
        }
    }

    @Test func ordinaryPromptIsUnchanged() throws {
        let spec = try registry().launchSpec(session: makeSession(), project: makeProject(), account: nil,
                                             initialPrompt: "fix the bug", joinerCLIPath: "/j")
        #expect(spec.arguments.first == "fix the bug")
    }

    // MARK: F2 OpenCode reconnect

    @Test func openCodeResyncAfterAGap() throws {
        var p = OpenCodeEventParser(sessionID: "s1")
        _ = p.parse(Data(#"{"type":"session.created","properties":{"info":{"id":"ses_main"}}}"#.utf8))
        _ = p.parse(Data(#"{"type":"session.created","properties":{"info":{"id":"ses_kid","parentID":"ses_main"}}}"#.utf8))
        // While the stream was down the main session went idle and the child finished.
        let gap = p.resync(statuses: [:])
        let out = try #require(gap)
        #expect(out.newState == .done)
        #expect(out.subagents == [.finished(id: "ses_kid", failed: false)])
        // Still busy: working, child still running.
        let stillBusy = p.resync(statuses: ["ses_main": "busy", "ses_kid": "busy"])
        let busy = try #require(stillBusy)
        #expect(busy.newState == .working && busy.subagents.isEmpty)
        // The parser still knows the child after the gap, so its events stay subagent events.
        let childOut = p.parse(Data(#"{"type":"session.idle","properties":{"sessionID":"ses_kid"}}"#.utf8))
        let child = try #require(childOut)
        #expect(child.newState == nil && child.subagents == [.finished(id: "ses_kid", failed: false)])
        #expect(OpenCodeEventParser.statuses(from: Data(#"{"ses_a":{"type":"busy"}}"#.utf8)) == ["ses_a": "busy"])
    }

    // MARK: F16 heavy jobs

    @Test func heavyJobsByAbsolutePath() {
        #expect(HeavyCommandClassifier.kind(of: "/usr/bin/xcodebuild -scheme A build") == .xcodebuild)
        #expect(HeavyCommandClassifier.kind(of: "/opt/homebrew/bin/ffmpeg -i a b") == .ffmpeg)
        #expect(HeavyCommandClassifier.kind(of: "cd x; /usr/bin/swift build") == .swiftBuild)
        #expect(HeavyCommandClassifier.kind(of: "/usr/bin/xcodebuild -scheme A archive") == .archive)
        #expect(HeavyCommandClassifier.kind(of: "cat notes/xcodebuild.txt") == nil)
    }

    // MARK: F11 Codex threads

    @Test func codexThreadLookupSkipsClaimedThreads() throws {
        let dir = tempDir("codex")
        let ms = Int64(1_790_000_000 * 1000)
        let sql = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
          agent_nickname TEXT, agent_role TEXT, created_at_ms INTEGER);
        CREATE TABLE thread_spawn_edges (parent_thread_id TEXT NOT NULL, child_thread_id TEXT NOT NULL PRIMARY KEY,
          status TEXT NOT NULL);
        INSERT INTO threads VALUES ('first','',0,0,'cli','/p','x',NULL,NULL,\(ms + 1000));
        INSERT INTO threads VALUES ('second','',0,0,'cli','/p','x',NULL,NULL,\(ms + 2000));
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [dir.appending(path: "state_5.sqlite").path, sql]
        try p.run(); p.waitUntilExit()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(CodexState.threadID(home: dir.path, cwd: "/p", startedAfter: start) == "first")
        #expect(CodexState.threadID(home: dir.path, cwd: "/p", startedAfter: start, excluding: ["first"]) == "second")
        #expect(CodexState.threadID(home: dir.path, cwd: "/p", startedAfter: start, excluding: ["first", "second"]) == nil)
    }

    // MARK: F14 process runner

    @Test func timeoutReturnsEvenWhenAGrandchildHoldsThePipe() async {
        let began = Date()
        let r = await ProcessRunner.run("/bin/sh", ["-c", "sleep 30 & wait"], timeout: 1)
        #expect(r.timedOut)
        #expect(Date().timeIntervalSince(began) < 10)
        let ok = await ProcessRunner.run("/bin/sh", ["-c", "echo hi; echo err >&2"], timeout: 5)
        #expect(ok.status == 0 && ok.output.contains("hi") && ok.output.contains("err"))
    }

    // MARK: F9 heuristics

    @Test func rateLimitTalkHigherUpIsNotALimit() {
        let h = ScreenHeuristics(sessionID: "s1")
        let screen = ["Edited RateLimiter.swift: retry on too many requests (429)", "", "Added tests.", "Running them now", "…"]
        #expect(h.evaluate(screenLines: screen, quietFor: 0)?.newState != .rateLimited)
    }
}
