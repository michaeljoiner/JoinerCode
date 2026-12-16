import Foundation
import Darwin
import Synchronization
import JoinerProtocol

/// A conversation the Readable view can page, whatever stores it: a tailed transcript file
/// (`ReadableSource`) or Codex's thread history database (`CodexHistorySource`).
///
/// Confined to `queue`: every member except `conversationID`, `queue` and `leaseActive` is used only
/// there. A session's main conversation gets a private serial queue, so reading and parsing a big
/// transcript never holds up the daemon queue; subagent sources use the daemon queue.
protocol ReadableTurnSource: AnyObject, Sendable {
    var conversationID: String { get }
    var queue: DispatchQueue { get }
    /// Any queue.
    var leaseActive: Bool { get }
    /// Called on `queue` once the lease ran out unrenewed; the source has stopped by then. Set before
    /// the source is first used.
    var onExpire: (@Sendable () -> Void)? { get set }
    /// The file or database is there (a new conversation may not have written anything yet).
    var exists: Bool { get }
    func renewLease()
    /// Live steps changed: push a page through the same throttle as file changes.
    func liveStepsChanged()
    /// Reads whatever is new.
    func refresh()
    func page(after: String?) -> ReadableTurnsPage
    /// Up to `limit` turns before turn `id`, oldest first, read back from the disk when needed.
    func earlier(before id: String, limit: Int) -> ReadableTurnsPage
    /// Work that fetches one image, safe to run off the daemon queue. Nil when the id isn't one of this source's.
    func imageLoader(_ id: String) -> (@Sendable () -> ReadableImageData?)?
    func stop()
    /// Steps a hook says have started but the conversation doesn't show yet (Claude `PreToolUse`).
    var liveSteps: ReadableLiveSteps { get set }
    /// Whether the conversation itself has written turn `id`.
    func holds(_ id: String) -> Bool
}

extension ReadableTurnSource {
    /// A page with the live steps the transcript hasn't caught up with appended.
    func pageWithLiveSteps(after: String?) -> ReadableTurnsPage {
        var p = page(after: after)
        guard p.available, !liveSteps.isEmpty else { return p }
        let written = p.turns.filter { $0.kind == .owner }.map(\.text)
        let extra = liveSteps.unwritten(known: { id in self.holds(id) }).filter { t in
            !(ReadableLiveSteps.isEcho(t) && written.contains { ReadableLiveSteps.sameMessage(t.text, $0) })
        }
        guard !extra.isEmpty else { return p }
        p.turns += extra
        return p
    }

    /// Stops it on its own queue (callers on the daemon queue drop it from the hub).
    func retire() { queue.async { self.stop() } }
}

/// A reader's lease on a source. `active` is safe from any queue; the one expiry timer is armed on
/// the source's queue at the lease's end, re-armed on renewal, cancelled on stop. Nothing ticks.
final class ReadableLease: @unchecked Sendable {
    private let until = Mutex(Date.distantPast)
    /// Source queue only.
    private var expiry: DispatchWorkItem?
    /// `ReadableSource.leaseSeconds`; shorter in tests. Set before the first renewal.
    var duration: TimeInterval = ReadableSource.leaseSeconds

    var active: Bool { until.withLock { $0 } > Date() }

    /// Source queue.
    func renew(on queue: DispatchQueue, expired: @escaping @Sendable () -> Void) {
        let d = duration
        until.withLock { $0 = Date().addingTimeInterval(d) }
        expiry?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.active else { return }
            self.expiry = nil
            expired()
        }
        expiry = w
        queue.asyncAfter(deadline: .now() + d + 0.05, execute: w)
    }

    /// Source queue.
    func cancel() { expiry?.cancel(); expiry = nil }
}

/// Tails one transcript file (Claude Code's JSONL, Codex's rollout, Pi's session) for the Readable view.
/// Confined to `queue` (see `ReadableTurnSource`). Watches with a vnode DispatchSource (no polling) and
/// only while a client has asked recently; when the lease runs out it stops and `onExpire` lets the
/// owner drop it, parsed turns and all.
final class ReadableSource: ReadableTurnSource, @unchecked Sendable {
    static let leaseSeconds: TimeInterval = 600
    static let minEmitInterval: TimeInterval = 0.3
    /// How much of the transcript's end is read first. Screenshots make lines megabytes long, so
    /// this is generous.
    static let initialWindow: UInt64 = 16 << 20
    /// How much is read per step when paging back past the window.
    static let earlierChunk: UInt64 = 8 << 20
    /// Older turns kept after paging back, at most.
    static let maxHistory = 4000

