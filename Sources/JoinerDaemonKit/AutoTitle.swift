import Foundation
import JoinerProtocol
import JoinerProcess

// Automatic agent names. A small model (Claude Haiku, Codex's smallest, Antigravity's Flash) writes a
// two to four word name from what the agent is doing: its first prompt or spawn brief, its board task,
// the owner's last few messages and its latest reply. It runs on the session's own harness and account,
// so the cost lands where the agent's does.
//
// When: once the first prompt arrives, then only when the work moved on (the board task changed, or
// five more owner prompts and half an hour since the last naming). Nothing new, nothing runs. A name the
// owner gave is pinned and never touched. One naming at a time, queued; never through the build slot.

/// One naming, built on the daemon queue.
struct AutoTitleJob: Sendable, Equatable {
    var sessionID: SessionID
    /// Which CLI runs it: "claude", "codex" or "agy".
    var provider: HarnessID
    var model: String
    /// The account's config folder (CLAUDE_CONFIG_DIR, CODEX_HOME, or HOME for Antigravity).
    var configDir: String?
    var prompt: String
}

/// Runs one naming and returns the model's raw answer text, nil when it failed. Tests swap in a fake.
typealias AutoTitleRunner = @Sendable (AutoTitleJob) async -> String?

/// What the daemon remembers per session between namings (queue-confined, not saved: after a daemon
/// restart an auto-named agent counts as freshly named).
struct AutoTitleState: Equatable {
    var firstPrompt: String?
    /// The owner's latest prompts, oldest first.
    var recentPrompts: [String] = []
    var promptsSinceNaming = 0
    var named = false
    var lastNamedAt: Date?
    /// The board task the last naming saw.
    var namedTaskID: TaskID?
    var failures = 0
    var lastFailureAt: Date?
    /// A Reader message was counted this turn (harnesses without prompt hooks count turns instead).
    var promptThisTurn = false
}

enum AutoTitleReason: Equatable { case first, taskChanged, movedOn }

/// Queue and per-session state, on the daemon queue.
struct AutoTitleHub {
    var states: [SessionID: AutoTitleState] = [:]
    var running: SessionID?
    var waiting: [SessionID] = []
    /// Tests swap in a fake; nil runs the real CLI.
    var runner: AutoTitleRunner?
}

enum AutoTitle {
    static let refreshPrompts = 5
    static let refreshInterval: TimeInterval = 30 * 60
    /// A changed board task renames, but not twice within this.
    static let taskChangeGap: TimeInterval = 2 * 60
    static let retryAfterFailure: TimeInterval = 5 * 60
    static let maxFailures = 3
    static let keptPrompts = 3
    static let maxFormerTitles = 5
    static let maxLength = 40
    static let timeout = 90

    // MARK: When

    /// Why `s` should be named now, or nil. Pure, so the throttling is testable.
    static func reason(session s: Session, state: AutoTitleState, hasContext: Bool, now: Date) -> AutoTitleReason? {
        guard !s.isCoordinator, s.titleSource != .owner, s.harnessID != "generic", s.state != .exited else { return nil }
        if state.failures >= maxFailures { return nil }
        if let f = state.lastFailureAt, now.timeIntervalSince(f) < retryAfterFailure { return nil }
        guard state.named else { return hasContext ? .first : nil }
        let since = state.lastNamedAt.map { now.timeIntervalSince($0) } ?? .infinity
        if let t = s.taskID, t != state.namedTaskID, since >= taskChangeGap { return .taskChanged }
        if state.promptsSinceNaming >= refreshPrompts, since >= refreshInterval { return .movedOn }
        return nil
    }

    /// An owner prompt worth counting: not a peer's or JoinerCode's message, not a slash command.
    static func ownerPrompt(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("/"), !t.hasPrefix("Message from "), !t.hasPrefix("<") else { return nil }
        return t
    }

    // MARK: Prompt

