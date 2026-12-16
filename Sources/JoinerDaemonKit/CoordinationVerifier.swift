import Foundation
import JoinerProtocol
import JoinerProcess

// Verifier gate before done. When a coordinator's worker calls task_complete, the task stays in review
// with `verification.state == .running` (shown as verifying). The daemon runs the project's test command
// (`ProjectVerificationSettings.verifyCommand`, if set) in the worker's checkout through the build slot; a
// failing command is a fail verdict on its own. Otherwise a short read-only run on another model (no
// shell, no edits) reads the task, its handoff, the diff and the test result and answers with a fixed
// JSON verdict. Pass marks the task done and tells the coordinator in its digest;
// fail sends the problems to the worker and puts the task back in progress; a second fail goes to the
// coordinator instead. Runs queue behind a small limit (one at a time) and wait for the resource
// governor like any agent start. The process plumbing is the one side questions use (SideQuestion.swift).

/// The answer a verifier gives: pass, or fail with a short list of problems.
struct VerifierVerdict: Equatable, Sendable {
    var pass: Bool
    var problems: [String]
    /// How it judged, when it says ("no tests set, judged from the code").
    var note: String? = nil
}

/// The project's test command as the daemon ran it.
struct TestCommandRun: Equatable, Sendable {
    var command: String
    var exitCode: Int32
    var timedOut = false
    /// The last `testOutputTail` characters of stdout and stderr together.
    var output: String
    var passed: Bool { exitCode == 0 && !timedOut }
}

enum VerifierKind: String, Sendable, Equatable { case claude, codex }

/// What one verifier run came back with.
struct VerifierRun: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case verdict(VerifierVerdict)
        /// It could not run or gave no verdict.
        case failed(String)
    }
    var outcome: Outcome
    /// Which verifier ran ("Codex", "Claude sonnet").
    var label: String?
}

/// Everything a run needs, gathered on the daemon queue.
struct VerifyJob: Sendable {
    var task: BoardTask
    var worker: SessionID
    var workerTitle: String
    var workerHarness: HarnessID
    var cwd: String
    var base: String?
    var setting: ProjectVerificationSettings?
    var claudeConfigDir: String?
    var codexConfigDir: String?
    /// The project's test command, trimmed; nil when none is set.
    var testCommand: String?
    /// The project's quick check (a type check), run before the test command and the model. Nil: none.
    var fastCheckCommand: String? = nil
}

/// The optional fast check of a project: `.joiner/verify.json` in the project root, `{"fastCheck": "swift build --target App"}`.
/// It needs no wire change, so it lives beside the other project-local settings (`.joiner/worktree.json`).
/// A project without the file just uses `verifyCommand` as the only gate.
enum FastCheckConfig {
    static func command(root: String) -> String? {
        guard let data = FileManager.default.contents(atPath: root + "/.joiner/verify.json"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return parse(obj["fastCheck"])
    }

    static func parse(_ raw: Any?) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 500, !text.contains("\0") else { return nil }
        return text
    }
}

typealias VerifierRunner = @Sendable (VerifyJob) async -> VerifierRun

/// The build slot, taken explicitly for the test command (a test run by definition, whatever the
/// classifier would say). `begin` waits its turn and returns a job id; `end` frees it.
struct BuildSlot: Sendable {
    var begin: @Sendable (_ label: String) async -> Result<String, Daemon.StartFailure>
    var end: @Sendable (_ jobID: String) async -> Void
}

/// Verifier runs waiting and running. Lives on the daemon queue (`CoordinationRuntime.verifier`).
struct VerifierQueue {
    /// Runs at once. Each is a full agent process plus maybe a test run, so one by default.
    var limit = 1
    var running: Set<TaskID> = []
    var waiting: [VerifyJob] = []
    /// Tests swap in a fake; nil runs the real verifier.
    var runner: VerifierRunner?
}

extension Daemon {
    static let verifierTimeout = 20 * 60
    static let maxVerifierFailures = 2
    static let verifierDiffLimit = 60_000
    static let testOutputTail = 8_000

    // MARK: Decisions