    let sessionID: SessionID
    let conversationID: String
    let path: String
    let queue: DispatchQueue
    private let onChange: (SessionID) -> Void
    var onExpire: (@Sendable () -> Void)?
    let lease = ReadableLease()

    private(set) var parser: any ReadableTranscriptParser
    private var offset: UInt64 = 0
    private var partial = Data()
    /// Where the next complete line starts in the file (the start of `partial`).
    private var lineStart: UInt64 = 0
    private var started = false
    /// The file read so far (device and inode): another file at the same path starts over.
    private var fileID: (dev: dev_t, ino: ino_t)?
    private var source: DispatchSourceFileSystemObject?
    private var emitWork: DispatchWorkItem?
    /// Push a page on the next emit even if the transcript didn't change (hook steps did).
    private var forceEmit = false
    private var lastEmit = Date.distantPast
    private var lastRevision = 0
    private var reopenAttempts = 0
    /// Where the tail started reading (the first whole line in the initial window).
    private var windowStart: UInt64 = 0
    /// Turns older than the parser's, read back on request, oldest first, and where their bytes start.
    private var history: [ReadableTurn] = []
    private var historyStart: UInt64 = 0
    /// The parser's oldest offset when `history` was read; a later trim past it leaves a gap.
    private var historyBoundary: UInt64 = 0
    var liveSteps = ReadableLiveSteps()
    /// `initialWindow` and `earlierChunk`, smaller in tests.
    var windowSize = ReadableSource.initialWindow
    var chunkSize = ReadableSource.earlierChunk
    /// False for a past conversation read from the transcript browser: it is read on request and
    /// never watched. Set before the first renewal.
    var watches = true

    init(sessionID: SessionID, conversationID: String, path: String, queue: DispatchQueue,
         parser: any ReadableTranscriptParser = ClaudeTurnParser(), onChange: @escaping (SessionID) -> Void) {
        self.sessionID = sessionID; self.conversationID = conversationID; self.path = path
        self.queue = queue; self.parser = parser; self.onChange = onChange
    }

    var leaseActive: Bool { lease.active }
    var fileExists: Bool { FileManager.default.fileExists(atPath: path) }
    var exists: Bool { fileExists }

    func renewLease() {
        lease.renew(on: queue) { [weak self] in self?.leaseExpired() }
        if watches, source == nil { reopenAttempts = 0; attach() }
    }

    private func leaseExpired() {
        stop()
        onExpire?()
    }

    func liveStepsChanged() {
        forceEmit = true
        fileChanged()
    }