    static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }

    /// A few hundred tokens at most: the model needs the gist, not the conversation.
    static func prompt(currentTitle: String, task: String?, firstPrompt: String?, recent: [String], reply: String?) -> String {
        var lines = ["""
        Name a coding agent's session from what it is working on. Reply with the name only: 2 to 4 words, \
        sentence case, no punctuation, no quotes. Describe the work, for example "Fix map info box" or \
        "Widget jank pass".
        """, ""]
        lines.append("Current name: " + clip(currentTitle, 60))
        if let task, !task.isEmpty { lines.append("Board task: " + clip(task, 120)) }
        if let firstPrompt, !firstPrompt.isEmpty { lines.append("First request: " + clip(firstPrompt, 500)) }
        let later = recent.filter { $0 != firstPrompt }.suffix(keptPrompts)
        if !later.isEmpty { lines.append("Latest requests:"); lines += later.map { "- " + clip($0, 200) } }
        if let reply, !reply.isEmpty { lines.append("Agent's latest reply: " + clip(reply, 300)) }
        return lines.joined(separator: "\n")
    }

    // MARK: Command lines

    static let systemPrompt = "You write short names for coding sessions. Answer with the name only."

    /// One shot, no tools, no MCP servers, no slash commands, nothing saved, a short system prompt.
    static func claudeArguments(model: String, prompt: String) -> [String] {
        ["-p", "--model", model, "--no-session-persistence", "--tools", "", "--strict-mcp-config",
         "--disable-slash-commands", "--output-format", "json", "--system-prompt", systemPrompt, "--", prompt]
    }

    /// Read-only sandbox, nothing saved, low effort, the answer written to `outputFile`. The prompt
    /// comes on stdin (`-`), as for the verifier.
    static func codexArguments(model: String, cwd: String, outputFile: String) -> [String] {
        ["exec", "--sandbox", "read-only", "--ephemeral", "--skip-git-repo-check", "--color", "never",
         "-m", model, "-c", "model_reasoning_effort=\"low\"", "-C", cwd, "-o", outputFile, "-"]
    }

    /// Print mode, plain text out. The prompt is the flag's value, so it can't read as another flag.
    static func agyArguments(model: String, prompt: String) -> [String] {
        ["--model", model, "--disable-slash-commands", "--print", HarnessPromptArg.safe(prompt)]
    }

    /// The environment variable that points the CLI at an account.
    static func accountVariable(_ provider: HarnessID) -> String? {
        switch provider {
        case "claude": "CLAUDE_CONFIG_DIR"
        case "codex": "CODEX_HOME"
        case "agy": "HOME"
        default: nil
        }
    }

    // MARK: Output

    /// The model to name with from `agy models`' list: a Gemini one at low effort, the last listed (Antigravity
    /// lists its largest first).
    static func smallestGemini(in list: String) -> String? {
        list.split(whereSeparator: \.isNewline).compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) }
            .last { $0.hasPrefix("gemini-") && $0.hasSuffix("-low") }
    }

    /// The `result` of `claude -p --output-format json`, else the text as is.
    /// Starts a runner's answer that is a failure report, not model output (never a name).
    static let failureMarker = "\u{1}joiner-autoname-failed: "

    static func answerText(provider: HarnessID, output: String) -> String {
        if provider == "claude", let obj = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] {
            if obj["is_error"] as? Bool == true { return "" }
            return obj["result"] as? String ?? ""
        }
        return output
    }

    static let junk: Set<String> = ["untitled", "agent", "session", "name", "none", "n/a", "na", "unknown", "title",
                                    "new session", "coding session", "session name", "no name", "error"]
    static let refusalStarts = ["i ", "i'm", "im ", "sorry", "as an", "here is", "here's", "error", "the name", "unable"]

    /// One clean name from the model's answer, or nil for anything that isn't one: the first line with
    /// words, labels, quotes, markdown and punctuation stripped, sentence case, at most 40 characters.
    static func sanitize(_ raw: String) -> String? {
        guard let line = raw.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        var s = String(line)
        for label in ["name:", "title:", "session name:", "session:"] where s.lowercased().hasPrefix(label) {
            s = String(s.dropFirst(label.count))
        }
        // Keep letters, digits and a few joiners; everything else becomes a space.
        let kept = s.map { c -> Character in
            c.isLetter || c.isNumber || c == "-" || c == "+" || c == "#" || c == "'" || c == "." ? c : " "
        }
        var words = String(kept).split(separator: " ").map { w in
            String(w).trimmingCharacters(in: CharacterSet(charactersIn: "-'."))
        }.filter { !$0.isEmpty && $0.contains(where: { $0.isLetter || $0.isNumber }) }
        guard !words.isEmpty, words.count <= 6 else { return nil }
        // Sentence case: a model's Title Case loses its capitals after the first word; acronyms and
        // mixed case (iOS, API, SwiftUI) stay as they are.
        if words.count > 1 {
            for i in 1..<words.count {
                let w = words[i]
                if let f = w.first, f.isUppercase, w.dropFirst().allSatisfy({ !$0.isLetter || $0.isLowercase }), w.count > 1 || f != "I" {
                    words[i] = w.lowercased()
                }
            }
        }
        if let f = words[0].first, f.isLowercase { words[0] = f.uppercased() + words[0].dropFirst() }
        var name = words.joined(separator: " ")
        if name.count > maxLength {
            var cut = ""
            for w in words {
                let next = cut.isEmpty ? w : cut + " " + w
                if next.count > maxLength { break }
                cut = next
            }
            name = cut
        }
        let lower = name.lowercased()
        guard !name.isEmpty, name.count >= 3, !junk.contains(lower),
              !refusalStarts.contains(where: { lower.hasPrefix($0) }), !lower.contains("http") else { return nil }
        return name
    }

    /// Old names, newest first, without the new one and without repeats.
    static func formerTitles(adding old: String, to list: [String]?, newTitle: String) -> [String]? {
        var out = [old] + (list ?? [])
        var seen = Set<String>()
        out = out.filter { !$0.isEmpty && $0.lowercased() != newTitle.lowercased() && seen.insert($0.lowercased()).inserted }
        return out.isEmpty ? nil : Array(out.prefix(maxFormerTitles))
    }
}