    /// A finished task gets a verifier when the project has a coordinator, verification is not turned
    /// off, the task is not trivial and the one completing it is a worker. Without a coordinator the
    /// task goes to review for a person, as before.
    static func shouldVerify(task: BoardTask, worker: Session, setting: ProjectVerificationSettings?, hasCoordinator: Bool) -> Bool {
        hasCoordinator && setting?.enabled != false && task.trivial != true && !worker.isCoordinator
    }

    /// Which verifier and model. "auto" (or nil): Codex for a Claude worker when Codex is installed,
    /// else Claude; a set model wins, else sonnet for Claude and Codex's own default for Codex.
    static func verifierChoice(workerHarness: HarnessID, setting: ProjectVerificationSettings?,
                               codexInstalled: Bool) -> (kind: VerifierKind, model: String?) {
        let kind: VerifierKind
        switch setting?.verifier?.lowercased() {
        case "claude": kind = .claude
        case "codex": kind = .codex
        default: kind = HarnessRetirement.current(workerHarness) == "claude" && codexInstalled ? .codex : .claude
        }
        let model = setting?.model.flatMap { SpawnRequest.isValidModel($0) ? $0 : nil }
        return (kind, model ?? (kind == .claude ? "sonnet" : nil))
    }

    static func verifierLabel(_ kind: VerifierKind, model: String?) -> String {
        let name = kind == .claude ? "Claude" : "Codex"
        return model.map { "\(name) \($0)" } ?? name
    }

    // MARK: Command lines

    /// Read-only Claude: only Read, Grep and Glob exist (`--tools`), no shell, no MCP servers, nothing
    /// saved to disk. The daemon runs the tests itself and hands over the result.
    static func claudeVerifierArguments(model: String?, prompt: String) -> [String] {
        var a = ["-p", "--no-session-persistence", "--output-format", "json", "--strict-mcp-config"]
        if let model { a += ["--model", model] }
        a += ["--tools", "Read,Grep,Glob",
              "--disallowedTools", "Bash", "Edit", "Write", "NotebookEdit", "--", prompt]
        return a
    }

    /// `codex exec` in its read-only sandbox, nothing saved, the last message written to `outputFile`.
    /// The prompt comes on stdin (`-`), so a prompt can't be read as a subcommand or flag.
    static func codexVerifierArguments(model: String?, cwd: String, outputFile: String) -> [String] {
        var a = ["exec", "--sandbox", "read-only", "--ephemeral", "--skip-git-repo-check", "--color", "never",
                 "-C", cwd, "-o", outputFile]
        if let model { a += ["-m", model] }
        return a + ["-"]
    }

    static func verifierPrompt(task t: BoardTask, workerTitle: String, diff: String, base: String?,
                               tests: TestCommandRun?) -> String {
        var parts = ["""
        You are a verifier in JoinerCode. Another agent (\(workerTitle)) says it finished the task below. \
        Check its work by reading code. You cannot run commands or change files.
        """]
        parts.append("Task #\(t.number): \(t.title)" + (t.body.isEmpty ? "" : "\n" + t.body))
        if let note = t.note, !note.isEmpty { parts.append("The worker's summary:\n" + note) }
        if let h = t.handoff, !h.isEmpty { parts.append("Handoff written before the work started:\n" + h) }
        parts.append("Diff of the worker's checkout against \(base ?? "HEAD"):\n" + (diff.isEmpty ? "(no changes)" : diff))
        if let tests {
            parts.append("JoinerCode ran the project's test command in the worker's checkout: \(tests.command)\n"
                         + "It passed (exit 0). End of its output:\n" + (tests.output.isEmpty ? "(none)" : tests.output))
        } else {
            parts.append("No test command is set for this project, so nothing was run. Judge from the code, and say so in \"note\".")
        }
        parts.append("""
        Read the diff and the code around it. Check it does what the task asks (and what the handoff says \
        done means), and look for bugs it introduces. Fail only for real problems: wrong behavior, a broken \
        build, part of the task missing. Not for style.
        Answer with this JSON as the last line and nothing after it:
        {"verdict":"pass","note":"how you judged, in a few words"}
        or
        {"verdict":"fail","problems":["short problem, with file:line where you can"],"note":"..."}
        """)
        return parts.joined(separator: "\n\n")
    }