    /// Reads whatever was appended since the last call.
    func refresh() {
        guard let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        var st = stat()
        let id = fstat(h.fileDescriptor, &st) == 0 ? (dev: st.st_dev, ino: st.st_ino) : nil
        let replaced = started && id != nil && fileID != nil && (id?.dev != fileID?.dev || id?.ino != fileID?.ino)
        if id != nil { fileID = id }
        let size = (try? h.seekToEnd()) ?? 0
        if !started || size < offset || replaced {
            if started { parser.reset(); lastRevision = 0 }
            started = true
            partial = Data()
            history = []
            offset = size > windowSize ? size - windowSize : 0
            if offset > 0 { skipPartialFirstLine(h) }
            lineStart = offset
            windowStart = offset
        }
        guard size > offset else { return }
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), !data.isEmpty else { return }
        offset += UInt64(data.count)
        consume(data)
    }

    private func skipPartialFirstLine(_ h: FileHandle) {
        try? h.seek(toOffset: offset)
        guard let chunk = try? h.read(upToCount: 1 << 20), let nl = chunk.firstIndex(of: 0x0A) else { return }
        offset += UInt64(chunk.distance(from: chunk.startIndex, to: nl) + 1)
    }

    /// Splits complete lines; keeps a partial last line for the next read.
    func consume(_ data: Data) {
        var buf = data
        if !partial.isEmpty { buf = partial; buf.append(data) }
        var start = buf.startIndex
        while let nl = buf[start...].firstIndex(of: 0x0A) {
            let line = Data(buf[start..<nl])
            parser.feed(line: line, offset: lineStart)
            lineStart += UInt64(line.count + 1)
            start = buf.index(after: nl)
        }
        partial = Data(buf[start...])
    }

    /// The bytes of one transcript line, for an image id. Nil when the file changed under it.
    func line(at offset: UInt64, length: Int) -> Data? { Self.line(path, at: offset, length: length) }

    /// The bytes of one line of the file at `path`. Nil when the file changed under the id.
    static func line(_ path: String, at offset: UInt64, length: Int) -> Data? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: offset)) != nil, let data = try? h.read(upToCount: length), data.count == length,
              data.first == UInt8(ascii: "{") else { return nil }
        return data
    }

    func stop() {
        source?.cancel(); source = nil
        emitWork?.cancel(); emitWork = nil
        lease.cancel()
    }

    // MARK: Paging

    func page(after: String?) -> ReadableTurnsPage {
        var from = after
        // Readers before `cursor` was used ask from the newest turn they show, which can be a step a
        // hook announced or streaming text the log doesn't hold. Unknown, that meant the last 200 turns
        // on every change; the log's newest turn is where such a reader really is.
        if let a = after, !parser.log.contains(a),
           a.hasPrefix(ChatStreamParser.idPrefix) || liveSteps.steps.contains(where: { $0.turn.id == a }) {
            from = parser.log.turns.last?.id
        }
        var p = parser.page(after: from)
        // A first page, or a fresh window for a cursor no longer held: older turns may be on disk.
        if p.hasEarlier == false, !p.turns.isEmpty { p.hasEarlier = frontier > 0 }
        return p
    }

    func holds(_ id: String) -> Bool { parser.log.contains(id) }

    /// The lowest file offset from which every turn is held.
    private var frontier: UInt64 {
        if !history.isEmpty {
            // A trim after paging back dropped turns between the history and the parser's.
            if parser.log.trimmed, let o = parser.log.oldestOffset, o > historyBoundary { history = []; return o }
            return historyStart
        }
        return parser.log.trimmed ? (parser.log.oldestOffset ?? windowStart) : windowStart
    }

    func earlier(before id: String, limit: Int) -> ReadableTurnsPage {
        let start = frontier
        // Within what is held: the parser's turns, then the history read back before them.
        if let slice = parser.log.turns(before: id, limit: limit), !slice.isEmpty {
            let more = slice.startIndex > 0 || !history.isEmpty || start > 0
            return ReadableTurnsPage(available: true, turns: Array(slice), cursor: parser.log.turns.last?.id, hasEarlier: more)
        }
        var end = history.firstIndex { $0.id == id } ?? (parser.log.contains(id) ? history.count : nil)
        if let e = end, e > 0 {
            let from = max(0, e - limit)
            return ReadableTurnsPage(available: true, turns: Array(history[from..<e]), cursor: parser.log.turns.last?.id,
                                     hasEarlier: from > 0 || start > 0)
        }
        // At the oldest turn held (or one we no longer have): read further back in the file.
        guard start > 0 else { return ReadableTurnsPage(available: true, cursor: parser.log.turns.last?.id, hasEarlier: false) }
        let older = readBack(from: start, want: limit)
        if history.isEmpty { historyBoundary = parser.log.oldestOffset ?? start }
        let known = Set(history.map(\.id))
        history = older.turns.filter { !known.contains($0.id) && !parser.log.contains($0.id) } + history
        historyStart = older.start
        if history.count > Self.maxHistory {
            // Keep the oldest end (where the reader is); the rest is read again if asked.
            history = Array(history.prefix(Self.maxHistory))
        }
        end = history.firstIndex { $0.id == id } ?? history.count
        let e = end ?? history.count
        let from = max(0, e - limit)
        return ReadableTurnsPage(available: true, turns: Array(history[from..<e]), cursor: parser.log.turns.last?.id,
                                 hasEarlier: from > 0 || older.start > 0)
    }

    /// How far past a chunk's end `readBack` reads to find the results of the chunk's last tool calls.
    static let resultLookahead: UInt64 = 4 << 20

    /// Parses the file backwards from `end` a chunk at a time until `want` turns turn up or the
    /// file starts. A tool call near a chunk's end gets its result from the lines after the chunk
    /// (up to `resultLookahead`), which add no turns of their own.
    private func readBack(from end: UInt64, want: Int) -> (turns: [ReadableTurn], start: UInt64) {
        guard let h = FileHandle(forReadingAtPath: path) else { return ([], end) }
        defer { try? h.close() }
        var stop = end
        var turns: [ReadableTurn] = []
        var steps = 0
        while stop > 0, turns.count < want, steps < 8 {
            steps += 1
            var begin = stop > chunkSize ? stop - chunkSize : 0
            guard (try? h.seek(toOffset: begin)) != nil, let data = try? h.read(upToCount: Int(stop - begin)) else { break }
            var body = data[...]
            if begin > 0 {
                // Start at the first whole line.
                guard let nl = body.firstIndex(of: 0x0A) else { stop = begin; continue }
                begin += UInt64(body.distance(from: body.startIndex, to: nl) + 1)
                body = body[body.index(after: nl)...]
            }
            var p = parser.fresh()
            var at = begin
            var s = body.startIndex
            while s < body.endIndex {
                let nl = body[s...].firstIndex(of: 0x0A) ?? body.endIndex
                let line = Data(body[s..<nl])
                p.feed(line: line, offset: at)
                at += UInt64(line.count + 1)
                s = nl < body.endIndex ? body.index(after: nl) : body.endIndex
            }
            turns = Self.resolvingPendingTools(&p, from: stop, in: h, limit: Self.resultLookahead) + turns
            // A chunk with more turns than a log keeps lost its oldest; start the next one there.
            stop = p.log.trimmed ? (p.log.oldestOffset ?? begin) : begin
        }
        return (turns, stop)
    }

    /// The chunk's turns, with tool calls still waiting on a result filled from the lines that follow
    /// `end` (the chunk's end, a line start). Those lines only complete what the chunk started: any
    /// turn they would add belongs to a later chunk and is left out.
    static func resolvingPendingTools<P: ReadableTranscriptParser>(_ p: inout P, from end: UInt64, in h: FileHandle,
                                                                   limit: UInt64) -> [ReadableTurn] {
        let chunk = p.turns
        guard !p.log.pendingTools.isEmpty, (try? h.seek(toOffset: end)) != nil else { return chunk }
        var at = end, read: UInt64 = 0
        var partial = Data()
        while !p.log.pendingTools.isEmpty, read < limit,
              let data = try? h.read(upToCount: 256 << 10), !data.isEmpty {
            read += UInt64(data.count)
            partial.append(data)
            var s = partial.startIndex
            while let nl = partial[s...].firstIndex(of: 0x0A) {
                let line = Data(partial[s..<nl])
                p.feed(line: line, offset: at)
                at += UInt64(line.count + 1)
                s = partial.index(after: nl)
                if p.log.pendingTools.isEmpty { break }
            }
            partial = Data(partial[s...])
        }
        // Only tool turns take what was read; agent text that followed would merge into the chunk's last message.
        return chunk.map { $0.kind == .tool ? (p.log.turn($0.id) ?? $0) : $0 }
    }

    func imageLoader(_ id: String) -> (@Sendable () -> ReadableImageData?)? {
        guard let loc = ReadableImageID.location(id), let line = line(at: loc.offset, length: loc.length) else { return nil }
        // Metatypes of the parser protocol aren't Sendable; name the format instead.
        let format = parser is CodexTurnParser ? 1 : parser is PiTurnParser ? 2 : 0
        return {
            switch format {
            case 1: CodexTurnParser.image(in: line, index: loc.index)
            case 2: PiTurnParser.image(in: line, index: loc.index)
            default: ClaudeTurnParser.image(in: line, index: loc.index)
            }
        }
    }

    // MARK: Watching

    private func attach() {
        guard source == nil else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { scheduleReopen(); return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                          eventMask: [.write, .extend, .rename, .delete], queue: queue)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            let ev = s.data
            if ev.contains(.rename) || ev.contains(.delete) {
                self.source?.cancel(); self.source = nil
                self.reopenAttempts = 0
                self.scheduleReopen()
            }
            self.fileChanged()
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
        reopenAttempts = 0
        // The file may have grown between the last read and the watch.
        fileChanged()
    }

    /// The file is gone or not created yet (a new conversation writes its file on the first message).
    private func scheduleReopen() {
        guard leaseActive, reopenAttempts < 8 else { return }
        reopenAttempts += 1
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.source == nil, self.leaseActive else { return }
            self.attach()
        }
    }

    private func fileChanged() {
        guard emitWork == nil else { return }
        let wait = max(0, lastEmit.addingTimeInterval(Self.minEmitInterval).timeIntervalSinceNow)
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.emitWork = nil
            guard self.leaseActive else { self.stop(); return }
            self.lastEmit = Date()
            self.refresh()
            if self.parser.revision != self.lastRevision || self.forceEmit {
                self.lastRevision = self.parser.revision
                self.forceEmit = false
                self.onChange(self.sessionID)
            }
        }
        emitWork = w
        queue.asyncAfter(deadline: .now() + wait, execute: w)
    }
}