/// A prompt passed as an argv value must never read as a flag.
enum HarnessPromptArg {
    static func safe(_ p: String) -> String { p.hasPrefix("-") ? " " + p : p }
}

extension Daemon {
    // MARK: Signals

    /// A session started: its spawn brief or first prompt is the first thing to name it from.
    func autoTitleSessionStarted(_ s: Session, _ req: NewSessionRequest) {
        guard config.autoTitle else { return }
        var st = AutoTitleState()
        if let p = req.initialPrompt.flatMap(AutoTitle.ownerPrompt) { st.firstPrompt = String(p.prefix(2000)) }
        autoTitle.states[s.id] = st
        autoTitleConsider(s.id)
    }

    /// From every hook. Claude's UserPromptSubmit carries the prompt the owner sent.
    func autoTitleHook(event: String, payload: Data, sessionID sid: SessionID) {
        guard config.autoTitle, event == "UserPromptSubmit",
              let obj = HookJSON.object(payload), (obj["agent_id"] as? String ?? "").isEmpty,
              let text = obj["prompt"] as? String else { return }
        autoTitleNotePrompt(text, sessionID: sid)
    }

    /// A message the owner sent from the Reader. Claude sessions report it again through their prompt
    /// hook, so only the others count it here.
    func autoTitleReaderMessage(_ text: String, sessionID sid: SessionID) {
        guard config.autoTitle, let s = sessions[sid], s.harnessID != "claude" else { return }
        autoTitleNotePrompt(text, sessionID: sid)
        autoTitle.states[sid]?.promptThisTurn = true
    }