    /// A failing test command, as a verdict the worker gets.
    static func testFailureVerdict(_ run: TestCommandRun) -> VerifierVerdict {
        let how = run.timedOut ? "timed out" : "failed with exit code \(run.exitCode)"
        let tail = String(run.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500))
        return VerifierVerdict(pass: false, problems: ["The test command \(run.command) \(how)." + (tail.isEmpty ? "" : " End of its output:\n" + tail)],
                               note: "Failed by the project's test command; no model was asked.")
    }

    // MARK: Verdict

    /// The last JSON object in `text` with a `verdict` key. Anything else (prose, a fence) is ignored.
    static func parseVerdict(_ text: String) -> VerifierVerdict? {
        let chars = Array(text.suffix(20_000))
        var attempts = 0
        var start = chars.count - 1
        while start >= 0, attempts < 200 {
            defer { start -= 1 }
            guard chars[start] == "{" else { continue }
            attempts += 1
            guard let end = matchingBrace(chars, from: start),
                  let obj = try? JSONSerialization.jsonObject(with: Data(String(chars[start...end]).utf8)) as? [String: Any],
                  let v = (obj["verdict"] as? String)?.lowercased() else { continue }
            let note = (obj["note"] as? String).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)) }
                .flatMap { $0.isEmpty ? nil : $0 }
            let problems = ((obj["problems"] as? [Any]) ?? []).compactMap { $0 as? String }
                .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)) }
                .filter { !$0.isEmpty }.prefix(8)
            switch v {
            case "pass": return VerifierVerdict(pass: true, problems: [], note: note)
            case "fail": return VerifierVerdict(pass: false, problems: problems.isEmpty ? ["The verifier failed it without saying why."] : Array(problems), note: note)
            default: continue
            }
        }
        return nil
    }

    /// Index of the `}` closing the `{` at `start`, skipping braces inside JSON strings.
    private static func matchingBrace(_ c: [Character], from start: Int) -> Int? {
        var depth = 0, inString = false, escaped = false
        var i = start
        while i < c.count {
            let ch = c[i]
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
            } else if ch == "\"" { inString = true }
            else if ch == "{" { depth += 1 }
            else if ch == "}" { depth -= 1; if depth == 0 { return i } }
            i += 1
        }
        return nil
    }

    // MARK: Flow (daemon queue)

    /// Called from task_complete with the task already in review. Starts (or queues) a verifier and
    /// returns the task as stored, or nil when this task gets none.
    func beginVerification(of task: BoardTask, worker s: Session) -> BoardTask? {
        let project = projects[s.projectID]
        guard Self.shouldVerify(task: task, worker: s, setting: project?.verification,
                                hasCoordinator: coordinatorSession(in: s.projectID) != nil) else { return nil }
        var t = task
        // Already being checked: the earlier run's verdict stands.
        if coord.verifier.running.contains(t.id) || coord.verifier.waiting.contains(where: { $0.task.id == t.id }) {
            if t.verification?.state != .running {
                t.verification = TaskVerification(state: .running, failures: t.verification?.failures ?? 0)
                upsertBoardTask(t)
            }
            return t
        }
        t.verification = TaskVerification(state: .running, failures: t.verification?.failures ?? 0,
                                          verifier: t.verification?.verifier)
        t.updatedAt = .now
        upsertBoardTask(t)
        func configDir(_ harness: HarnessID) -> String? {
            let id = s.harnessID == harness ? s.accountID : project?.defaultAccounts[harness]
            return id.flatMap { accounts[$0]?.configDir }
        }
        let command = project?.verification?.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let job = VerifyJob(task: t, worker: s.id, workerTitle: s.title, workerHarness: s.harnessID, cwd: workRoot(s),
                            base: s.worktree?.baseRef, setting: project?.verification,
                            claudeConfigDir: configDir("claude"), codexConfigDir: configDir("codex"),
                            testCommand: command.flatMap { $0.isEmpty ? nil : $0 },
                            fastCheckCommand: project.flatMap { FastCheckConfig.command(root: $0.rootPath) })
        coord.verifier.waiting.append(job)
        pumpVerifiers()
        return t
    }

    /// Starts waiting runs while there is room.
    func pumpVerifiers() {
        while coord.verifier.running.count < coord.verifier.limit, !coord.verifier.waiting.isEmpty {
            let job = coord.verifier.waiting.removeFirst()
            coord.verifier.running.insert(job.task.id)
            let runner = coord.verifier.runner ?? defaultVerifierRunner()
            Task { [self] in
                let run = await runner(job)
                queue.async {
                    self.coord.verifier.running.remove(job.task.id)
                    self.finishVerification(job, run)
                    self.pumpVerifiers()
                }
            }
        }
    }

    /// Applies a verdict. A task someone moved on meanwhile (marked done, sent back) only records it.
    func finishVerification(_ job: VerifyJob, _ run: VerifierRun) {
        guard var t = coord.store.tasks[job.task.id], t.verification?.state == .running else { return }
        let applies = t.status == .review
        var v = t.verification ?? TaskVerification(state: .running)
        v.verifier = run.label ?? v.verifier
        v.updatedAt = .now
        let pid = t.projectID
        switch run.outcome {
        case .verdict(let verdict) where verdict.pass:
            v.state = .passed; v.problems = []; v.note = verdict.note
            t.verification = v
            if applies { t.status = .done }
            t.updatedAt = .now
            upsertBoardTask(t)
            if applies {
                enqueueDigest(pid, DigestEvent(key: "task:" + t.id, title: job.workerTitle, kind: .verified(t.title)))
                digestUnblocked(pid)
            }
        case .verdict(let verdict):
            v.state = .failed; v.problems = verdict.problems; v.failures += 1; v.note = verdict.note
            t.verification = v
            t.updatedAt = .now
            var escalate = v.failures >= Self.maxVerifierFailures
            if applies, !escalate {
                let list = verdict.problems.map { "- " + $0 }.joined(separator: "\n")
                let text = "The verifier (\(v.verifier ?? "another model")) found problems with task #\(t.number) \"\(t.title)\":\n"
                    + list + "\nFix them, then call task_complete again."
                if case .failed = deliverMessage(text, to: job.worker, fromPeer: nil) { escalate = true }
                else { t.status = .inProgress; t.assignee = job.worker }
            }
            upsertBoardTask(t)
            if applies, escalate {
                enqueueDigest(pid, DigestEvent(key: "task:" + t.id, title: job.workerTitle,
                                               kind: .verifyFailed(t.title, failures: v.failures, problems: verdict.problems)))
            }
        case .failed(let why):
            v.state = .error; v.problems = [why]
            t.verification = v
            t.updatedAt = .now
            upsertBoardTask(t)
            if applies {
                enqueueDigest(pid, DigestEvent(key: "task:" + t.id, title: job.workerTitle,
                                               kind: .verifyFailed(t.title, failures: 0, problems: ["The verifier did not finish: " + why])))
            }
        }
    }

    /// After a restart no run is alive: a task left verifying waits in review with a note why.
    func clearStaleVerifications() {
        for t in coord.store.tasks.values where t.verification?.state == .running {
            guard !coord.verifier.running.contains(t.id), !coord.verifier.waiting.contains(where: { $0.task.id == t.id }) else { continue }
            var u = t
            u.verification?.state = .error
            u.verification?.problems = ["JoinerCode restarted before the verifier finished."]
            upsertBoardTask(u)
        }
    }

    // MARK: Real run

    func defaultVerifierRunner() -> VerifierRunner {
        let workspace = self.workspace, governor = self.governor, tools = self.tools
        return { job in
            // Its own holder id, so ending it can never free a slot the worker holds.
            let slot = Self.buildSlot(router: tools, holder: "verifier:" + job.worker)
            return await Self.verify(job, workspace: workspace, governor: governor, slot: slot) { job, diff, tests in
                await Self.runVerifierProcess(job, diff: diff, tests: tests)
            }
        }
    }

    /// One verification: the diff, then the test command (a failure ends it there), then the model.
    static func verify(_ job: VerifyJob, workspace: WorkspaceService, governor: ResourceGovernor, slot: BuildSlot,
                       model: @Sendable (VerifyJob, String, TestCommandRun?) async -> VerifierRun) async -> VerifierRun {
        let diff = await collectDiff(workspace: workspace, cwd: job.cwd, base: job.base)
        // Fast-fail: broken work never costs a test run or a model call.
        let quick = FastFail.problems(inDiff: diff).filter { $0 != "The diff is empty." }
        if !quick.isEmpty {
            return VerifierRun(outcome: .verdict(VerifierVerdict(pass: false, problems: quick, note: "Failed the fast checks before tests ran.")),
                               label: "Fast checks")
        }
        // The quick check next, before the longer test command and before any model is woken.
        if let fast = job.fastCheckCommand {
            switch await runTestCommand(fast, job: job, slot: slot) {
            case .failure(let why): return VerifierRun(outcome: .failed(why.message), label: "Fast check")
            case .success(let run):
                if !run.passed {
                    let how = run.timedOut ? "timed out" : "failed with exit code \(run.exitCode)"
                    let tail = String(run.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500))
                    return VerifierRun(outcome: .verdict(VerifierVerdict(
                        pass: false, problems: ["The fast check \(fast) \(how)." + (tail.isEmpty ? "" : " End of its output:\n" + tail)],
                        note: "Failed the project's fast check; no tests ran and no model was asked.")), label: "Fast check")
                }
            }
        }
        var tests: TestCommandRun?
        if let command = job.testCommand {
            switch await runTestCommand(command, job: job, slot: slot) {
            case .failure(let why): return VerifierRun(outcome: .failed(why.message), label: "Test command")
            case .success(let run):
                // The base branch is not tested for comparison: that is a second full test run per task.
                if !run.passed { return VerifierRun(outcome: .verdict(testFailureVerdict(run)), label: "Test command") }
                tests = run
            }
        }
        let verdict = await governor.admitAgentStart()
        if verdict.level == .hold {
            return VerifierRun(outcome: .failed("Held by the resource governor: " + verdict.reasons.joined(separator: "; ")), label: nil)
        }
        return await model(job, diff, tests)
    }

    /// The build slot through `heavy_job_begin` and `heavy_job_end`, the way `joiner heavy` takes it:
    /// announced, blocking until granted, never subject to the command classifier.
    static func buildSlot(router: ToolRouter, holder: String) -> BuildSlot {
        @Sendable func text(_ json: String) -> String {
            let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
            return arr?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? json
        }
        return BuildSlot(begin: { label in
            let args: [String: Any] = ["label": label, "block": true, "timeoutSeconds": verifierTimeout, "expected_minutes": 10]
            let json = String(decoding: (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8), as: UTF8.self)
            let r = await router.call(sessionID: holder, name: "heavy_job_begin", argumentsJSON: json)
            let said = text(r.contentJSON)
            guard r.ok, let line = said.split(separator: "\n").first(where: { $0.hasPrefix("jobId: ") }) else {
                return .failure(StartFailure(message: "Could not take the build slot for the test command: " + String(said.prefix(300))))
            }
            return .success(String(line.dropFirst("jobId: ".count)))
        }, end: { id in
            let json = String(decoding: (try? JSONSerialization.data(withJSONObject: ["jobId": id])) ?? Data("{}".utf8), as: UTF8.self)
            _ = await router.call(sessionID: holder, name: "heavy_job_end", argumentsJSON: json)
        })
    }

    /// Runs the project's test command in the worker's checkout, always inside the build slot, stdout
    /// and stderr together.
    static func runTestCommand(_ command: String, job: VerifyJob, slot: BuildSlot) async -> Result<TestCommandRun, StartFailure> {
        guard FileManager.default.fileExists(atPath: job.cwd) else { return .failure(StartFailure(message: "The worker's checkout is gone: \(job.cwd)")) }
        let jobID: String
        switch await slot.begin("verify: " + String(command.prefix(70))) {
        case .failure(let e): return .failure(e)
        case .success(let id): jobID = id
        }
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") || key.hasPrefix("JOINER_") { env[key] = nil }
        env["PATH"] = LoginEnvironment.cachedPATH
        let r = await ChildProcess.run(ChildProcessSpec(
            executable: "/bin/sh", arguments: ["-c", "exec 2>&1\n" + command], environment: env, currentDirectory: job.cwd,
            timeout: .seconds(verifierTimeout), outputLimit: 4 * testOutputTail))
        await slot.end(jobID)
        if let e = r.launchError { return .failure(StartFailure(message: "The test command could not start: " + e)) }
        let out = String(decoding: r.stdout, as: UTF8.self)
        return .success(TestCommandRun(command: command, exitCode: r.exitCode, timedOut: r.timedOut,
                                       output: String(out.suffix(testOutputTail))))
    }

    /// The worker's changes against its base, file by file, cut at `verifierDiffLimit`.
    static func collectDiff(workspace: WorkspaceService, cwd: String, base: String?) async -> String {
        guard let changes = try? await workspace.listChanges(cwd: cwd, base: base) else { return "(could not list the changes)" }
        var out = ""
        var skipped: [String] = []
        for ch in changes {
            if ch.binary { out += "Binary file changed: \(ch.path)\n"; continue }
            guard out.count < verifierDiffLimit else { skipped.append(ch.path); continue }
            let d = (try? await workspace.fileDiff(cwd: cwd, base: base, path: ch.path)) ?? "(no diff for \(ch.path))"
            out += d.hasSuffix("\n") ? d : d + "\n"
        }
        if out.count > verifierDiffLimit { out = String(out.prefix(verifierDiffLimit)) + "\n[diff truncated]\n" }
        if !skipped.isEmpty { out += "[not shown, read them yourself: " + skipped.joined(separator: ", ") + "]\n" }
        return out
    }

    private static func locateOffQueue(_ name: String) async -> String? {
        // A miss re-resolves the login PATH (blocking), so it runs on a GCD thread, not the task pool.
        await withCheckedContinuation { (k: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { k.resume(returning: LoginEnvironment.locate(name)) }
        }
    }

    private static func runVerifierProcess(_ job: VerifyJob, diff: String, tests: TestCommandRun?) async -> VerifierRun {
        let codex = await locateOffQueue("codex")
        let choice = verifierChoice(workerHarness: job.workerHarness, setting: job.setting, codexInstalled: codex != nil)
        let label = verifierLabel(choice.kind, model: choice.model)
        func failed(_ why: String) -> VerifierRun { VerifierRun(outcome: .failed(why), label: label) }
        let exe = choice.kind == .codex ? codex : await locateOffQueue("claude")
        guard let exe else { return failed("Could not find \(choice.kind.rawValue) on the login PATH.") }
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") { env[key] = nil }
        env["PATH"] = LoginEnvironment.cachedPATH
        let prompt = verifierPrompt(task: job.task, workerTitle: job.workerTitle, diff: diff, base: job.base, tests: tests)
        let cwd = FileManager.default.fileExists(atPath: job.cwd) ? job.cwd : nil
        var spec: ChildProcessSpec
        var outFile: URL?
        switch choice.kind {
        case .claude:
            if let d = job.claudeConfigDir, !d.isEmpty { env["CLAUDE_CONFIG_DIR"] = d }
            spec = ChildProcessSpec(executable: exe, arguments: claudeVerifierArguments(model: choice.model, prompt: prompt),
                                    environment: env, currentDirectory: cwd, timeout: .seconds(verifierTimeout), outputLimit: 2 << 20)
        case .codex:
            if let d = job.codexConfigDir, !d.isEmpty { env["CODEX_HOME"] = d }
            let file = FileManager.default.temporaryDirectory.appending(path: "joiner-verify-\(UUID().uuidString).txt")
            outFile = file
            spec = ChildProcessSpec(executable: exe, arguments: codexVerifierArguments(model: choice.model, cwd: job.cwd, outputFile: file.path),
                                    environment: env, currentDirectory: cwd, stdin: Data(prompt.utf8),
                                    timeout: .seconds(verifierTimeout), outputLimit: 2 << 20)
        }
        // Its own process group: the timeout kills the verifier and everything it started.
        let r = await ChildProcess.run(spec)
        let lastMessage = outFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        if let outFile { try? FileManager.default.removeItem(at: outFile) }
        if let e = r.launchError { return failed(e) }
        if r.timedOut { return failed("It timed out after \(verifierTimeout / 60) minutes.") }
        let text: String
        switch choice.kind {
        case .claude: text = parseSideAnswer(r.stdout) ?? String(decoding: r.stdout, as: UTF8.self)
        case .codex: text = lastMessage ?? String(decoding: r.stdout, as: UTF8.self)
        }
        if let verdict = parseVerdict(text) { return VerifierRun(outcome: .verdict(verdict), label: label) }
        let stderr = r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        return failed(stderr.isEmpty ? "It gave no verdict." : "It gave no verdict: " + String(stderr.suffix(200)))
    }
}