/// Per-daemon registry of readable sources. Queue-confined.
final class ReadableHub {
    var sources: [SessionID: any ReadableTurnSource] = [:]
    /// When a source's transcript was last looked for while its file didn't exist yet (finding it can
    /// list every project folder, so a reader polling a new conversation doesn't do it every time).
    var resolvedAt: [SessionID: Date] = [:]
    /// Subagent transcripts being watched, keyed "sessionID/subagentID".
    var subagentSources: [String: ReadableSource] = [:]
    /// Past conversations the transcript browser reads, keyed by file path, so paging back keeps what
    /// was read (`TranscriptBrowser.swift`). Unwatched, dropped after `browserLeaseSeconds` unused.
    var browserSources: [String: ReadableSource] = [:]
    static let browserLimit = 3
    static let browserLeaseSeconds: TimeInterval = 180
    /// Claude's config dir for sessions without an account dir: the `CLAUDE_CONFIG_DIR` joinerd
    /// inherited (its sessions inherit it too), else nil for `~/.claude`. Tests override it.
    var defaultConfigDir: String?
    /// Overrides the default `~/.codex` (tests).
    var defaultCodexHome: String?
    /// Sessions whose turns come from the harness's server, and until when a reader is looking.
    var serverLeases: [SessionID: Date] = [:]
    /// Server-backed sessions with a `.turnsChanged` already scheduled.
    var serverEmitPending: Set<SessionID> = []
    /// Files watched for server-backed conversations that live in a file the harness writes (agy).
    var watches: [SessionID: ReadableFileWatch] = [:]
    /// OpenCode's turns come from a cache the event stream keeps current, so a refetch is cheap and
    /// text can stream at about eight updates a second.
    static let serverEmitInterval: TimeInterval = 0.12
    /// agy writes its database per step; each refetch reads it.
    static let watchEmitInterval: TimeInterval = 0.4

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        defaultConfigDir = Self.claudeConfigDir(environment: environment)
    }

    /// `CLAUDE_CONFIG_DIR` when set and not empty.
    static func claudeConfigDir(environment: [String: String]) -> String? {
        environment["CLAUDE_CONFIG_DIR"].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
    }
}