    func autoTitleNotePrompt(_ text: String, sessionID sid: SessionID) {
        guard let p = AutoTitle.ownerPrompt(text) else { return }
        var st = autoTitleState(sid)
        let clipped = String(p.prefix(2000))
        if st.firstPrompt == nil { st.firstPrompt = clipped }
        st.recentPrompts.append(clipped)
        if st.recentPrompts.count > AutoTitle.keptPrompts { st.recentPrompts.removeFirst(st.recentPrompts.count - AutoTitle.keptPrompts) }
        if st.named { st.promptsSinceNaming += 1 }
        autoTitle.states[sid] = st
        autoTitleConsider(sid)
    }

    /// From `commit`: a new board task, or (harnesses without a prompt hook) a finished turn.
    func autoTitleSessionCommitted(old: Session?, new s: Session) {
        guard config.autoTitle, let old else { return }
        if s.state == .exited, old.state != .exited {
            autoTitle.states[s.id] = nil
            autoTitle.waiting.removeAll { $0 == s.id }
            return
        }
        var check = old.taskID != s.taskID && s.taskID != nil
        let turnEnded = old.state == .working && (s.state == .done || s.state == .ready || s.state == .needsInput)
        if turnEnded, s.harnessID != "claude" {
            var st = autoTitleState(s.id)
            if st.named, !st.promptThisTurn { st.promptsSinceNaming += 1 }
            st.promptThisTurn = false
            autoTitle.states[s.id] = st
            check = true
        }
        if check { autoTitleConsider(s.id) }
    }

    func autoTitleState(_ sid: SessionID) -> AutoTitleState {
        if let st = autoTitle.states[sid] { return st }
        var st = AutoTitleState()
        // After a daemon restart an auto-named agent counts as freshly named, so it waits for new work.
        if let s = sessions[sid], s.titleSource == .auto {
            st.named = true; st.lastNamedAt = Date(); st.namedTaskID = s.taskID
        }
        return st
    }

    // MARK: Queue

    func autoTitleConsider(_ sid: SessionID, now: Date = Date()) {
        guard config.autoTitle, let s = sessions[sid] else { return }
        let st = autoTitleState(sid)
        autoTitle.states[sid] = st
        guard autoTitle.running != sid, !autoTitle.waiting.contains(sid),
              AutoTitle.reason(session: s, state: st, hasContext: autoTitleHasContext(s, st), now: now) != nil else { return }
        autoTitle.waiting.append(sid)
        autoTitlePump()
    }

    private func autoTitleHasContext(_ s: Session, _ st: AutoTitleState) -> Bool {
        st.firstPrompt != nil || autoTitleTaskTitle(s) != nil
            || (s.harnessID != "claude" && (s.lastMessage?.isEmpty == false) && s.state != .starting && s.state != .ready)
    }

    private func autoTitleTaskTitle(_ s: Session) -> String? {
        s.taskID.flatMap { coord.store.tasks[$0] }.map { "#\($0.number) \($0.title)" }
    }

    /// Starts the next naming when none is running. Each one is re-checked here: the owner may have
    /// renamed the agent while it waited.
    func autoTitlePump() {
        while autoTitle.running == nil, !autoTitle.waiting.isEmpty {
            let sid = autoTitle.waiting.removeFirst()
            guard let s = sessions[sid] else { continue }
            let st = autoTitleState(sid)
            guard AutoTitle.reason(session: s, state: st, hasContext: autoTitleHasContext(s, st), now: Date()) != nil,
                  let job = autoTitleJob(s, st) else { continue }
            autoTitle.running = sid
            let runner = autoTitle.runner ?? Self.defaultAutoTitleRunner
            let taskAtStart = s.taskID
            Task { [self] in
                let raw = await runner(job)
                queue.async { self.autoTitleFinished(sid, raw: raw, provider: job.provider, taskAtStart: taskAtStart) }
            }
        }
    }

