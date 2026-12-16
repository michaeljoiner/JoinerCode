import Foundation
import JoinerProtocol

// Transcript browser (daemon side): past conversations per project across harnesses. Listing, search
// and reading run off the daemon queue and only when a client asks; nothing watches or polls.
// Resuming or forking starts a new session. Rewind (Claude Code only) copies the conversation up to a
// prompt into a new transcript file and, when asked, restores files with `claude --rewind-files`.

extension Daemon {
    /// Handles the transcript browser commands. False means "not mine".
    func handleTranscriptCommand(_ c: Connection, _ rid: String, _ command: Command) -> Bool {
        switch command {
        case .listTranscripts(let pid, let query): handleListTranscripts(c, rid, pid, query)
        case .transcriptTurns(let pid, let tid, let after): handleTranscriptTurns(c, rid, pid, tid, after)
        case .openTranscript(let pid, let tid, let fork): handleOpenTranscript(c, rid, pid, tid, fork: fork, rewind: nil)
        case .transcriptCheckpoints(let pid, let tid): handleTranscriptCheckpoints(c, rid, pid, tid)
        case .rewindTranscript(let pid, let tid, let checkpoint, let files):
            handleOpenTranscript(c, rid, pid, tid, fork: true, rewind: (checkpoint, files))
        default: return false
        }
        return true
    }