/// Where a harness's readable turns come from.
enum ReadableHarness: Equatable {
    /// Transcript JSONL under the account's config dir.
    case claude
    /// Rollout JSONL under `CODEX_HOME`.
    case codex
    /// The TUI's HTTP server, through the launcher.
    case opencode
    /// agy's conversation database, through the launcher (`AgyTranscript`), watched for writes.
    case agy
    /// Pi's session JSONL (`--session <sessionDir>/pi-session.jsonl`); the conversation id is the path.
    case pi
    case unsupported

    init(_ harnessID: HarnessID) {
        if harnessID == "claude" { self = .claude }
        else if harnessID == "codex" || harnessID.hasPrefix("codex-") { self = .codex }
        else if harnessID.hasPrefix("opencode") { self = .opencode }
        else if harnessID == "pi" { self = .pi }
        else if harnessID == "agy" { self = .agy }
        else { self = .unsupported }
    }
}

extension Daemon {
    /// `<configDir>/projects/<cwd with every non-alphanumeric character replaced by "-">/<id>.jsonl`
    static func claudeTranscriptPath(configDir: String?, cwd: String, conversationID: String,
                                     defaultConfigDir: String? = nil) -> String? {
        let base = NSString(string: configDir ?? defaultConfigDir ?? "~/.claude").expandingTildeInPath
        let projects = base + "/projects"
        func folder(_ p: String) -> String {
            String(p.unicodeScalars.map { c in
                (c.isASCII && (CharacterSet.alphanumerics.contains(c))) ? Character(c) : "-"
            })
        }
        let safeID = conversationID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !safeID.isEmpty, safeID == conversationID else { return nil }
        let real = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        let candidates = [folder(cwd), folder(real)]
        for c in candidates {
            let p = "\(projects)/\(c)/\(safeID).jsonl"
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        // Not there (yet, or a worktree/other cwd): look through the project folders.
        if let dirs = try? FileManager.default.contentsOfDirectory(atPath: projects) {
            for d in dirs {
                let p = "\(projects)/\(d)/\(safeID).jsonl"
                if FileManager.default.fileExists(atPath: p) { return p }
            }
        }
        return "\(projects)/\(candidates[0])/\(safeID).jsonl"
    }

    func handleReadableTurns(_ c: Connection, _ rid: String, _ sid: SessionID, after raw: String?) {
        // A delta reader's `after` carries its revision; `ReadableDeltas` shapes its pages.
        let request = ReadableRequest(raw)
        let after = request.after
        func respond(_ page: ReadableTurnsPage) {
            let json = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
            reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json)
        }
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        // A conversation only the daemon holds (ACP chat sessions).
        if let driverSource = readable.sources[sid] as? DriverTurnSource {
            readableFromDriverSource(c, rid, driverSource, request: request, sid: sid)
            return
        }
        let harness = ReadableHarness(s.harnessID)
        guard harness != .unsupported else {
            readable.sources.removeValue(forKey: sid)?.retire()
            respond(.unavailable("Readable view isn't available for this agent yet.")); return
        }
        if harness == .pi, status.conversationIDs[sid] == nil { refreshConversationID(s) }
        // agy names the conversation in its log, and a new one (/clear) replaces it.
        if harness == .agy, (after == nil && request.outputOf == nil) || status.conversationIDs[sid] == nil { refreshConversationID(s) }
        guard let cid = status.conversationIDs[sid] else {
            respond(.unavailable("This conversation hasn't started yet.")); return
        }
        if harness == .opencode || harness == .agy { readableFromServer(c, rid, s, conversationID: cid, request: request); return }
        guard let src = readableSource(for: s, harness: harness, conversationID: cid) else {
            respond(.unavailable("Can't find this conversation's transcript.")); return
        }
        // Reading, parsing and encoding happen on the source's own queue; only the reply comes back here.
        let daemonQueue = queue
        src.queue.async { [self] in
            src.renewLease()
            let page: ReadableTurnsPage
            if let id = request.outputOf {
                page = ReadableDeltas.output(id, sid: sid, conversationID: cid) {
                    src.pageWithLiveSteps(after: id).turns.last { $0.id == id }
                }
            } else if !src.exists {
                // Waits for the file to appear.
                page = ReadableDeltas.shape(ReadableTurnsPage(available: true, hasEarlier: false), request, sid: sid,
                                            conversationID: cid, forward: true)
            } else {
                src.refresh()
                if ReadableCursor.beforeID(after) != nil || ConversationJump.parse(after) != nil {
                    // A page back, or every turn back to a search hit (`ConversationJump`).
                    page = ReadableDeltas.shape(src.anyPage(after: after), request,
                                                sid: sid, conversationID: cid, forward: false)
                } else {
                    src.liveSteps.prune(known: { src.holds($0) })
                    page = ReadableDeltas.shape(src.pageWithLiveSteps(after: after), request, sid: sid, conversationID: cid,
                                                forward: true)
                }
            }
            let json = (try? JoinerWire.encoder.encode(page)).map { String(decoding: $0, as: UTF8.self) }
            daemonQueue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
        }
    }

