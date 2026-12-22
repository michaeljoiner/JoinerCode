import Foundation
import Darwin
import JoinerProtocol
import JoinerCore

// The daemon's side of the terminal keeper (JoinerCore/Transport/TerminalKeeper.swift): handing over each new
// agent's terminal, and taking the running agents back after a restart, an update or a crash.
//
// What comes back: the process, its terminal, the saved output (from the transcript on disk), the input
// modes and a few status facts (`TerminalMemo`). What doesn't: hooks and tool calls that were waiting on
// the old daemon. `joiner hook` asks the new one again (RestartGap); a tool call in flight ends with an error.
// Chat-mode sessions run on pipes and are resumed as before, and so is anything that can't be taken back.

/// The connection to the keeper. Confined to the daemon queue.
final class TerminalVault {
    private let helper: String
    private let daemonSocket: String
    private let queue: DispatchQueue
    private let log: (String) -> Void
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var reaper: DispatchSourceProcess?
    private var launches: [Date] = []
    /// The keeper went away: everything has to be handed over again.
    var onLost: (() -> Void)?

    init(helper: String, daemonSocket: String, queue: DispatchQueue, log: @escaping (String) -> Void) {
        self.helper = helper; self.daemonSocket = daemonSocket; self.queue = queue; self.log = log
    }

    struct Held { var terminal: KeptTerminal; var master: Int32; var slave: Int32 }

    /// Everything the keeper has from the last daemon. Empty when there is no keeper.
    func takeAll() -> [Held] {
        guard connect(), let list = list(withDescriptors: true) else { return [] }
        return list.compactMap { t, fds in
            guard fds.count == 2 else { for f in fds { close(f) }; return nil }
            return Held(terminal: t, master: fds[0], slave: fds[1])
        }
    }

    /// The terminals the keeper confirms it holds.
    func confirmed() -> [KeptTerminal] { fd >= 0 ? (list(withDescriptors: false) ?? []).map(\.0) : [] }

    /// Hands over a terminal, starting the keeper when there is none. False: the agent will not outlive
    /// this daemon.
    func keep(_ t: KeptTerminal, master: Int32, slave: Int32) -> Bool {
        guard fd >= 0 || connect() || launch() else { return false }
        if KeeperWire.send(fd, KeeperMessage(.keep, terminal: t), fds: [master, slave]) { return true }
        disconnect()
        return false
    }

    func drop(_ t: KeptTerminal) {
        guard fd >= 0 else { return }
        _ = KeeperWire.send(fd, KeeperMessage(.drop, terminal: t))
    }

    func disconnect() {
        guard fd >= 0 else { return }
        if let source { source.cancel() } else { close(fd) }
        source = nil; fd = -1
    }

    // MARK: Private

    private func list(withDescriptors: Bool) -> [(KeptTerminal, [Int32])]? {
        var out: [(KeptTerminal, [Int32])] = []
        guard KeeperWire.send(fd, KeeperMessage(.list, fds: withDescriptors)),
              let head = KeeperWire.receive(fd), head.message.kind == .count else { disconnect(); return nil }
        for _ in 0..<(head.message.count ?? 0) {
            guard let (m, fds) = KeeperWire.receive(fd), let t = m.terminal else {
                log("terminal keeper: its list ended early")
                disconnect()
                return out
            }
            out.append((t, fds))
        }
        return out
    }

    private func connect() -> Bool {
        guard let s = try? UnixSocket.connect(path: KeeperWire.socketPath(daemonSocket: daemonSocket)) else { return false }
        var uid: uid_t = 0, gid: gid_t = 0
        KeeperWire.setTimeouts(s, seconds: 2)
        guard getpeereid(s, &uid, &gid) == 0, uid == geteuid(), KeeperWire.send(s, KeeperMessage(.hello)),
              KeeperWire.receive(s)?.message.kind == .hello else { close(s); return false }
        adopt(s)
        return true
    }

