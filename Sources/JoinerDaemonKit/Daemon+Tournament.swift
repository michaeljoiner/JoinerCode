import Foundation
import Synchronization
import JoinerProtocol
import JoinerProcess

extension Daemon {
    /// One tournament at a time: every candidate is a full agent plus a build, and this Mac is short on memory.
    static let tournamentRunning = Mutex(false)
    static let candidateTimeoutSeconds = 30 * 60

    /// startTournament. The reply goes out when the whole run has ended.
    func handleStartTournament(_ c: Connection, _ rid: String, _ request: TournamentRequest) {
        guard let project = projects[request.projectID] else { reply(c, rid, false, "no such project"); return }
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { reply(c, rid, false, "The tournament needs a task."); return }
        guard request.slots.count >= 2 else { reply(c, rid, false, "A tournament needs at least two contenders."); return }
        guard request.slots.count <= 6 else { reply(c, rid, false, "A tournament takes at most six contenders."); return }
        let unsupported = request.slots.filter { !Self.tournamentHarnesses.contains($0.harnessID) }
        guard unsupported.isEmpty else {
            reply(c, rid, false, "Tournaments can run " + Self.tournamentHarnesses.sorted().joined(separator: " and ")
                  + " for now, not " + unsupported.map(\.harnessID).joined(separator: ", ") + "."); return
        }
        guard Self.tournamentRunning.withLock({ let was = $0; $0 = true; return !was }) else {
            reply(c, rid, false, "A tournament is already running. Wait for it to finish."); return
        }
        var req = request
        req.prompt = prompt
        let env = tournamentEnvironment(project: project, claudeDir: project.defaultAccounts["claude"].flatMap { accounts[$0]?.configDir },
                                        codexDir: project.defaultAccounts["codex"].flatMap { accounts[$0]?.configDir })
        let store = tournamentStore()
        let runID = UUID().uuidString
        Task { [self] in
            let summary = await TournamentOrchestrator.run(req, env: env, runID: runID) { update in
                store.upsert(update)
                self.queue.async { self.broadcast(.tournamentUpdated(update)) }
            }
            Self.tournamentRunning.withLock { $0 = false }
            let json = (try? JSONEncoder().encode(summary)).map { String(decoding: $0, as: UTF8.self) }
            queue.async {
                self.reply(c, rid, json != nil, json == nil ? "could not encode the result" : nil, payload: json)
            }
        }
    }

    static let tournamentHarnesses: Set<HarnessID> = ["claude", "codex"]

    /// The real environment: worktrees through the workspace service, the build slot through
    /// `heavy_job_begin`, the resource governor, and headless claude or codex processes.
    func tournamentEnvironment(project: Project, claudeDir: String?, codexDir: String?) -> TournamentEnvironment {
        let workspace = self.workspace, governor = self.governor
        let slot = Self.buildSlot(router: tools, holder: "tournament:" + project.id)
        let command = project.verification?.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let setting = project.verification
        let otel = OTLPReceiver.shared.startOnDemand().map { OTLPReceiver.environment(port: $0) } ?? [:]
        return TournamentEnvironment(
            createWorktree: { s, title in
                try await workspace.createWorktree(project: project, sessionID: "tournament-" + s.id, title: title)
            },
            removeWorktree: { wt in
                try? await workspace.removeWorktree(wt, project: project, force: true)
                // The branch holds work nobody wants; the manager keeps unmerged branches, so drop it.
                await Self.deleteBranch(wt.branch, root: project.rootPath)
            },
            diff: { cwd, base in await Self.collectDiff(workspace: workspace, cwd: cwd, base: base) },
            runHarness: { s, prompt, cwd in
                await Self.runCandidateProcess(s, prompt: prompt, cwd: cwd, configDir: s.harnessID == "claude" ? claudeDir : codexDir, extraEnv: otel)
            },
            beginBuildSlot: { label in
                switch await slot.begin(label) { case .success(let id): id; case .failure: nil }
            },
            endBuildSlot: { id in await slot.end(id) },
            admit: {
                let v = await governor.admitAgentStart()
                return v.level == .hold ? v.reasons.joined(separator: "; ") : nil
            },
            testCommand: command.flatMap { $0.isEmpty ? nil : $0 },
            fastCheckCommand: FastCheckConfig.command(root: project.rootPath),
            judge: { task, cands in
                await Self.runBlindJudge(task: task, candidates: cands, setting: setting, claudeDir: claudeDir, codexDir: codexDir)
            })
    }

    // MARK: Candidate process

    static func claudeCandidateArguments(model: String?, effort: String?, prompt: String) -> [String] {
        var a = ["-p", "--no-session-persistence", "--output-format", "json", "--permission-mode", "acceptEdits"]
        if let model, SpawnRequest.isValidModel(model) { a += ["--model", model] }
        if let effort, !effort.isEmpty, effort.allSatisfy({ $0.isLetter }) { a += ["--effort", effort] }
        return a + ["--", prompt]
    }

    static func codexCandidateArguments(model: String?, cwd: String) -> [String] {
        var a = ["exec", "--sandbox", "workspace-write", "--ephemeral", "--skip-git-repo-check", "--color", "never", "-C", cwd]
        if let model, SpawnRequest.isValidModel(model) { a += ["-m", model] }
        return a + ["-"]
    }

