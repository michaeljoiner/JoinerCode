import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Records each new session's first prompt.
private final class PromptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String: String] = [:]
    func set(_ title: String, _ p: String?) { lock.lock(); prompts[title] = p ?? ""; lock.unlock() }
    func get(_ title: String) -> String? { lock.lock(); defer { lock.unlock() }; return prompts[title] }
}

private struct RecordingLauncher: SessionLauncher {
    let log: PromptLog
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        log.set(session.title, initialPrompt)
        return LaunchSpec(executable: "/bin/cat", arguments: [], cwd: project.rootPath)
    }
}

private final class SlotLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    private var n = 0
    func add(_ s: String) { lock.lock(); list.append(s); lock.unlock() }
    func nextID() -> String { lock.lock(); defer { lock.unlock() }; n += 1; return "j\(n)" }
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return list }
    var slot: BuildSlot {
        BuildSlot(begin: { label in self.add("begin " + label); return .success(self.nextID()) },
                  end: { id in self.add("end " + id) })
    }
}

private final class SlotRouter: ToolRouter, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [(session: String?, name: String, args: String)] = []
    var calls: [(session: String?, name: String, args: String)] { lock.lock(); defer { lock.unlock() }; return list }
    private func record(_ s: String?, _ n: String, _ a: String) { lock.lock(); list.append((s, n, a)); lock.unlock() }
    func call(sessionID: SessionID?, name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String) {
        record(sessionID, name, argumentsJSON)
        return (true, name == "heavy_job_begin" ? #"[{"type":"text","text":"jobId: abc\nBuild slot held."}]"# : "[]")
    }
}

private final class AskCount: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [TestCommandRun?] = []
    func add(_ t: TestCommandRun?) { lock.lock(); list.append(t); lock.unlock() }
    var runs: [TestCommandRun?] { lock.lock(); defer { lock.unlock() }; return list }
}

/// Verdicts handed out in order; records the jobs it saw.
private final class FakeVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [VerifierRun.Outcome]
    private(set) var jobs: [VerifyJob] = []
    init(_ outcomes: [VerifierRun.Outcome]) { self.outcomes = outcomes }
    var runner: VerifierRunner {
        { job in self.next(job) }
    }
    private func next(_ job: VerifyJob) -> VerifierRun {
        lock.lock(); defer { lock.unlock() }
        jobs.append(job)
        let o = outcomes.isEmpty ? .failed("no script") : outcomes.removeFirst()
        return VerifierRun(outcome: o, label: "Fake")
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return jobs.count }
}

@Suite struct ScoutVerifierTests {
    let helper = CoordinationDaemonTests()