    /// Starts a keeper on one end of a socket pair, so it is connected from its first moment. In a session
    /// of its own: launchd ending the daemon's job, or a terminal closing, doesn't reach it.
    private func launch() -> Bool {
        let now = Date()
        launches.removeAll { now.timeIntervalSince($0) > 60 }
        guard launches.count < 3 else { return false }
        launches.append(now)
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return false }
        defer { close(pair[1]) }
        for f in pair { _ = fcntl(f, F_SETFD, FD_CLOEXEC) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for f in 0...2 as ClosedRange<Int32> { posix_spawn_file_actions_addopen(&actions, f, "/dev/null", O_RDWR, 0) }
        posix_spawn_file_actions_adddup2(&actions, pair[1], 3)
        posix_spawn_file_actions_addchdir(&actions, "/")
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | 0x0400))   // 0x0400: POSIX_SPAWN_SETSID
        var defaults = sigset_t(); sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var mask = sigset_t(); sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attr, &mask)
        let argv = [helper, "__keeper", daemonSocket].map { strdup($0) } + [nil]
        // A clean environment, but for the test's shorter orphan limit.
        let limit = ProcessInfo.processInfo.environment["JOINER_KEEPER_ORPHAN_LIMIT"].map { ["JOINER_KEEPER_ORPHAN_LIMIT=" + $0] } ?? []
        let envp = (["PATH=/usr/bin:/bin"] + limit).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, helper, &actions, &attr, argv, envp)
        guard rc == 0 else {
            close(pair[0])
            log("terminal keeper: couldn't start: \(String(cString: strerror(rc)))")
            return false
        }
        KeeperWire.setTimeouts(pair[0], seconds: 2)
        adopt(pair[0])
        let r = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        r.setEventHandler { var st: Int32 = 0; _ = waitpid(pid, &st, WNOHANG) }
        reaper = r
        r.resume()
        log("terminal keeper started (pid \(pid))")
        return true
    }

    private func adopt(_ s: Int32) {
        disconnect()
        fd = s
        // The keeper only speaks when asked, so between questions a readable socket means it is gone.
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in
            var b: UInt8 = 0
            guard let self, self.fd == s else { return }
            let n = recv(s, &b, 1, MSG_PEEK | MSG_DONTWAIT)
            guard n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) else { return }
            self.log("terminal keeper went away")
            self.disconnect()
            self.onLost?()
        }
        src.setCancelHandler { close(s) }
        source = src
        src.resume()
    }
}

/// What the saved output alone can't tell the next daemon about a running agent. Written when the input
/// modes change and when the daemon stops; mode 600, one small file per session.
struct TerminalMemo: Codable, Equatable {
    struct Message: Codable, Equatable { var text: String; var from: String?; var title: String?; var at: Date }
    var modes = TerminalModes()
    var sawOSC = false, hasWorked = false, ready = false, trustHandled = false
    var probeSeen = false, oscBlocked = false, promptHooks = false
    /// Messages queued for the agent and not handed over yet. `from` is nil for the owner, "" for JoinerCode.
    var queued: [Message] = []

    static func url(_ id: SessionID, directory: URL) -> URL {
        directory.appending(path: (TranscriptStore.fileName(id) as NSString).deletingPathExtension + ".json")
    }

    static func load(_ url: URL) -> TerminalMemo? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(TerminalMemo.self, from: $0) }
    }

    func write(_ url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let d = try? JSONEncoder().encode(self), (try? d.write(to: url, options: .atomic)) != nil else { return }
        chmod(url.path, 0o600)
    }
}

extension Daemon {
    private var memoDirectory: URL { config.stateURL.deletingLastPathComponent().appending(path: "terminals") }

    // MARK: Handing over

    func setUpVault() {
        guard vault == nil, let helper = config.terminalKeeperPath else { return }
        let v = TerminalVault(helper: helper, daemonSocket: config.socketURL.path, queue: queue) { [weak self] in self?.log($0) }
        v.onLost = { [weak self] in
            guard let self else { return }
            for l in self.live.values where !l.exited && l.kept != nil { self.keepTerminal(l) }
        }
        vault = v
        takenBack = Dictionary(v.takeAll().map { ($0.terminal.sessionID, $0) }) { a, _ in a }
    }