// MARK: Fast-fail pre-checks

/// Cheap checks that run before any test command or model gets involved. They read the diff text only
/// (no process, no build slot), so a broken candidate never costs a build or a judge call.
enum FastFail {
    /// Problems found in a unified diff. Empty means it passed the fast checks.
    static func problems(inDiff diff: String) -> [String] {
        var problems: [String] = []
        if diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ["The diff is empty."]
        }
        var file = ""
        var markers = 0
        var firstMarker: String?
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+++ b/") { file = String(line.dropFirst(6)); continue }
            guard line.hasPrefix("+"), !line.hasPrefix("+++") else { continue }
            let added = line.dropFirst()
            if added.hasPrefix("<<<<<<< ") || added == "=======" || added.hasPrefix(">>>>>>> ") {
                if added == "=======" { continue }   // alone it is also a Markdown rule; the other two mark a conflict
                markers += 1
                if firstMarker == nil { firstMarker = file }
            }
        }
        if markers > 0 {
            problems.append("Leftover merge conflict markers\(firstMarker.map { " in \($0)" } ?? "").")
        }
        return problems
    }
}

// MARK: Blind judge

/// The blind second-model judge for a tournament: candidates are labelled A, B, C so the judge never
/// sees a harness or model name.
enum BlindJudge {
    static func label(_ index: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return index < letters.count ? String(letters[index]) : "C\(index)"
    }