    /// `total_cost_usd` from `claude -p --output-format json`.
    static func parseClaudeCost(_ data: Data) -> Double {
        ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["total_cost_usd"] as? NSNumber)?.doubleValue ?? 0
    }

    private static func locate(_ name: String) async -> String? {
        await withCheckedContinuation { (k: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { k.resume(returning: LoginEnvironment.locate(name)) }
        }
    }

    private static func cleanEnvironment(configDir: String?, harness: HarnessID, extra: [String: String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") { env[key] = nil }
        env["PATH"] = LoginEnvironment.cachedPATH
        if let configDir, !configDir.isEmpty { env[harness == "claude" ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"] = configDir }
        for (k, v) in extra { env[k] = v }
        return env
    }

    static func runCandidateProcess(_ s: TournamentSlot, prompt: String, cwd: String, configDir: String?,
                                    extraEnv: [String: String]) async -> TournamentHarnessRun {
        let started = Date()
        func done(_ err: String?, cost: Double = 0) -> TournamentHarnessRun {
            TournamentHarnessRun(elapsedSeconds: Date().timeIntervalSince(started), costUSD: cost, error: err)
        }
        guard let exe = await locate(s.harnessID) else { return done("Could not find \(s.harnessID) on the login PATH.") }
        let env = cleanEnvironment(configDir: configDir, harness: s.harnessID, extra: extraEnv)
        let spec: ChildProcessSpec
        if s.harnessID == "claude" {
            spec = ChildProcessSpec(executable: exe, arguments: claudeCandidateArguments(model: s.model, effort: s.effort, prompt: prompt),
                                    environment: env, currentDirectory: cwd, timeout: .seconds(candidateTimeoutSeconds), outputLimit: 2 << 20)
        } else {
            spec = ChildProcessSpec(executable: exe, arguments: codexCandidateArguments(model: s.model, cwd: cwd),
                                    environment: env, currentDirectory: cwd, stdin: Data(prompt.utf8),
                                    timeout: .seconds(candidateTimeoutSeconds), outputLimit: 2 << 20)
        }
        let r = await ChildProcess.run(spec)
        if let e = r.launchError { return done(e) }
        if r.timedOut { return done("It timed out after \(candidateTimeoutSeconds / 60) minutes.") }
        let cost = s.harnessID == "claude" ? parseClaudeCost(r.stdout) : 0
        if r.exitCode != 0 {
            let err = r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            return done("It exited with status \(r.exitCode)" + (err.isEmpty ? "." : ": " + String(err.suffix(200))), cost: cost)
        }
        return done(nil, cost: cost)
    }

    private static func deleteBranch(_ branch: String, root: String) async {
        guard let git = await locate("git") else { return }
        _ = await ChildProcess.run(ChildProcessSpec(executable: git, arguments: ["branch", "-D", branch],
                                                    currentDirectory: root, timeout: .seconds(30), outputLimit: 4096))
    }

    // MARK: Judge

    /// A read-only run on another model than the candidates mostly used. Candidates are labelled A, B, C
    /// in the prompt; the answer maps back to slot ids. Empty on any failure (the ranking then falls to
    /// cost, diff size and speed).
    static func runBlindJudge(task: String, candidates: [(id: String, diff: String)], setting: ProjectVerificationSettings?,
                              claudeDir: String?, codexDir: String?) async -> [String: (score: Double, notes: String)] {
        let labelled = candidates.enumerated().map { (label: BlindJudge.label($0.offset), id: $0.element.id, diff: $0.element.diff) }
        let prompt = BlindJudge.prompt(task: task, diffs: labelled.map { (label: $0.label, diff: $0.diff) })
        let codex = await locate("codex")
        let choice = verifierChoice(workerHarness: "claude", setting: setting, codexInstalled: codex != nil)
        guard let exe = choice.kind == .codex ? codex : await locate("claude") else { return [:] }
        let spec: ChildProcessSpec
        var outFile: URL?
        switch choice.kind {
        case .claude:
            spec = ChildProcessSpec(executable: exe, arguments: claudeVerifierArguments(model: choice.model, prompt: prompt),
                                    environment: cleanEnvironment(configDir: claudeDir, harness: "claude", extra: [:]),
                                    timeout: .seconds(verifierTimeout), outputLimit: 2 << 20)
        case .codex:
            let file = FileManager.default.temporaryDirectory.appending(path: "joiner-judge-\(UUID().uuidString).txt")
            outFile = file
            spec = ChildProcessSpec(executable: exe, arguments: codexVerifierArguments(model: choice.model, cwd: NSTemporaryDirectory(), outputFile: file.path),
                                    environment: cleanEnvironment(configDir: codexDir, harness: "codex", extra: [:]),
                                    stdin: Data(prompt.utf8), timeout: .seconds(verifierTimeout), outputLimit: 2 << 20)
        }
        let r = await ChildProcess.run(spec)
        let last = outFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        if let outFile { try? FileManager.default.removeItem(at: outFile) }
        guard r.launchError == nil, !r.timedOut else { return [:] }
        let text = choice.kind == .claude ? (parseSideAnswer(r.stdout) ?? String(decoding: r.stdout, as: UTF8.self))
                                          : (last ?? String(decoding: r.stdout, as: UTF8.self))
        let byLabel = BlindJudge.parse(text)
        var out: [String: (score: Double, notes: String)] = [:]
        for l in labelled { if let v = byLabel[l.label] { out[l.id] = v } }
        return out
    }
}