    /// The session's source, made (or remade, when the conversation or file moved) on demand. The path
    /// or database is looked up once and kept while the conversation id is the same and it exists.
    func readableSource(for s: Session, harness: ReadableHarness, conversationID cid: String) -> (any ReadableTurnSource)? {
        let sid = s.id
        if let existing = readable.sources[sid], existing.conversationID == cid {
            if let codex = existing as? CodexHistorySource, FileManager.default.fileExists(atPath: codex.dbPath) {
                let socket = (launcher as? ReadableServing)?.readableCodexAppServer(session: s)
                codex.queue.async { codex.appServerSocket = socket }
                return codex
            }
            if let file = existing as? ReadableSource {
                if file.fileExists { return file }
                if let at = readable.resolvedAt[sid], Date().timeIntervalSince(at) < 5 { return file }
            }
        }
        readable.resolvedAt[sid] = Date()
        let configDir = s.accountID.flatMap { accounts[$0]?.configDir }
        let onChange: (SessionID) -> Void = { [weak self] id in
            guard let self else { return }
            self.queue.async {
                self.broadcast(.turnsChanged(sessionID: id))
                // A reader on pushes ignores `.turnsChanged`: the file is where a chat session's own
                // messages land (Claude writes the owner's turn there), so they need a push too.
                if self.chat.sessions[id] != nil { self.chatPushSoon(id) }
            }
        }
        if harness == .codex {
            let home = configDir ?? readable.defaultCodexHome
            // Codex 0.15x keeps history in SQLite; rollout files are the older format and the fallback.
            let rollout = Self.codexRolloutPath(home: home, conversationID: cid)
            let db = CodexHistory.databasePath(home: home)
            if let db, rollout == nil || CodexHistory.hasThread(db: db, threadID: cid) {
                // The session's own app-server, when it has one: live items on top of the rows.
                let socket = (launcher as? ReadableServing)?.readableCodexAppServer(session: s)
                if let existing = readable.sources[sid] as? CodexHistorySource, existing.conversationID == cid, existing.dbPath == db {
                    existing.queue.async { existing.appServerSocket = socket }
                    return existing
                }
                readable.sources.removeValue(forKey: sid)?.retire()
                let new = CodexHistorySource(sessionID: sid, threadID: cid, dbPath: db, queue: readableQueue(sid), onChange: onChange)
                new.appServerSocket = socket   // not shared with its queue yet
                return adopt(new, sid)
            }
            guard let rollout else { return nil }
            return fileSource(sid, cid, rollout, CodexTurnParser(), onChange)
        }
        let found: String? = switch harness {
        case .pi: Self.piSessionPathAllowed(cid, sessionID: sid, sessionDirectory: launcherSessionDirectory(sid)) ? cid : nil
        default: Self.claudeTranscriptPath(configDir: configDir, cwd: s.cwd, conversationID: cid,
                                           defaultConfigDir: readable.defaultConfigDir)
        }
        guard let path = found else { return nil }
        let parser: any ReadableTranscriptParser = harness == .pi ? PiTurnParser() : ClaudeTurnParser()
        return fileSource(sid, cid, path, parser, onChange)
    }