    func setUp(_ d: Daemon, _ path: String, autoApprove: Bool = true, verification: ProjectVerificationSettings? = nil)
        throws -> (TestClient, Project, Session) {
        let root = FileManager.default.temporaryDirectory.appending(path: "sv\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(name: "SV", kind: .other, rootPath: root.path)
        project.autoApproveAgents = autoApprove
        project.verification = verification
        let ctl = try TestClient(path: path)
        ctl.send(.hello(ClientHello(client: .mac, clientVersion: "t")))
        _ = ctl.waitEvent { if case .snapshot = $0 { return true }; return false }
        ctl.send(.upsertProject(project))
        let coordinator = try #require(helper.newSession(ctl, project: project, title: "Coordinator", role: .coordinator, harness: "claude"))
        return (ctl, project, coordinator)
    }

    // MARK: Scout

    @Test func scoutRule() {
        let long = String(repeating: "Make the importer handle bad rows and report them. ", count: 10)
        #expect(Daemon.wantsScout(explicit: nil, prompt: long, task: nil, setting: nil))
        #expect(Daemon.wantsScout(explicit: nil, prompt: "Fix the crash on launch.", task: nil, setting: nil))
        #expect(!Daemon.wantsScout(explicit: nil, prompt: "Rename foo to bar in Sources/App/Foo.swift.", task: nil, setting: nil))
        #expect(!Daemon.wantsScout(explicit: nil, prompt: "Typo in README.md", task: nil, setting: nil))
        #expect(Daemon.wantsScout(explicit: true, prompt: "Typo in README.md", task: nil, setting: nil))
        #expect(!Daemon.wantsScout(explicit: false, prompt: long, task: nil, setting: nil))
        var t = BoardTask(projectID: "p", number: 1, title: "x"); t.trivial = true
        #expect(!Daemon.wantsScout(explicit: nil, prompt: long, task: t, setting: nil))
        #expect(!Daemon.wantsScout(explicit: nil, prompt: long, task: nil, setting: ProjectVerificationSettings(scoutHandoff: false)))
        #expect(CoordinationPrompts.scoutHandoff(scoutAgent: true, taskNumber: 4).contains("scout agent"))
        #expect(CoordinationPrompts.scoutHandoff(scoutAgent: true, taskNumber: 4).contains("id \"4\""))
        #expect(CoordinationPrompts.scoutHandoff(scoutAgent: false, taskNumber: nil).contains("read the code"))
    }

    /// The full suite runs once: by JoinerCode when it will verify with a test command, else by the worker.
    @Test func workersLeaveTheFullSuiteToTheVerifierOnlyWhenItRunsOne() {
        let worker = Session(id: "s", projectID: "p", harnessID: "claude", title: "t", cwd: "/tmp", role: .worker)
        for none in [nil, "", "  "] {
            #expect(CoordinationPrompts.suffix(for: worker, testCommand: none).contains("Run the full test suite once, at the end."))
        }
        let own = CoordinationPrompts.suffix(for: worker, testCommand: "make test")
        #expect(own.contains("(make test)") && own.contains("don't run them first"))
        let lead = Session(id: "c", projectID: "p", harnessID: "claude", title: "t", cwd: "/tmp", role: .coordinator)
        #expect(!CoordinationPrompts.suffix(for: lead, testCommand: "make test").contains("make test"))
    }

    @Test func spawnAddsTheScoutStepUnlessSkipped() throws {
        let log = PromptLog()
        let dir = FileManager.default.temporaryDirectory.appending(path: "jc\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appending(path: "s.sock")
        let d = Daemon(launcher: RecordingLauncher(log: log),
                       configuration: .init(socketURL: sock, stateURL: dir.appending(path: "state.json"), loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try d.start()
        defer { d.stop() }
        let (ctl, _, coordinator) = try setUp(d, sock.path)
        #expect(helper.toolText(ctl, session: coordinator.id, "task_create", #"{"title":"Importer"}"#).ok)

        func spawn(_ args: String, _ title: String) {
            // With auto-approve the tool answers once the session started, so there is nothing to wait for.
            let r = helper.toolText(ctl, session: coordinator.id, "agent_spawn", args)
            #expect(r.ok, "\(r.text)")
            #expect(log.get(title) != nil)
        }
        spawn(#"{"harness":"claude","title":"a","prompt":"Make the importer skip bad rows.","task_id":"1","worktree":false}"#, "a")
        let a = try #require(log.get("a"))
        #expect(a.contains("First step") && a.contains("scout agent") && a.contains("id \"1\""))

        spawn(#"{"harness":"generic","title":"b","prompt":"Make the importer skip bad rows.","worktree":false}"#, "b")
        #expect(try #require(log.get("b")).contains("read the code this task touches"))

        spawn(#"{"harness":"claude","title":"c","prompt":"Make the importer skip bad rows.","scout":false,"worktree":false}"#, "c")
        #expect(!(try #require(log.get("c")).contains("First step")))

        // The worker saves the handoff; the coordinator reads it.
        let wa = try #require(d.queue.sync { d.sessions.values.first { $0.title == "a" } })
        #expect(helper.toolText(ctl, session: wa.id, "task_update", #"{"id":"1","handoff":"Sources/Importer.swift:10-40. Done: bad rows skipped."}"#).ok)
        #expect(d.queue.sync { d.coord.store.tasks.values.first?.handoff } == "Sources/Importer.swift:10-40. Done: bad rows skipped.")
        #expect(helper.toolText(ctl, session: coordinator.id, "task_get", #"{"id":"1"}"#).text.contains("Handoff: Sources/Importer.swift"))
        // Another worker can't overwrite it.
        let wc = try #require(d.queue.sync { d.sessions.values.first { $0.title == "c" } })
        #expect(!helper.toolText(ctl, session: wc.id, "task_update", #"{"id":"1","handoff":"mine"}"#).ok)
    }

    // MARK: Verifier flow

    func waitTask(_ ctl: TestClient, number: Int, _ ok: @escaping (BoardTask) -> Bool) -> BoardTask? {
        let e = ctl.waitEvent { if case .taskUpserted(let t) = $0 { return t.number == number && ok(t) }; return false }
        if case .taskUpserted(let t)? = e { return t }
        return nil
    }

    func digestKinds(_ d: Daemon, _ project: ProjectID) -> [DigestEvent.Kind] {
        d.queue.sync { d.coord.digests[project]?.events.map(\.kind) ?? [] }
    }

    @Test func completeGoesToVerifyingThenFailsBackAndEscalatesAfterTwo() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let fake = FakeVerifier([.verdict(VerifierVerdict(pass: false, problems: ["Importer.swift:12 drops the last row"])),
                                 .verdict(VerifierVerdict(pass: false, problems: ["still drops it"]))])
        let (ctl, project, _) = try setUp(d, path)
        d.queue.sync { d.coord.verifier.runner = fake.runner }
        let w = try #require(helper.newSession(ctl, project: project, title: "kernel", harness: "claude"))
        #expect(helper.toolText(ctl, session: w.id, "task_create", #"{"title":"Importer"}"#).ok)
        #expect(helper.toolText(ctl, session: w.id, "task_claim", #"{"id":"1"}"#).ok)

        let done = helper.toolText(ctl, session: w.id, "task_complete", #"{"id":"1","summary":"skips bad rows"}"#)
        #expect(done.ok && done.text.contains("verifier") && done.text.contains("[verifying]"))
        // First fail: back to the worker, in progress, with the problems.
        let back = try #require(waitTask(ctl, number: 1) { $0.verification?.state == .failed })
        #expect(back.status == .inProgress && back.assignee == w.id && back.verification?.failures == 1)
        #expect(back.verification?.problems == ["Importer.swift:12 drops the last row"])
        #expect(!digestKinds(d, project.id).contains { if case .verifyFailed = $0 { true } else { false } })
        #expect(fake.jobs.first?.task.note == "skips bad rows" && fake.jobs.first?.worker == w.id && fake.jobs.first?.testCommand == nil)

        // Second fail: the coordinator decides; it waits in review.
        #expect(helper.toolText(ctl, session: w.id, "task_complete", #"{"id":"1","summary":"fixed"}"#).ok)
        let stuck = try #require(waitTask(ctl, number: 1) { $0.verification?.failures == 2 })
        #expect(stuck.status == .review && stuck.verification?.state == .failed)
        #expect(digestKinds(d, project.id).contains(.verifyFailed("Importer", failures: 2, problems: ["still drops it"])))
        #expect(fake.count == 2)
    }

    @Test func passMarksDoneAndTrivialOrOffSkipsTheVerifier() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let fake = FakeVerifier([.verdict(VerifierVerdict(pass: true, problems: []))])
        let (ctl, project, coordinator) = try setUp(d, path)
        d.queue.sync { d.coord.verifier.runner = fake.runner }
        let w = try #require(helper.newSession(ctl, project: project, title: "kernel", harness: "claude"))
        #expect(helper.toolText(ctl, session: w.id, "task_create", #"{"title":"Importer"}"#).ok)
        #expect(helper.toolText(ctl, session: w.id, "task_claim", #"{"id":"1"}"#).ok)
        #expect(helper.toolText(ctl, session: w.id, "task_complete", #"{"id":"1","summary":"done"}"#).ok)
        let t = try #require(waitTask(ctl, number: 1) { $0.verification?.state == .passed })
        #expect(t.status == .done && t.verification?.verifier == "Fake")
        #expect(digestKinds(d, project.id).contains(.verified("Importer")))

        // Trivial: straight to review, no run.
        #expect(helper.toolText(ctl, session: coordinator.id, "task_create", #"{"title":"Typo","trivial":true}"#).ok)
        #expect(helper.toolText(ctl, session: w.id, "task_claim", #"{"id":"2"}"#).ok)
        let r = helper.toolText(ctl, session: w.id, "task_complete", #"{"id":"2","summary":"done"}"#)
        #expect(r.ok && r.text.contains("[review]") && !r.text.contains("verifier"))
        #expect(fake.count == 1)
        #expect(!helper.toolText(ctl, session: w.id, "task_update", #"{"id":"2","trivial":false}"#).ok)

        // Off for the project, or no coordinator: no verifier.
        let w2 = BoardTask(projectID: project.id, number: 9, title: "x")
        let worker = try #require(d.queue.sync { d.sessions[w.id] })
        #expect(!Daemon.shouldVerify(task: w2, worker: worker, setting: ProjectVerificationSettings(enabled: false), hasCoordinator: true))
        #expect(!Daemon.shouldVerify(task: w2, worker: worker, setting: nil, hasCoordinator: false))
        #expect(Daemon.shouldVerify(task: w2, worker: worker, setting: nil, hasCoordinator: true))
    }

    @Test func aVerifierThatCannotRunLeavesTheTaskInReviewForTheCoordinator() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        defer { d.stop() }
        let fake = FakeVerifier([.failed("Could not find codex on the login PATH.")])
        let (ctl, project, _) = try setUp(d, path)
        d.queue.sync { d.coord.verifier.runner = fake.runner }
        let w = try #require(helper.newSession(ctl, project: project, title: "kernel", harness: "claude"))
        #expect(helper.toolText(ctl, session: w.id, "task_create", #"{"title":"Importer"}"#).ok)
        #expect(helper.toolText(ctl, session: w.id, "task_claim", #"{"id":"1"}"#).ok)
        #expect(helper.toolText(ctl, session: w.id, "task_complete", #"{"id":"1","summary":"done"}"#).ok)
        let t = try #require(waitTask(ctl, number: 1) { $0.verification?.state == .error })
        #expect(t.status == .review)
        #expect(digestKinds(d, project.id).contains { if case .verifyFailed(_, 0, _) = $0 { true } else { false } })
    }

    // MARK: Wire

    /// What an older client knows of a task.
    private struct OldBoardTask: Codable {
        var id: String; var projectID: String; var number: Int; var title: String; var body: String
        var status: TaskStatus; var blockedBy: [String]; var assignee: String?; var createdBy: String?
        var note: String?; var createdAt: Date; var updatedAt: Date
    }

    @Test func oldTaskJSONDecodesAndOldClientsReadVerifyingAsReview() throws {
        let old = #"{"id":"t1","projectID":"p","number":3,"title":"Old","body":"","status":"review","blockedBy":[],"createdAt":0,"updatedAt":0}"#
        let t = try JSONDecoder().decode(BoardTask.self, from: Data(old.utf8))
        #expect(t.handoff == nil && t.verification == nil && t.trivial == nil && t.status == .review)

        var now = t
        now.handoff = "files"; now.trivial = true
        now.verification = TaskVerification(state: .running, failures: 1, problems: ["x"], verifier: "Codex")
        #expect(now.isVerifying)
        let data = try JSONEncoder().encode(now)
        let seen = try JSONDecoder().decode(OldBoardTask.self, from: data)
        #expect(seen.status == .review && seen.number == 3)
        #expect(try JSONDecoder().decode(BoardTask.self, from: data) == now)

        let future = #"{"state":"rechecking","failures":1}"#
        #expect(try JSONDecoder().decode(TaskVerification.self, from: Data(future.utf8)).state == .error)
        let oldProject = ##"{"id":"p","name":"P","kind":"other","rootPath":"/tmp","colorHex":"#000","defaultAccounts":{},"defaultTools":[],"createdAt":0,"lastActiveAt":0}"##
        #expect(try JSONDecoder().decode(Project.self, from: Data(oldProject.utf8)).verification == nil)
        let oldSpawn = #"{"harnessID":"claude","title":"w","prompt":"p","useWorktree":true}"#
        #expect(try JSONDecoder().decode(SpawnRequest.self, from: Data(oldSpawn.utf8)).scout == nil)
    }

    // MARK: Command lines and verdicts

    @Test func verifierArgvForClaudeAndCodex() {
        let c = Daemon.claudeVerifierArguments(model: "sonnet", prompt: "check")
        #expect(c.first == "-p" && c.last == "check" && c[c.count - 2] == "--")
        #expect(c.contains("--no-session-persistence") && c.contains("--strict-mcp-config"))
        #expect(c.firstIndex(of: "--model").map { c[$0 + 1] } == "sonnet")
        #expect(c.firstIndex(of: "--tools").map { c[$0 + 1] } == "Read,Grep,Glob")
        #expect(!c.contains("--allowedTools") && !c.contains { $0.hasPrefix("Bash(") })
        let denied = c[(c.firstIndex(of: "--disallowedTools") ?? 0)...]
        #expect(denied.contains("Bash") && denied.contains("Edit") && denied.contains("Write"))

        let x = Daemon.codexVerifierArguments(model: nil, cwd: "/w", outputFile: "/tmp/o.txt")
        #expect(x == ["exec", "--sandbox", "read-only", "--ephemeral", "--skip-git-repo-check", "--color", "never",
                      "-C", "/w", "-o", "/tmp/o.txt", "-"])
        #expect(Daemon.codexVerifierArguments(model: "gpt-5", cwd: "/w", outputFile: "o").suffix(3) == ["-m", "gpt-5", "-"])

        #expect(Daemon.verifierChoice(workerHarness: "claude", setting: nil, codexInstalled: true) == (.codex, nil))
        #expect(Daemon.verifierChoice(workerHarness: "claude", setting: nil, codexInstalled: false) == (.claude, "sonnet"))
        #expect(Daemon.verifierChoice(workerHarness: "codex", setting: nil, codexInstalled: true) == (.claude, "sonnet"))
        #expect(Daemon.verifierChoice(workerHarness: "codex", setting: ProjectVerificationSettings(verifier: "codex", model: "gpt-5"),
                                      codexInstalled: true) == (.codex, "gpt-5"))
        #expect(Daemon.verifierChoice(workerHarness: "claude", setting: ProjectVerificationSettings(verifier: "claude", model: "-x"),
                                      codexInstalled: true) == (.claude, "sonnet"))

        let t = BoardTask(projectID: "p", number: 7, title: "Importer", body: "Skip bad rows.", note: "did it", handoff: "Importer.swift:1-9")
        let p = Daemon.verifierPrompt(task: t, workerTitle: "kernel", diff: "+x", base: "main", tests: nil)
        #expect(p.contains("Task #7: Importer") && p.contains("Importer.swift:1-9") && p.contains("against main"))
        #expect(p.contains("No test command is set") && p.contains(#""verdict":"pass""#) && !p.contains("heavy"))
        let ran = Daemon.verifierPrompt(task: t, workerTitle: "kernel", diff: "+x", base: "main",
                                        tests: TestCommandRun(command: "swift test", exitCode: 0, output: "All 3 passed"))
        #expect(ran.contains("swift test") && ran.contains("All 3 passed") && !ran.contains("No test command"))
    }