    /// Where each harness keeps its conversations: the defaults plus every account's own dir.
    func transcriptLocations() -> TranscriptLocations {
        if let fixed = coord.extras.transcriptLocations { return fixed }
        let env = ProcessInfo.processInfo.environment
        var loc = TranscriptLocations()
        loc.claude = [.init(path: readable.defaultConfigDir ?? Self.inheritedClaudeConfigDir ?? "~/.claude", accountID: nil)]
        loc.codex = [.init(path: readable.defaultCodexHome ?? env["CODEX_HOME"] ?? "~/.codex", accountID: nil)]
        let xdg = env["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "~/.local/share"
        loc.opencode = [.init(path: xdg + "/opencode/opencode.db", accountID: nil)]
        loc.pi = [.init(path: env["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "~/.pi/agent", accountID: nil)]
        for a in accounts.values.sorted(by: { $0.id < $1.id }) {
            guard let dir = a.configDir, !dir.isEmpty else { continue }
            switch a.harnessID {
            case "claude": loc.claude.append(.init(path: dir, accountID: a.id))
            case "codex": loc.codex.append(.init(path: dir, accountID: a.id))
            case "opencode", "opencode2": loc.opencode.append(.init(path: dir + "/data/opencode/opencode.db", accountID: a.id))
            case "pi": loc.pi.append(.init(path: dir, accountID: a.id))
            default: break
            }
        }
        return loc
    }

    private func transcriptReply<T: Encodable>(_ c: Connection, _ rid: String, _ value: T) {
        let json = (try? JoinerWire.encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
        reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json)
    }

    /// "harness:conversation id" to its two parts.
    static func splitTranscriptID(_ id: String) -> (harness: String, conversation: String)? {
        guard let i = id.firstIndex(of: ":") else { return nil }
        let h = String(id[..<i]), conv = String(id[id.index(after: i)...])
        return h.isEmpty || conv.isEmpty ? nil : (h, conv)
    }

    // MARK: List

    private func handleListTranscripts(_ c: Connection, _ rid: String, _ pid: ProjectID, _ query: String?) {
        guard let project = projects[pid] else { reply(c, rid, false, "no such project"); return }
        let loc = transcriptLocations()
        let external = launcher as? any ExternalTranscriptProvider
        let live = status.conversationIDs.compactMap { (sid, cid) -> (String, SessionID)? in
            sessions[sid].map { $0.projectID == pid && $0.state != .exited ? (cid, sid) : nil } ?? nil
        }
        let root = project.rootPath
        Task.detached { [self] in
            var list = TranscriptCatalog.list(loc, root: root, query: query)
            if let external {
                let needle = query?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                var more = external.transcripts(roots: TranscriptCatalog.roots(root))
                if !needle.isEmpty {
                    more = more.compactMap { t in
                        var t = t
                        guard let s = TranscriptCatalog.snippet(t.title, needle) ?? t.snippet.flatMap({ TranscriptCatalog.snippet($0, needle) }) else { return nil }
                        t.snippet = s; return t
                    }
                }
                list = Array((list + more).sorted { $0.updatedAt > $1.updatedAt }.prefix(TranscriptCatalog.maxResults))
            }
            for i in list.indices {
                list[i].sessionID = live.first { $0.0 == list[i].conversationID }?.1
            }
            let result = list
            queue.async { self.transcriptReply(c, rid, result) }
        }
    }

    // MARK: Read

    /// The Reader's feed id for a past conversation: "transcript:<harness>:<conversation id>". Images in
    /// it are asked for with this as the session id.
    static let transcriptFeedPrefix = "transcript:"

    /// Where a past conversation is kept, for reading, paging and images.
    enum PastTranscriptStore {
        /// A JSONL transcript, read like a live session's (`ReadableSource`).
        case file(path: String, format: TranscriptFileFormat)
        /// A Codex thread in its history database.
        case codexDatabase(path: String, threadID: String)
        /// OpenCode's database, or a launcher's own storage (agy): all turns at once.
        case served
    }

    enum TranscriptFileFormat: Sendable { case claude, codex, pi }

    static func transcriptStore(harness: String, conversationID conv: String, loc: TranscriptLocations) -> PastTranscriptStore? {
        switch harness {
        case "claude":
            return TranscriptCatalog.claudePath(loc.claude, conversationID: conv).map { .file(path: $0.path, format: .claude) }
        case "pi":
            return TranscriptCatalog.piPathAllowed(conv, loc.pi) ? .file(path: conv, format: .pi) : nil
        case "codex":
            switch TranscriptCatalog.codexStore(loc.codex, threadID: conv) {
            case .database(let db): return .codexDatabase(path: db, threadID: conv)
            case .rollout(let path): return .file(path: path, format: .codex)
            case nil: return nil
            }
        default: return .served
        }
    }

    private func handleTranscriptTurns(_ c: Connection, _ rid: String, _ pid: ProjectID, _ tid: String, _ after: String?) {
        guard projects[pid] != nil else { reply(c, rid, false, "no such project"); return }
        guard let (harness, conv) = Self.splitTranscriptID(tid) else { reply(c, rid, false, "bad conversation id"); return }
        let loc = transcriptLocations()
        let external = launcher as? any ExternalTranscriptProvider
        let history = launcher as? any ReadableHistoryProvider
        let gone = ReadableTurnsPage.unavailable("This conversation can't be read. Its files may have been moved or deleted.")
        Task.detached { [self] in
            switch Self.transcriptStore(harness: harness, conversationID: conv, loc: loc) {
            case .file(let path, let format):
                queue.async { self.browseFile(c, rid, path: path, format: format, conversationID: conv, after: after) }
                return
            case .codexDatabase(let db, let thread):
                // Rows are read per request; paging back reads only the rows asked for.
                let src = CodexHistorySource(sessionID: Self.transcriptFeedPrefix + tid, threadID: thread, dbPath: db,
                                             queue: DispatchQueue(label: "joinerd.transcript.codex"), onChange: { _ in })
                let back = ReadableCursor.beforeID(after) != nil || ConversationJump.parse(after) != nil
                if !back { src.refresh() }
                let page = src.anyPage(after: after)
                queue.async { self.transcriptReply(c, rid, page) }
            case .served, nil:
                var served: [ReadableTurn]?
                var earlier: ((String, Int) -> ReadableTurnsPage?)?
                if harness == "opencode" {
                    served = TranscriptCatalog.opencodeTurns(loc.opencode, sessionID: conv)
                } else if harness != "claude", harness != "pi", harness != "codex" {
                    served = external?.transcriptTurns(harnessID: harness, conversationID: conv)
                    if let history {
                        earlier = { id, limit in history.transcriptEarlier(harnessID: harness, conversationID: conv, before: id, limit: limit) }
                    }
                }
                let page = served.map { ReadableServedTurns(turns: $0).anyPage(after: after, earlier: earlier) } ?? gone
                queue.async { self.transcriptReply(c, rid, page) }
            }
        }
    }

    /// Reads a past conversation's file through a `ReadableSource` kept per path, so "Show earlier" pages
    /// back to the first turn however long it is. Daemon queue.
    private func browseFile(_ c: Connection, _ rid: String, path: String, format: TranscriptFileFormat, conversationID: String,
                            after: String?) {
        let src = browserSource(path: path, format: format, conversationID: conversationID)
        let daemonQueue = queue
        src.queue.async { [self] in
            src.renewLease()
            src.refresh()
            let page = src.exists ? src.anyPage(after: after)
                : .unavailable("This conversation can't be read. Its files may have been moved or deleted.")
            let json = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
            daemonQueue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
        }
    }

    /// The browser's source for a file: kept while it is read, at most `ReadableHub.browserLimit` of
    /// them (making another drops one). Daemon queue.
    func browserSource(path: String, format: TranscriptFileFormat, conversationID: String) -> ReadableSource {
        if let s = readable.browserSources[path], s.leaseActive { return s }
        readable.browserSources.removeValue(forKey: path)?.retire()
        while readable.browserSources.count >= ReadableHub.browserLimit, let oldest = readable.browserSources.keys.first {
            readable.browserSources.removeValue(forKey: oldest)?.retire()
        }
        let parser: any ReadableTranscriptParser = switch format {
        case .claude: ClaudeTurnParser()
        case .codex: CodexTurnParser()
        case .pi: PiTurnParser()
        }
        let src = ReadableSource(sessionID: Self.transcriptFeedPrefix + conversationID, conversationID: conversationID, path: path,
                                 queue: DispatchQueue(label: "joinerd.transcript", qos: .userInitiated), parser: parser,
                                 onChange: { _ in })
        src.watches = false
        src.lease.duration = ReadableHub.browserLeaseSeconds
        src.onExpire = { [weak self, weak src] in
            guard let self, let src else { return }
            self.queue.async {
                if self.readable.browserSources[path] === src { self.readable.browserSources[path] = nil }
            }
        }
        readable.browserSources[path] = src
        return src
    }

    /// One image from a past conversation (`ReadableImage.id` from `.transcriptTurns`), read from the
    /// file or database on demand.
    func handleTranscriptImage(_ c: Connection, _ rid: String, transcriptID tid: String, imageID: String) {
        let gone = "That image is no longer available."
        guard let (harness, conv) = Self.splitTranscriptID(tid) else { reply(c, rid, false, gone); return }
        let loc = transcriptLocations()
        Task.detached { [self] in
            var image: ReadableImageData?
            switch Self.transcriptStore(harness: harness, conversationID: conv, loc: loc) {
            case .file(let path, let format):
                if let at = ReadableImageID.location(imageID), let line = ReadableSource.line(path, at: at.offset, length: at.length) {
                    image = switch format {
                    case .claude: ClaudeTurnParser.image(in: line, index: at.index)
                    case .codex: CodexTurnParser.image(in: line, index: at.index)
                    case .pi: PiTurnParser.image(in: line, index: at.index)
                    }
                }
            case .codexDatabase(let db, let thread):
                image = CodexHistory.image(db: db, threadID: thread, imageID: imageID)
            case .served, nil:
                break
            }
            let json = image.flatMap { try? JoinerWire.encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            queue.async { self.reply(c, rid, json != nil, json == nil ? gone : nil, payload: json) }
        }
    }

    private func handleTranscriptCheckpoints(_ c: Connection, _ rid: String, _ pid: ProjectID, _ tid: String) {
        guard projects[pid] != nil else { reply(c, rid, false, "no such project"); return }
        guard let (harness, conv) = Self.splitTranscriptID(tid) else { reply(c, rid, false, "bad conversation id"); return }
        guard harness == "claude" else { transcriptReply(c, rid, [TranscriptCheckpoint]()); return }
        let places = transcriptLocations().claude
        Task.detached { [self] in
            let points = TranscriptCatalog.claudePath(places, conversationID: conv).map { TranscriptCatalog.claudeCheckpoints($0.path) } ?? []
            queue.async { self.transcriptReply(c, rid, points) }
        }
    }

    // MARK: Open, fork, rewind

    /// Starts a session on a past conversation. `rewind` (Claude only) first copies the conversation up to
    /// just before that prompt, and restores files to that point when asked.
    private func handleOpenTranscript(_ c: Connection, _ rid: String, _ pid: ProjectID, _ tid: String, fork: Bool,
                                      rewind: (checkpoint: String, restoreFiles: Bool)?) {
        guard let project = projects[pid] else { reply(c, rid, false, "no such project"); return }
        guard let (harness, conv) = Self.splitTranscriptID(tid), TranscriptCatalog.safeID(conv) else {
            reply(c, rid, false, "bad conversation id"); return
        }
        if rewind != nil, harness != "claude" { reply(c, rid, false, "Rewind works for Claude Code conversations only."); return }
        if !fork, let sid = status.conversationIDs.first(where: { $0.value == conv })?.key,
           let s = sessions[sid], s.projectID == pid, s.harnessID == harness, s.state != .exited {
            reply(c, rid, true, payload: #"{"sessionID":"\#(sid)"}"#); return   // already open in a tab
        }
        let loc = transcriptLocations()
        let root = project.rootPath
        let runner = coord.extras.rewindRunner
        let external = launcher as? any ExternalTranscriptProvider
        Task.detached { [self] in
            // Its summary knows the folder, account and whether the harness can resume it.
            let found = TranscriptCatalog.find(loc, root: root, harnessID: harness, conversationID: conv)
                ?? external?.transcripts(roots: TranscriptCatalog.roots(root)).first(where: { $0.id == tid })
            guard let found else {
                queue.async { self.reply(c, rid, false, "That conversation is no longer there.") }; return
            }
            guard found.canResume else {
                queue.async { self.reply(c, rid, false, "This agent can't reopen past conversations from here. You can still read it.") }; return
            }
            var cwd = found.cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? root
            if !FileManager.default.fileExists(atPath: cwd) { cwd = root }
            var resumeID = conv
            var title = found.title
            var forkIt = fork
            if let rewind {
                guard let file = TranscriptCatalog.claudePath(loc.claude, conversationID: conv) else {
                    queue.async { self.reply(c, rid, false, "That conversation is no longer there.") }; return
                }
                if rewind.restoreFiles {
                    let configDir = file.place.path
                    let problem = runner?(conv, rewind.checkpoint, cwd, configDir)
                        ?? (runner == nil ? Self.runClaudeRewind(claudeID: conv, messageID: rewind.checkpoint, cwd: cwd, configDir: configDir) : nil)
                    if let problem { queue.async { self.reply(c, rid, false, problem) }; return }
                }
                let newID = UUID().uuidString.lowercased()
                do {
                    _ = try TranscriptCatalog.copyClaude(file.path, to: (file.path as NSString).deletingLastPathComponent,
                                                         newID: newID, cutBefore: rewind.checkpoint, oldID: conv)
                } catch {
                    queue.async { self.reply(c, rid, false, "Couldn't copy the conversation up to that prompt. The prompt may be gone.") }; return
                }
                resumeID = newID
                forkIt = false   // the copy is already its own conversation
                title = "Rewound: " + title
            } else if fork {
                title = "Fork: " + title
            }
            let startTitle = title, startCwd = cwd, startID = resumeID, startFork = forkIt
            let verdict = await governor.admitAgentStart()
            queue.async {
                self.startTranscriptSession(c, rid, project: project, summary: found, title: startTitle, cwd: startCwd,
                                            resumeID: startID, fork: startFork, verdict: verdict)
            }
        }
    }

    private func startTranscriptSession(_ c: Connection, _ rid: String, project: Project, summary: TranscriptSummary, title: String,
                                        cwd: String, resumeID: String, fork: Bool, verdict: AdmissionVerdict) {
        let req = NewSessionRequest(projectID: project.id, harnessID: summary.harnessID, accountID: summary.accountID,
                                    title: String(title.prefix(80)), initialPrompt: nil,
                                    chatMode: ChatModePolicy.modeForTranscript(harness: summary.harnessID))
        // Runs where the conversation ran, so it skips worktree preparation.
        status.pendingLaunchOptions = LaunchOptions(resumeSessionID: resumeID, forkSession: fork, cwd: cwd)
        finishNewSession(req, project, verdict, prepared: NewSessionPrep()) { result in
            self.queue.async {
                switch result {
                case .success(let id):
                    // A fork gets its own id from the harness. An ACP chat session's id is kept for resuming only:
                    // `noteConversationID` would point the file-based reader at a session `DriverTurnSource` feeds.
                    if !fork {
                        if self.chat.sessions[id]?.kind == .acp { self.noteDriverSessionID(resumeID, for: id) }
                        else { self.noteConversationID(resumeID, for: id) }
                    }
                    self.reply(c, rid, true, payload: #"{"sessionID":"\#(id)"}"#)
                case .failure(let e): self.reply(c, rid, false, e.message)
                }
            }
        }
        status.pendingLaunchOptions = nil
    }

    /// `claude --resume <id> --rewind-files <message id>`: restores files to how they were at that prompt
    /// and exits. Nil on success, else a short reason.
    static func runClaudeRewind(claudeID: String, messageID: String, cwd: String, configDir: String?) -> String? {
        guard TranscriptCatalog.safeID(claudeID), TranscriptCatalog.safeID(messageID) else { return "bad id" }
        let path = LoginEnvironment.cachedPATH
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") { env[key] = nil }
        env["PATH"] = path
        if let configDir, !configDir.isEmpty { env["CLAUDE_CONFIG_DIR"] = TranscriptCatalog.expand(configDir) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: PTY.resolveExecutable("claude", path: path))
        p.arguments = ["--resume", claudeID, "--rewind-files", messageID]
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return "Couldn't start claude to restore the files: \(error.localizedDescription)" }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        if p.terminationStatus == 0 { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Claude couldn't restore the files at that point." : String(text.suffix(240))
    }
}