    private func fileSource(_ sid: SessionID, _ cid: String, _ path: String, _ parser: any ReadableTranscriptParser,
                            _ onChange: @escaping (SessionID) -> Void) -> ReadableSource {
        if let existing = readable.sources[sid] as? ReadableSource, existing.conversationID == cid,
           existing.path == path || existing.fileExists {
            return existing
        }
        readable.sources.removeValue(forKey: sid)?.retire()
        return adopt(ReadableSource(sessionID: sid, conversationID: cid, path: path, queue: readableQueue(sid),
                                    parser: parser, onChange: onChange), sid)
    }

    /// A private serial queue for one session's main-conversation source.
    private func readableQueue(_ sid: SessionID) -> DispatchQueue {
        DispatchQueue(label: "joinerd.readable.\(sid)", qos: .userInitiated)
    }

    /// Puts a new source in the hub and has it leave once its lease runs out (the next request makes it again).
    private func adopt<S: ReadableTurnSource>(_ src: S, _ sid: SessionID) -> S {
        src.onExpire = { [weak self, weak src] in
            guard let self, let src else { return }
            self.queue.async {
                guard let current = self.readable.sources[sid], current === src else { return }
                self.readable.sources[sid] = nil
                self.readable.resolvedAt[sid] = nil
                ChatStreams.states.withLock { $0[sid] = nil }
                ReadableDeltas.drop(sid)
            }
        }
        readable.sources[sid] = src
        return src
    }

    /// Where the launcher keeps a session's files (`HarnessPaths.sessionDir`): `<support root>/sessions/<id>`,
    /// the support root being the folder of the state file (joinerd uses the same folder for both).
    func launcherSessionDirectory(_ sid: SessionID) -> String {
        config.stateURL.deletingLastPathComponent().appending(path: "sessions").appending(path: sid).path
    }

    /// A Pi conversation id is a path. The daemon only tails the file Pi is launched with,
    /// `<sessionDir>/pi-session.jsonl` (`HarnessManifest`), with symlinks resolved on both sides, so
    /// a path of that shape elsewhere, or a link in the folder pointing out of it, is refused.
    static func piSessionPathAllowed(_ path: String, sessionID: SessionID, sessionDirectory dir: String) -> Bool {
        guard path.hasPrefix("/"), !sessionID.isEmpty, !sessionID.contains("/"), sessionID != "..", sessionID != "." else { return false }
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let root = URL(fileURLWithPath: dir).resolvingSymlinksInPath().standardizedFileURL.path
        guard (root as NSString).lastPathComponent == sessionID else { return false }
        return real == root + "/pi-session.jsonl"
    }

    /// Harnesses that serve their own conversation (OpenCode over HTTP and its event stream, agy from
    /// its database): the launcher gives the turns, paged here. OpenCode's stream calls
    /// `readableTurnsChanged`; agy's database is watched while a reader looks.
    private func readableFromServer(_ c: Connection, _ rid: String, _ s: Session, conversationID: String, request: ReadableRequest) {
        let after = request.after
        readable.serverLeases[s.id] = Date().addingTimeInterval(ReadableSource.leaseSeconds)
        let served = launcher as? any ReadableServing
        if let path = served?.readableWatchPath(session: s, conversationID: conversationID) { watchServed(s.id, path: path) }
        let launcher = launcher
        // Storage the launcher can page back through (agy), past the steps it serves.
        var earlier: (@Sendable (String, Int) -> ReadableTurnsPage?)?
        if let h = launcher as? any ReadableHistoryProvider {
            earlier = { id, limit in h.readableEarlier(session: s, conversationID: conversationID, before: id, limit: limit) }
        }
        let back = earlier
        Task { [self] in
            var page: ReadableTurnsPage?
            var all: ReadableServedTurns?
            if let served, let turns = try? await served.readableTurns(session: s, conversationID: conversationID) {
                all = turns
            } else if let turns = try? await launcher.subagentTurns(session: s, subagentID: conversationID) {
                // The server answers with the whole conversation; page it here.
                all = ReadableServedTurns(turns: turns)
            }
            if let all {
                if let id = request.outputOf {
                    page = ReadableDeltas.output(id, sid: s.id, conversationID: conversationID) { all.turns.last { $0.id == id } }
                } else {
                    page = ReadableDeltas.shape(all.anyPage(after: after, earlier: back), request, sid: s.id,
                                                conversationID: conversationID,
                                                forward: ReadableCursor.beforeID(after) == nil && ConversationJump.parse(after) == nil)
                }
            }
            let reply = page ?? .unavailable("The agent isn't answering right now. The terminal still works.")
            let json = (try? JoinerWire.encoder.encode(reply)).map { String(decoding: $0, as: UTF8.self) }
            queue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
        }
    }