    static func prompt(task: String, diffs: [(label: String, diff: String)]) -> String {
        var parts = ["""
        You are judging several solutions to the same task. Each one already builds and passes its tests. \
        Score each from 0 to 100 for correctness, completeness, fit with the codebase and how small and \
        clean the change is. You cannot run commands or change files.

        Task:
        \(task)
        """]
        for d in diffs {
            parts.append("Solution \(d.label):\n\(d.diff.isEmpty ? "(empty)" : String(d.diff.prefix(Daemon.verifierDiffLimit)))")
        }
        parts.append("""
        Answer with one JSON object and nothing else: {"scores": {"A": {"score": 80, "notes": "one short sentence"}}}, \
        with one entry per solution label.
        """)
        return parts.joined(separator: "\n\n")
    }

    /// label to score and notes. Tolerates prose around the JSON; ignores entries without a number.
    static func parse(_ text: String) -> [String: (score: Double, notes: String)] {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
              let obj = try? JSONSerialization.jsonObject(with: Data(text[open...close].utf8)) as? [String: Any],
              let scores = obj["scores"] as? [String: Any] else { return [:] }
        var out: [String: (Double, String)] = [:]
        for (label, v) in scores {
            guard let d = v as? [String: Any], let s = (d["score"] as? NSNumber)?.doubleValue else { continue }
            out[label] = (min(100, max(0, s)), (d["notes"] as? String) ?? "")
        }
        return out
    }
}