    /// The provider, model and account for `s`, or nil when it can't be named now (naming is off for
    /// its harness, no Claude account to fall back on, or the account is at its usage limit).
    func autoTitleJob(_ s: Session, _ st: AutoTitleState) -> AutoTitleJob? {
        let project = projects[s.projectID]
        func model(_ h: HarnessID) -> String? {
            LaunchDefaultsResolver.titleModel(harness: h, project: project?.launchDefaults?[h],
                                              global: harnessInfos.first { $0.id == h }?.launchDefaults)
        }
        func limited(_ accountID: AccountID?, _ h: HarnessID) -> Bool {
            let key = accountID.map { "account:" + $0 } ?? "harness:" + h
            if coord.extras.limits.limit(key) != nil { return true }
            guard let a = accountID.flatMap({ accounts[$0] }) else { return false }
            return [a.usage, a.weeklyUsage].contains { ($0?.fraction ?? 0) >= 0.99 }
        }
        let provider: HarnessID
        let accountID: AccountID?
        if AutoTitle.accountVariable(s.harnessID) != nil, HarnessLaunchDefaults.builtinTitleModel(s.harnessID) != nil {
            guard s.usageLimit == nil, !limited(s.accountID, s.harnessID) else { return nil }
            provider = s.harnessID; accountID = s.accountID
        } else {
            // Others: Claude, on an account that has room. The project's default Claude account first.
            let claude = accounts.values.filter { $0.harnessID == "claude" && !limited($0.id, "claude") }
                .sorted { ($0.usage?.fraction ?? 0) < ($1.usage?.fraction ?? 0) }
            let preferred = project?.defaultAccounts["claude"].flatMap { id in claude.first { $0.id == id } }
            guard let a = preferred ?? claude.first else { return nil }
            provider = "claude"; accountID = a.id
        }
        guard let m = model(provider) else { return nil }
        let reply = s.lastMessage.flatMap { $0.isEmpty ? nil : $0 }
        let prompt = AutoTitle.prompt(currentTitle: s.title, task: autoTitleTaskTitle(s), firstPrompt: st.firstPrompt,
                                      recent: st.recentPrompts, reply: reply)
        return AutoTitleJob(sessionID: s.id, provider: provider, model: m,
                            configDir: accountID.flatMap { accounts[$0]?.configDir }, prompt: prompt)
    }