    /// Keeps a vnode watch on the conversation's file while a reader looks; writes push `.turnsChanged`.
    private func watchServed(_ sid: SessionID, path: String) {
        if let w = readable.watches[sid], w.path == path { w.renewLease(); return }
        readable.watches.removeValue(forKey: sid)?.stop()
        let w = ReadableFileWatch(path: path, queue: queue) { [weak self] in
            self?.readableTurnsChanged(sid, interval: ReadableHub.watchEmitInterval)
        }
        readable.watches[sid] = w
        w.renewLease()
    }

    /// One image from a transcript the client has been reading. Decoding a multi-megabyte line is
    /// done off the daemon queue.
    func handleReadableImage(_ c: Connection, _ rid: String, _ sid: SessionID, subagentID: String?, imageID: String) {
        // The transcript browser's feeds are "transcript:<harness>:<conversation>" (no session).
        if subagentID == nil, sid.hasPrefix(Self.transcriptFeedPrefix) {
            handleTranscriptImage(c, rid, transcriptID: String(sid.dropFirst(Self.transcriptFeedPrefix.count)), imageID: imageID)
            return
        }
        let src: (any ReadableTurnSource)? = subagentID.map { readable.subagentSources[sid + "/" + $0] } ?? readable.sources[sid]
        guard let src else { reply(c, rid, false, "That image is no longer available."); return }
        let daemonQueue = queue
        src.queue.async { [self] in
            guard let load = src.imageLoader(imageID) else {
                daemonQueue.async { self.reply(c, rid, false, "That image is no longer available.") }; return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let image = load()
                let json = image.flatMap { try? JoinerWire.encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
                daemonQueue.async { self.reply(c, rid, json != nil, json == nil ? "That image is no longer available." : nil, payload: json) }
            }
        }
    }

    /// Called when the harness reports a new conversation id for a session.
    /// Clients refetch and get the new conversation. With no file source yet (the first id, or a harness
    /// that serves its own turns, like agy), a client that was told "hasn't started yet" learns it has.
    func readableConversationChanged(_ sid: SessionID) {
        guard let cid = status.conversationIDs[sid] else { return }
        if let old = readable.sources[sid] {
            guard old.leaseActive, cid != old.conversationID else { return }
            old.retire()
            readable.sources[sid] = nil
            readable.resolvedAt[sid] = nil
        }
        broadcast(.turnsChanged(sessionID: sid))
    }

    func readableSessionRemoved(_ sid: SessionID) {
        readable.sources.removeValue(forKey: sid)?.retire()
        readable.resolvedAt[sid] = nil
        readable.serverLeases[sid] = nil
        readable.watches.removeValue(forKey: sid)?.stop()
        ChatStreams.states.withLock { $0[sid] = nil }
        ReadableDeltas.drop(sid)
    }

    /// For harnesses that serve their own conversation (OpenCode): the launcher calls this when its
    /// event stream says a message changed. While a reader has asked in the last ten minutes,
    /// clients get `.turnsChanged`, at most about once per `serverEmitInterval` while text streams in.
    public func readableTurnsChanged(_ sid: SessionID) { readableTurnsChanged(sid, interval: ReadableHub.serverEmitInterval) }

    func readableTurnsChanged(_ sid: SessionID, interval: TimeInterval) {
        queue.async { [self] in
            guard let until = readable.serverLeases[sid] else { return }
            guard until > Date() else {
                readable.serverLeases[sid] = nil
                readable.watches.removeValue(forKey: sid)?.stop()
                ReadableDeltas.drop(sid)
                return
            }
            guard readable.serverEmitPending.insert(sid).inserted else { return }
            queue.asyncAfter(deadline: .now() + interval) { [self] in
                readable.serverEmitPending.remove(sid)
                broadcast(.turnsChanged(sessionID: sid))
            }
        }
    }
}