    /// Gives the keeper a copy of a new agent's terminal, when its harness can carry on under another daemon.
    func keepTerminal(_ l: LiveSession, session: Session? = nil) {
        guard let vault, let s = session ?? sessions[l.id], s.chatMode != true, launcher.survivesDaemonRestart(s),
              l.slave >= 0, let started = l.startedAt ?? ProcessStart.of(l.pid) else { l.kept = nil; return }
        l.startedAt = started
        let t = KeptTerminal(sessionID: l.id, pid: l.pid, startedAt: started)
        l.kept = vault.keep(t, master: l.master, slave: l.slave) ? t : nil
        if l.kept == nil { log("session \(l.id): its terminal isn't kept, so it will be resumed after a daemon restart") }
    }

    /// The agent is gone: the keeper lets go too, or whatever it left running would keep a terminal.
    func releaseKept(_ l: LiveSession) {
        try? FileManager.default.removeItem(at: TerminalMemo.url(l.id, directory: memoDirectory))
        guard let t = l.kept else { return }
        l.kept = nil
        vault?.drop(t)
    }

    /// Input modes are set once, when a program starts, and scroll out of the saved output long before a
    /// restart. A change is written down soon after, so a crash doesn't lose it.
    func memoOnOutput(_ l: LiveSession) {
        guard l.kept != nil, !l.memoScheduled else { return }
        var modes = l.screen.state.modes
        modes.cursorHidden = false   // flips with every frame
        guard modes != l.memoModes else { return }
        l.memoModes = modes; l.memoScheduled = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak l] in
            guard let self, let l else { return }
            l.memoScheduled = false
            if !l.exited, l.kept != nil, self.live[l.id] === l { self.writeMemo(l) }
        }
    }

    private func writeMemo(_ l: LiveSession) {
        var m = TerminalMemo()
        m.modes = l.screen.state.modes
        if let st = status.sessions[l.id] {
            m.sawOSC = st.sawOSC; m.hasWorked = st.hasWorked; m.ready = st.ready; m.trustHandled = st.trustHandled
            m.probeSeen = st.probeSeen; m.oscBlocked = st.oscBlocked; m.promptHooks = st.promptHooks
            m.queued = st.delivery.items.map { i in
                switch i.source {
                case .user: .init(text: i.text, at: i.at)
                case .system: .init(text: i.text, from: "", at: i.at)
                case .peer(let id, let title): .init(text: i.text, from: id, title: title, at: i.at)
                }
            }
        }
        m.write(TerminalMemo.url(l.id, directory: memoDirectory))
    }

    /// The daemon is stopping: writes down what the next one needs and returns the agents it leaves
    /// running, which are the ones the keeper says it has.
    func leaveRunning() -> Set<SessionID> {
        guard let vault else { return [] }
        let held = vault.confirmed()
        var out: Set<SessionID> = []
        for l in live.values where !l.exited && !l.stopRequested {
            guard let t = l.kept, held.contains(t) else { continue }
            writeMemo(l)
            out.insert(l.id)
        }
        return out
    }

    // MARK: Taking back

    /// Takes over the agent the last daemon left running for `s`. Nil when there is none, or it isn't the same
    /// process any more; the session is then resumed as after any cut-off.
    func adoptRunning(_ s: Session) -> LiveSession? {
        guard let h = takenBack[s.id], s.chatMode != true, launcher.survivesDaemonRestart(s) else { return nil }
        guard s.pid == h.terminal.pid, ProcessStart.of(h.terminal.pid) == h.terminal.startedAt,
              let size = PTY.windowSize(h.master) else {
            log("session \(s.id): the agent left running (pid \(h.terminal.pid)) is gone")
            return nil
        }
        takenBack[s.id] = nil
        let l = LiveSession(id: s.id, pid: h.terminal.pid, master: h.master, writer: FDWriter(fd: h.master, queue: queue, maxPending: Self.inputBacklogCap))
        l.slave = h.slave
        l.startedAt = h.terminal.startedAt
        l.kept = h.terminal
        l.sawOutput = true
        UnixSocket.setNonBlocking(h.master)

        let memoURL = TerminalMemo.url(s.id, directory: memoDirectory)
        let memo = TerminalMemo.load(memoURL)
        let saved = transcripts.rawTail(s.id, limit: RingBuffer.defaultCapacity)?.data ?? Data()
        l.ring.append(saved)
        l.screen = ScreenTracker(capacity: RingBuffer.defaultCapacity, saved: saved, modes: memo?.modes)
        l.memoModes = memo?.modes
        l.model = ScreenModelConfig.make(cols: size.cols, rows: size.rows)
        if let m = l.model {
            if l.screen.state.modes.alt { m.feed(Data("\u{1b}[?1049h".utf8)) }
            m.feed(Data(saved.suffix(256 << 10)))
            m.feed(l.screen.state.modes.restoreSequence)
        }
        var st = SessionStatusState()
        st.hasWorked = memo?.hasWorked ?? (s.state != .starting && s.state != .ready)
        st.ready = memo?.ready ?? (s.state == .ready)
        st.sawOSC = memo?.sawOSC ?? false; st.probeSeen = memo?.probeSeen ?? false
        st.trustHandled = memo?.trustHandled ?? false; st.oscBlocked = memo?.oscBlocked ?? false
        st.promptHooks = memo?.promptHooks ?? false
        st.delivery.restore((memo?.queued ?? []).map { q in
            let from: DeliverySource = switch q.from { case nil: .user; case "": .system; case let id?: .peer(id, title: q.title ?? "") }
            return .init(text: q.text, source: from, at: q.at)
        })
        status.sessions[s.id] = st
        // Its held prompt isn't lost: the hook asks this daemon again, and the dialog is still on its screen.
        permissions.lost[s.id] = nil
        if s.restartPending == true { status.restartWhenIdle.insert(s.id) }
        live[s.id] = l
        startIO(l)
        return l
    }

    /// After the state is loaded: tells the harness helpers, redraws the screens, and ends what no session claims.
    func finishAdoption(_ adopted: [LiveSession]) {
        for h in takenBack.values {
            // Left alone it would run beside its own resumed conversation.
            if ProcessStart.of(h.terminal.pid) == h.terminal.startedAt {
                log("ending pid \(h.terminal.pid) of session \(h.terminal.sessionID): no session can take it back")
                kill(-h.terminal.pid, SIGTERM); kill(h.terminal.pid, SIGTERM)
            }
            vault?.drop(h.terminal)
            close(h.master); close(h.slave)
        }
        takenBack = [:]
        guard !adopted.isEmpty else { return }
        log("took back \(adopted.count) running agent(s) from the last daemon")
        _ = httpHookEndpoint   // agents launched with HTTP hooks post to the address they were given
        for l in adopted {
            guard let s = sessions[l.id] else { continue }
            launcher.sessionAdopted(s)
            hookQueueChanged(l.id)
            requestRepaint(l)
            checkQuietAfterAdoption(l)
        }
        updateAgents()
        markDirty()
    }

    /// A turn that ended while no daemon listened leaves the session "working" for good. An agent at work
    /// keeps drawing (its spinner), so one that has been silent well past the repaint is at its prompt.
    private func checkQuietAfterAdoption(_ l: LiveSession) {
        guard sessions[l.id]?.harnessID == "claude", sessions[l.id]?.state == .working else { return }
        queue.asyncAfter(deadline: .now() + 15) { [weak self, weak l] in
            guard let self, let l, !l.exited, var s = self.sessions[l.id], s.state == .working,
                  Date().timeIntervalSince(l.lastOutputAt) > 10 else { return }
            s.state = .done; s.activity = nil
            self.log("session \(l.id): quiet since the restart, so its turn is over")
            self.commit(s)
        }
    }
}