    func autoTitleFinished(_ sid: SessionID, raw: String?, provider: HarnessID, taskAtStart: TaskID?) {
        autoTitle.running = nil
        defer { autoTitlePump() }
        guard var s = sessions[sid] else { autoTitle.states[sid] = nil; return }
        var st = autoTitleState(sid)
        let now = Date()
        let failed = raw.flatMap { $0.hasPrefix(AutoTitle.failureMarker) ? String($0.dropFirst(AutoTitle.failureMarker.count)) : nil }
        guard failed == nil, let raw, let name = AutoTitle.sanitize(AutoTitle.answerText(provider: provider, output: raw)) else {
            st.failures += 1; st.lastFailureAt = now
            autoTitle.states[sid] = st
            let why = failed ?? raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "empty answer" : AutoTitle.clip($0, 120) }
            log("auto name for \(sid.prefix(8)) failed (\(st.failures)) with \(provider)" + (why.map { ": " + AutoTitle.clip($0, 160) } ?? ""))
            return
        }
        st.named = true; st.lastNamedAt = now; st.namedTaskID = taskAtStart
        st.promptsSinceNaming = 0; st.failures = 0; st.lastFailureAt = nil
        autoTitle.states[sid] = st
        // The owner renamed it while the model thought: theirs wins.
        guard s.titleSource != .owner, !s.isCoordinator else { return }
        if name.lowercased() == s.title.lowercased() {
            if s.titleSource != .auto { s.titleSource = .auto; commit(s) }
            return
        }
        s.formerTitles = AutoTitle.formerTitles(adding: s.title, to: s.formerTitles, newTitle: name)
        log("auto name for \(sid.prefix(8)): \(s.title) -> \(name)")
        s.title = name; s.titleSource = .auto
        commit(s)
        autoTitleConsider(sid)
    }

    // MARK: Owner

    /// The owner renamed it: pinned from now on. The old name still addresses it.
    func autoTitleOwnerRenamed(_ s: inout Session, to title: String) {
        if title != s.title { s.formerTitles = AutoTitle.formerTitles(adding: s.title, to: s.formerTitles, newTitle: title) }
        s.title = title
        s.titleSource = .owner
        autoTitle.waiting.removeAll { $0 == s.id }
    }

    func handleSetAutoTitle(_ c: Connection, _ rid: String, _ sid: SessionID, enabled: Bool) {
        guard var s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        guard !s.isCoordinator else { reply(c, rid, false, "The Coordinator keeps its name."); return }
        if enabled {
            guard s.titleSource == .owner else { reply(c, rid, true); return }
            s.titleSource = nil
            var st = autoTitleState(sid)
            st.named = false; st.failures = 0; st.lastFailureAt = nil
            autoTitle.states[sid] = st
            commit(s)
            autoTitleConsider(sid)
        } else {
            guard s.titleSource != .owner else { reply(c, rid, true); return }
            s.titleSource = .owner
            autoTitle.waiting.removeAll { $0 == sid }
            commit(s)
        }
        reply(c, rid, true)
    }

    // MARK: Running the CLI

    static let defaultAutoTitleRunner: AutoTitleRunner = { job in await runAutoTitle(job) }

    /// Runs in an empty folder of its own, so no project instructions or files come along.
    static func runAutoTitle(_ job: AutoTitleJob) async -> String? {
        let exe = await withCheckedContinuation { (k: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async { k.resume(returning: LoginEnvironment.locate(job.provider)) }
        }
        guard let exe else { return nil }
        let dir = FileManager.default.temporaryDirectory.appending(path: "joiner-autoname-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: dir) }
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") || key.hasPrefix("JOINER_") { env[key] = nil }
        env["PATH"] = LoginEnvironment.cachedPATH
        if let v = AutoTitle.accountVariable(job.provider), let d = job.configDir, !d.isEmpty { env[v] = d }
        let outFile = dir.appending(path: "answer.txt").path
        let args: [String]
        var stdin: Data?
        switch job.provider {
        case "codex":
            args = AutoTitle.codexArguments(model: job.model, cwd: dir.path, outputFile: outFile)
            stdin = Data(job.prompt.utf8)
        case "agy": args = AutoTitle.agyArguments(model: job.model, prompt: job.prompt)
        default: args = AutoTitle.claudeArguments(model: job.model, prompt: job.prompt)
        }
        func run(_ args: [String]) async -> ChildProcessResult {
            await ChildProcess.run(ChildProcessSpec(
                executable: exe, arguments: args, environment: env, currentDirectory: dir.path, stdin: stdin,
                timeout: .seconds(AutoTitle.timeout), outputLimit: 256 << 10))
        }
        var r = await run(args)
        // Antigravity renames its models between versions; ask it what it has now and use its smallest.
        if job.provider == "agy", r.exitCode != 0, String(decoding: r.stderr + r.stdout, as: UTF8.self).contains("invalid model selection"),
           let model = AutoTitle.smallestGemini(in: String(decoding: await run(["models"]).stdout, as: UTF8.self)), model != job.model {
            r = await run(AutoTitle.agyArguments(model: model, prompt: job.prompt))
        }
        if let e = r.launchError { return AutoTitle.failureMarker + "could not start: " + e }
        if r.timedOut { return AutoTitle.failureMarker + "timed out after \(Int(AutoTitle.timeout)) s" }
        // A failing CLI often prints nothing on stdout; its exit code and stderr say why.
        if r.exitCode != 0, String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let err = String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return AutoTitle.failureMarker + "exit \(r.exitCode)" + (err.isEmpty ? ", no output" : ": " + err)
        }
        if job.provider == "codex" {
            return (try? String(contentsOfFile: outFile, encoding: .utf8)) ?? String(decoding: r.stdout, as: UTF8.self)
        }
        return String(decoding: r.stdout, as: UTF8.self)
    }
}