    func job(_ cwd: String, _ command: String?) -> VerifyJob {
        VerifyJob(task: BoardTask(projectID: "p", number: 1, title: "x"), worker: "w", workerTitle: "kernel", workerHarness: "claude",
                  cwd: cwd, base: nil, setting: nil, testCommand: command)
    }

    @Test func aFailingTestCommandFailsWithoutAModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vt\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let asked = AskCount()
        let slots = SlotLog()
        let model: @Sendable (VerifyJob, String, TestCommandRun?) async -> VerifierRun = { _, _, tests in
            asked.add(tests)
            return VerifierRun(outcome: .verdict(VerifierVerdict(pass: true, problems: [])), label: "m")
        }
        let failing = await Daemon.verify(job(dir.path, "echo boom >&2; exit 3"), workspace: DefaultWorkspaceService(),
                                          governor: DefaultResourceGovernor(), slot: slots.slot, model: model)
        guard case .verdict(let v) = failing.outcome else { Issue.record("no verdict"); return }
        #expect(!v.pass && v.problems.first?.contains("exit code 3") == true && v.problems.first?.contains("boom") == true)
        #expect(asked.runs.isEmpty)

        let passing = await Daemon.verify(job(dir.path, "echo ok"), workspace: DefaultWorkspaceService(),
                                          governor: DefaultResourceGovernor(), slot: slots.slot, model: model)
        #expect(passing.outcome == .verdict(VerifierVerdict(pass: true, problems: [])))
        #expect(asked.runs.first??.output.contains("ok") == true && asked.runs.first??.passed == true)

        // Each command ran inside the slot: begin, end, begin, end.
        #expect(slots.calls == ["begin verify: echo boom >&2; exit 3", "end j1", "begin verify: echo ok", "end j2"])
        _ = await Daemon.verify(job(dir.path, nil), workspace: DefaultWorkspaceService(), governor: DefaultResourceGovernor(), slot: slots.slot, model: model)
        #expect(asked.runs.count == 2 && asked.runs.last! == nil)
        #expect(slots.calls.count == 4)

        // No slot, no test run: the task waits for a person instead of running unguarded.
        let refused = BuildSlot(begin: { _ in .failure(Daemon.StartFailure(message: "busy")) }, end: { _ in })
        let held = await Daemon.verify(job(dir.path, "touch ran"), workspace: DefaultWorkspaceService(),
                                       governor: DefaultResourceGovernor(), slot: refused, model: model)
        #expect(held.outcome == .failed("busy") && !FileManager.default.fileExists(atPath: dir.appending(path: "ran").path))
    }

    /// The slot is taken through heavy_job_begin with block, like `joiner heavy`, whatever the command is.
    @Test func theTestCommandTakesTheSlotExplicitly() async {
        let router = SlotRouter()
        let slot = Daemon.buildSlot(router: router, holder: "verifier:w")
        let id = await slot.begin("verify: make check")
        #expect((try? id.get()) == "abc")
        await slot.end("abc")
        let calls = router.calls
        #expect(calls.map(\.name) == ["heavy_job_begin", "heavy_job_end"] && calls.allSatisfy { $0.session == "verifier:w" })
        let args = (try? JSONSerialization.jsonObject(with: Data(calls[0].args.utf8))) as? [String: Any] ?? [:]
        #expect(args["block"] as? Bool == true && args["label"] as? String == "verify: make check")
        #expect(calls[1].args.contains("abc"))
    }

    @Test func boardLineForVerification() {
        var t = BoardTask(projectID: "p", number: 1, title: "x", status: .review)
        #expect(t.verificationLine == nil)
        t.verification = TaskVerification(state: .running)
        #expect(t.verificationLine == "Verifying")
        t.status = .inProgress
        t.verification = TaskVerification(state: .failed, failures: 1, problems: ["a.swift:3 off by one\nmore", "b"])
        #expect(t.verificationLine == "Verification failed: a.swift:3 off by one")
        t.status = .done
        #expect(t.verificationLine == nil)
    }

    @Test func verdictParsing() {
        #expect(Daemon.parseVerdict(#"Looks fine. {"verdict":"pass"}"#) == VerifierVerdict(pass: true, problems: []))
        let text = """
        I checked it. Example of the format: {"verdict":"pass"}
        ```json
        {"verdict":"fail","problems":["a.swift:3 off by one {x}", "no test"]}
        ```
        """
        #expect(Daemon.parseVerdict(text) == VerifierVerdict(pass: false, problems: ["a.swift:3 off by one {x}", "no test"]))
        #expect(Daemon.parseVerdict(#"{"verdict":"fail"}"#)?.problems.count == 1)
        #expect(Daemon.parseVerdict("no json here") == nil)
        #expect(Daemon.parseVerdict(#"{"verdict":"pass","note":"no tests, read the code"}"#)?.note == "no tests, read the code")
        #expect(Daemon.parseVerdict(#"{"verdict":"maybe"}"#) == nil)
    }
}
