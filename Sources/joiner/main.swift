import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
import JoinerMCP

// joiner: CLI shim for joinerd. Hand-parsed arguments, no dependencies.

let args = Array(CommandLine.arguments.dropFirst())

func socketPath() -> String {
    ProcessInfo.processInfo.environment["JOINER_SOCKET"] ?? JoinerWire.socketURL().path
}

/// Writes to stdout or stderr and drops the bytes when that fails: the old non-throwing
/// `FileHandle.write` raises an exception Swift can't catch on a closed pipe or a full disk.
func emit(_ data: Data, to handle: FileHandle = .standardOutput) {
    do { try handle.write(contentsOf: data) } catch {}
}

func emitError(_ text: String) { emit(Data(text.utf8), to: .standardError) }

func fail(_ message: String, code: Int32 = 1) -> Never {
    emitError(message + "\n")
    exit(code)
}

func option(_ name: String, in list: [String]) -> String? {
    guard let i = list.firstIndex(of: name), i + 1 < list.count else { return nil }
    return list[i + 1]
}

func terminalSize() -> (cols: Int, rows: Int) {
    var ws = winsize()
    for fd in [STDOUT_FILENO, STDIN_FILENO, STDERR_FILENO] where ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
        return (Int(ws.ws_col), Int(ws.ws_row))
    }
    return (120, 32)
}

/// Blocking line reader with a deadline, for control conversations.
struct ControlClient {
    let fd: Int32
    var framer = JoinerCore.LineFramer()

    init(connectOrExit: Void) {
        guard let fd = try? UnixSocket.connect(path: socketPath()) else {
            fail("joiner: cannot reach joinerd at \(socketPath()). Is it running?")
        }
        self.fd = fd
    }

    init(fd: Int32) { self.fd = fd }

    func send(_ command: Command, id: String) {
        guard let line = try? JoinerWire.line(CommandEnvelope(requestID: id, command: command)),
              UnixSocket.writeAll(fd, line) else { fail("joiner: lost connection to joinerd") }
    }

    /// Reads events until `stop` returns true or the deadline passes. Returns false on timeout/EOF.
    mutating func read(timeout: TimeInterval, until stop: (ServerEvent) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            while let line = framer.nextLine() {
                if let e = try? JoinerWire.decoder.decode(ServerEvent.self, from: line), stop(e) { return true }
            }
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, remaining)
            if r <= 0 { return false }
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return false }
            framer.append(Data(buf[0..<n]))
        }
    }
}

func hello(_ c: inout ControlClient) -> FullState {
    c.send(.hello(ClientHello(client: .cli, clientVersion: "0.1.0")), id: "hello")
    var state: FullState?
    _ = c.read(timeout: 5) { e in
        if case .snapshot(let s) = e { state = s; return true }
        return false
    }
    guard let state else { fail("joiner: daemon did not send a snapshot") }
    return state
}

/// Hello for a one-shot command that needs no state: the daemon sends no snapshot and no event feed.
func requestHello(_ c: inout ControlClient) {
    c.send(.hello(ClientHello(client: .cli, clientVersion: "0.1.0", subscribe: false)), id: "hello")
}

// MARK: attach

nonisolated(unsafe) var winchWrite: Int32 = -1

/// Puts the terminal back the way a shell expects it: main screen, no mouse reporting, no bracketed
/// paste or focus events, cursor shown, default colors. The agent may have left any of these on.
let terminalModeReset = Data(("\u{1b}[?1049l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l"
    + "\u{1b}[?1004l\u{1b}[?2004l\u{1b}[?25h\u{1b}[0m").utf8)

/// SIGWINCH resizes are sent at most this often (a window drag fires dozens a second).
let resizeCoalesce: TimeInterval = 0.016

func runAttach(_ rest: [String]) -> Never {
    guard let session = rest.first, !session.hasPrefix("-") else { fail("usage: joiner attach <session> [--cols N] [--rows N]") }
    let size = terminalSize()
    let cols = option("--cols", in: rest).flatMap(Int.init) ?? size.cols
    let rows = option("--rows", in: rest).flatMap(Int.init) ?? size.rows
    guard let sock = try? UnixSocket.connect(path: socketPath()) else {
        fail("joiner: cannot reach joinerd at \(socketPath()). Is it running?")
    }
    // The id ties this terminal's resizes to it, so the daemon can size the PTY for whoever types.
    let aid = UUID().uuidString
    let first = "{\"attach\":\(jsonString(session)),\"aid\":\"\(aid)\",\"cols\":\(cols),\"rows\":\(rows)}\n"
    guard UnixSocket.writeAll(sock, Data(first.utf8)) else { fail("joiner: lost connection to joinerd") }

    var original = termios()
    let isTTY = isatty(STDIN_FILENO) != 0 && tcgetattr(STDIN_FILENO, &original) == 0
    let outIsTTY = isatty(STDOUT_FILENO) != 0
    if isTTY {
        var raw = original
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }
    func finish(_ code: Int32) -> Never {
        if outIsTTY { _ = terminalModeReset.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) } }
        if isTTY { var o = original; tcsetattr(STDIN_FILENO, TCSANOW, &o) }
        exit(code)
    }

    var pipeFDs: [Int32] = [0, 0]
    pipe(&pipeFDs)
    winchWrite = pipeFDs[1]
    _ = fcntl(pipeFDs[0], F_SETFL, O_NONBLOCK)
    _ = fcntl(pipeFDs[1], F_SETFL, O_NONBLOCK)
    signal(SIGWINCH) { _ in var b: UInt8 = 1; _ = write(winchWrite, &b, 1) }
    signal(SIGPIPE, SIG_IGN)

    var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
               pollfd(fd: sock, events: Int16(POLLIN), revents: 0),
               pollfd(fd: pipeFDs[0], events: Int16(POLLIN), revents: 0)]
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    var stdinOpen = true
    var resizeDue: Date?
    var daemonClosed = false
    loop: while true {
        fds[0].fd = stdinOpen ? STDIN_FILENO : -1
        let wait = resizeDue.map { Int32(max(0, ($0.timeIntervalSinceNow * 1000).rounded(.up))) } ?? -1
        if poll(&fds, 3, wait) < 0 { if errno == EINTR { continue }; finish(1) }
        if fds[2].revents & Int16(POLLIN) != 0 {
            while buf.withUnsafeMutableBytes({ read(pipeFDs[0], $0.baseAddress, $0.count) }) > 0 {}
            if resizeDue == nil { resizeDue = Date().addingTimeInterval(resizeCoalesce) }
        }
        if let due = resizeDue, due.timeIntervalSinceNow <= 0 {
            resizeDue = nil
            let s = terminalSize()
            sendResize(session: session, cols: s.cols, rows: s.rows, attachID: aid)
        }
        if fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
            let n = buf.withUnsafeMutableBytes { read(sock, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            if n < 0 { finish(1) }
            if n == 0 { daemonClosed = true; break loop }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return write(STDOUT_FILENO, base + off, n - off)
                }
                if w < 0 { if errno == EINTR || errno == EAGAIN { continue }; finish(1) }
                off += w
            }
        }
        if stdinOpen, fds[0].revents & Int16(POLLIN | POLLHUP) != 0 {
            let n = buf.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if n <= 0 { stdinOpen = false; shutdown(sock, SHUT_WR); continue }
            if !UnixSocket.writeAll(sock, Data(buf[0..<n])) { finish(1) }
        }
    }
    // The daemon closes an attach when the session ends. Any other close (the daemon died, or it
    // dropped this terminal for falling behind) is a failure the caller should see.
    finish(daemonClosed && sessionHasEnded(session) ? 0 : 1)
}

/// After an attach closed: true when the session is no longer running (or gone), false when it still
/// runs or the daemon can't be asked.
func sessionHasEnded(_ id: String) -> Bool {
    guard let fd = try? UnixSocket.connect(path: socketPath()) else { return false }
    defer { close(fd) }
    var c = ControlClient(fd: fd)
    guard let line = try? JoinerWire.line(CommandEnvelope(requestID: "hello", command: .hello(ClientHello(client: .cli, clientVersion: "0.1.0")))),
          UnixSocket.writeAll(fd, line) else { return false }
    var ended: Bool?
    _ = c.read(timeout: 3) { e in
        if case .snapshot(let s) = e { ended = s.sessions.first { $0.id == id }.map { $0.state == .exited } ?? true; return true }
        return false
    }
    return ended ?? false
}

func sendResize(session: String, cols: Int, rows: Int, attachID: String) {
    guard let fd = try? UnixSocket.connect(path: socketPath()),
          let line = try? JoinerWire.line(CommandEnvelope(requestID: "attach:" + attachID,
                                                          command: .resize(sessionID: session, cols: cols, rows: rows))) else { return }
    UnixSocket.writeAll(fd, line)
    close(fd)
}

func jsonString(_ s: String) -> String {
    guard let d = try? JSONEncoder().encode(s), let out = String(data: d, encoding: .utf8) else { return "\"\"" }
    return out
}

// MARK: hook

/// The daemon keeps at most this much of a hook payload.
let hookPayloadCap = 2 * 1024 * 1024

/// Reads all of stdin unless it is a terminal. Past the cap the rest is read and dropped, and
/// `truncated` is set: cut JSON is no JSON, so a truncated payload is not sent on as it is.
func readStdin() -> (data: Data, truncated: Bool) {
    var payload = Data()
    guard isatty(STDIN_FILENO) == 0 else { return (payload, false) }
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    var truncated = false
    while true {
        let n = buf.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
        if n < 0, errno == EINTR { continue }
        if n <= 0 { break }
        if truncated { continue }
        if payload.count + n > hookPayloadCap { truncated = true; payload = Data(); continue }
        payload.append(contentsOf: buf[0..<n])
    }
    return (payload, truncated)
}

/// Connects to the daemon and sends `{"hook":..., "session":...}` plus the payload, then closes the
/// write half. Nil when the daemon is down. `ack` asks the daemon to say `{"ack":1}` as soon as it has
/// read the header; `truncated` tells it the payload was over the cap and left out; `noWait` tells it
/// nobody reads an answer, so it must not hand this connection queued messages. `held` is for a hook
/// the daemon keeps open (HeldHook.swift): the header says how long the payload is and the write half
/// stays open, so the daemon sees this process go away as the connection closing. Every header says
/// `"prompts":1`: this `joiner` holds permission prompts for the daemon, and the settings that call it
/// install that hook, so the daemon treats prompts it reads off the screen as the fallback.
func sendHook(event: String, session: String, payload: Data, ack: Bool = false, truncated: Bool = false,
              noWait: Bool = false, held: Bool = false) -> Int32? {
    guard !session.isEmpty else { return nil }
    let path = socketPath()
    // While the daemon restarts, the hook waits for the next one: a lost Stop would leave the session "working".
    // The status line comes again by itself, so it doesn't wait.
    let connect = { try? UnixSocket.connect(path: path) }
    guard let fd = event == "StatusLine" ? connect() : RestartGap.connect(socket: path, connect) else { return nil }
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let extra = (ack ? ",\"ack\":1" : "") + (truncated ? ",\"truncated\":1" : "") + (noWait ? ",\"nowait\":1" : "")
        + (held ? ",\"bytes\":\(payload.count)" : "") + ",\"prompts\":1"
        + claudeMessagingHeader()
    var message = Data("{\"hook\":\(jsonString(event)),\"session\":\(jsonString(session))\(extra)}\n".utf8)
    message.append(truncated ? Data(#"{"joiner_truncated":true}"#.utf8) : payload)
    // Room for the whole message in the socket, so the write finishes without waiting for a busy
    // daemon to read it (the default buffer is 8 KB; a tool result can be far bigger).
    var room = Int32(clamping: message.count + 1024)
    if room > 8192 { setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size)) }
    guard UnixSocket.writeAll(fd, message) else { close(fd); return nil }
    if !held { shutdown(fd, SHUT_WR) }
    return fd
}

/// Files the hook fast path shares with the daemon, in the session's folder (`--dir`).
enum HookFiles {
    /// Present while the daemon holds nothing a hook would hand over as `additionalContext`. The daemon
    /// makes it once a hook finds the queue empty and deletes it before it queues a message, so a hook
    /// that sees it can report and leave. Missing (an older daemon, a queued message): the round trip.
    static let quiet = "hook-quiet"
    /// The last status line the daemon was told about (`StatusLineDedup`).
    static let statusLine = "statusline.last"

    static func exists(_ dir: String, _ name: String) -> Bool { access(dir + "/" + name, F_OK) == 0 }
}

/// Status line refreshes come several times a second while an agent works, and most say nothing new.
/// The daemon hears a refresh only when what it reads from it changed, or a minute after the last one.
enum StatusLineDedup {
    static let keepAlive: TimeInterval = 60
    /// Ticks on every refresh (wall time since the session started); the daemon doesn't read it.
    static let tickingKey = Array(#""total_duration_ms":"#.utf8)

    /// A fingerprint of the payload bytes with the ticking number left out. Byte-level on purpose:
    /// a JSON round trip with sorted keys costs a few milliseconds at process start.
    static func fingerprint(_ payload: Data) -> String? {
        guard !payload.isEmpty else { return nil }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a
        payload.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i < b.count {
                if b[i] == 0x22, i + tickingKey.count <= b.count, tickingKey.indices.allSatisfy({ b[i + $0] == tickingKey[$0] }) {
                    i += tickingKey.count
                    while i < b.count, b[i] == 0x20 || (0x30...0x39).contains(b[i]) || b[i] == 0x2E || b[i] == 0x2D
                            || b[i] == 0x2B || b[i] == 0x65 || b[i] == 0x45 { i += 1 }
                    continue
                }
                h = (h ^ UInt64(b[i])) &* 0x0000_0100_0000_01b3
                i += 1
            }
        }
        return String(h, radix: 16) + ":" + String(payload.count)
    }

    /// True when the daemon was already told this fingerprint less than `keepAlive` ago.
    static func alreadySent(_ fingerprint: String, file: String, now: Date = Date()) -> Bool {
        let fd = open(file, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return false }
        let age = now.timeIntervalSince1970 - (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        guard age >= 0, age < keepAlive else { return false }
        var buf = [UInt8](repeating: 0, count: 64)
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        return n > 0 && buf[0..<n].elementsEqual(fingerprint.utf8)
    }

    static func remember(_ fingerprint: String, file: String) {
        let fd = open(file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        _ = Array(fingerprint.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
    }
}

/// Claude Code's own inbox address for this session, as it exports it to hooks: `,"messaging":{...}`
/// for the hook header, or empty. The daemon delivers messages through it (CoordinationInbox.swift).
func claudeMessagingHeader(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    guard let socket = env["CLAUDE_CODE_MESSAGING_SOCKET"], socket.hasPrefix("/") else { return "" }
    let token = env["CLAUDE_CODE_MESSAGING_TOKEN"].map { ",\"token\":\(jsonString($0))" } ?? ""
    return ",\"messaging\":{\"socket\":\(jsonString(socket))\(token)}"
}

/// Reads the daemon's lines on a hook connection.
struct HookReader {
    let fd: Int32
    var framer = JoinerCore.LineFramer()

    /// The next line as a JSON object (garbage comes back empty), or nil on timeout or EOF.
    mutating func next(until deadline: Date) -> [String: Any]? {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            if let line = framer.nextLine() { return ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any]) ?? [:] }
            let remaining = Int32(max(0, min(deadline.timeIntervalSinceNow * 1000, Double(Int32.max))))
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, remaining)
            if r < 0 { if errno == EINTR { continue }; return nil }
            if r == 0 { return nil }
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return nil }
            framer.append(Data(buf[0..<n]))
        }
    }

    /// The first line that isn't only an acknowledgement, or nil on timeout or EOF.
    mutating func answer(until deadline: Date) -> [String: Any]? {
        while let obj = next(until: deadline) { if !isHookAck(obj) { return obj } }
        return nil
    }
}

/// `{"ack":1}`: the daemon read the hook and is working on it. Anything with an answer in it is not.
func isHookAck(_ obj: [String: Any]) -> Bool {
    obj["ack"] != nil && obj["decision"] == nil && obj["additionalContext"] == nil
}

/// After a wait ended with no answer: true when that was the daemon leaving for a restart, so the same hook
/// can be put to the next one. False when it answered with nothing, timed out or is simply gone.
func daemonRestarted(_ fd: Int32) -> Bool {
    var b: UInt8 = 0
    let n = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT)
    guard n == 0 || (n < 0 && errno == ECONNRESET) else { return false }
    // After a crash the keeper makes the marker, a moment later.
    if RestartGap.remaining(socket: socketPath()) == nil { usleep(100_000) }
    return RestartGap.remaining(socket: socketPath()) != nil
}

/// Waits for one answer line from the daemon, skipping acknowledgements. Nil on timeout or EOF.
func readHookAnswer(fd: Int32, timeout: TimeInterval) -> [String: Any]? {
    var reader = HookReader(fd: fd)
    return reader.answer(until: Date().addingTimeInterval(timeout))
}

/// How long a gated hook waits to hear that the daemon is listening before letting the call through.
let hookAckTimeout: TimeInterval = 1.5

/// Hook protocol with the daemon (one connection per call):
///   1. CLI sends the header line and the hook payload, then shuts down its write half.
///   2. For PreToolUse only, the CLI asks for an acknowledgement in the header and waits up to 1.5 s
///      for `{"ack":1}`. None means the daemon is alive but not answering: the call goes ahead (exit 0).
///      After the ack it waits for one answer line:
///      {"decision":"allow"} | {"decision":"timeout"} | {"decision":"deny","reason":"..."}.
///      The daemon may hold the answer for minutes (heavy-job queue); Claude's hook timeout is 600 s.
///      An older daemon sends no ack; its decision arriving first counts as both.
///   3. allow exits 0 with no output, which leaves Claude's normal permission flow intact (printing
///      permissionDecision "allow" would skip the user's permission prompt). deny exits 2 with the reason
///      on stderr, which blocks the tool call. After the ack, timeout, no answer in time or a dropped
///      connection also exit 2: the daemon only holds a call it is gating, and letting it through would
///      stack builds.
///   4. PermissionRequest and Elicitation are held open for the owner's answer (`runHeldHook`). They
///      fail open: with no answer the hook prints nothing and exits 0, and Claude's dialog stays.
/// If the daemon is down, every path exits 0 immediately. Errors never block the agent, with one
/// exception: a coordinator's gated PreToolUse (`coordinatorFailsClosed`) exits 2 when no decision
/// arrives, because its read-only guard lives in the daemon.
func runHook(_ rest: [String]) -> Never {
    guard let event = rest.first, !event.hasPrefix("-") else { exit(0) }
    let session = option("--session", in: rest) ?? ProcessInfo.processInfo.environment["JOINER_SESSION_ID"] ?? ""
    let (payload, truncated) = readStdin()
    signal(SIGPIPE, SIG_IGN)
    let dir = option("--dir", in: rest)
    if event == "StatusLine" { runStatusLine(session: session, payload: truncated ? Data() : payload, dir: dir) }
    if HeldHook.events.contains(event) { runHeldHook(event: event, session: session, payload: payload, truncated: truncated) }

    // Fast path: nothing is queued for this agent, so there is nothing to wait for. Report and leave.
    if event == "PostToolUse" || event == "UserPromptSubmit", let dir, HookFiles.exists(dir, HookFiles.quiet) {
        if let fd = sendHook(event: event, session: session, payload: payload, truncated: truncated, noWait: true) { close(fd) }
        exit(0)
    }

    let gated = event == "PreToolUse"
    let failClosed = gated && coordinatorFailsClosed(arguments: rest, environment: ProcessInfo.processInfo.environment,
                                                     payload: truncated ? nil : payload)
    /// No decision from the daemon: a coordinator's call is blocked, anyone else's goes ahead.
    func noDecision() -> Never {
        guard failClosed else { exit(0) }
        emitError(coordinatorNoDaemonReason + "\n")
        exit(2)
    }
    guard var fd = sendHook(event: event, session: session, payload: payload, ack: gated, truncated: truncated) else { noDecision() }
    if event == "PostToolUse" || event == "UserPromptSubmit" {
        // Quick round trip: the daemon may answer with messages queued for this agent.
        if let answer = readHookAnswer(fd: fd, timeout: 1), let text = answer["additionalContext"] as? String, !text.isEmpty {
            let out: [String: Any] = ["hookSpecificOutput": ["hookEventName": event, "additionalContext": text]]
            if let d = try? JSONSerialization.data(withJSONObject: out) { emit(d) }
        }
        exit(0)
    }
    guard gated else { exit(0) }
    var reader = HookReader(fd: fd)
    // A daemon that doesn't acknowledge quickly is wedged: never hold the agent's tool call on it.
    guard var answer = reader.next(until: Date().addingTimeInterval(hookAckTimeout)) else { noDecision() }
    let acked = isHookAck(answer)
    // Answer before Claude's 600 s hook limit, whose expiry would let the call through.
    if acked {
        let deadline = Date().addingTimeInterval(595)
        var decision = reader.answer(until: deadline)
        // The daemon restarted while it held this call: ask the next one, which queues it again.
        while decision == nil, deadline.timeIntervalSinceNow > 30, daemonRestarted(fd) {
            close(fd)
            guard let again = sendHook(event: event, session: session, payload: payload, ack: true, truncated: truncated) else { break }
            fd = again
            reader = HookReader(fd: fd)
            decision = reader.answer(until: deadline)
        }
        answer = decision ?? [:]
    }
    switch answer["decision"] as? String {
    case "deny":
        let reason = answer["reason"] as? String ?? "Blocked by JoinerCode"
        emitError(reason + "\n")
        exit(2)
    case "allow": exit(0)
    default:
        // Held after the ack (a gated call) and then no allow: a timeout, no answer in time, or the daemon
        // went away mid-call. Fail closed.
        guard acked || answer["decision"] as? String == "timeout" else { noDecision() }
        emitError(hookQueueBusyReason + "\n")
        exit(2)
    }
}

/// A hook the daemon holds until someone answers it: on the Mac, on a phone, or in the terminal, where
/// the dialog stays up the whole time (the first answer wins). Prints Claude's decision JSON for an
/// answer and nothing for anything else. A payload over the cap can't become a card, so it isn't sent.
func runHeldHook(event: String, session: String, payload: Data, truncated: Bool) -> Never {
    let deadline = Date().addingTimeInterval(HeldHook.answerTimeout)
    while !truncated, deadline.timeIntervalSinceNow > 0,
          let fd = sendHook(event: event, session: session, payload: payload, ack: true, held: true) {
        var reader = HookReader(fd: fd)
        var answered = false
        let out = HeldHook.output(event: event, answerTimeout: deadline.timeIntervalSinceNow) { wait in
            let line = reader.next(until: Date().addingTimeInterval(wait))
            if let line, !isHookAck(line) { answered = true }
            return line
        }
        if let out { emit(out); break }
        // A daemon restart isn't an answer: the prompt is still open, so the next daemon gets a card for it.
        guard !answered, daemonRestarted(fd) else { break }
        close(fd)
    }
    exit(0)
}

let hookQueueBusyReason = "This did not run: the build queue is still busy (or JoinerCode stopped answering). Your place in line is kept: run the same command again."

let coordinatorNoDaemonReason = "JoinerCode's daemon is not answering, so the coordinator's commands are blocked until it is back."

/// Tools whose PreToolUse hook is synchronous (HarnessRegistry.gatedToolNames plus the edit tools).
/// Only used for the environment fallback below; the command-line flag is written on the sync hook alone.
func isSyncGatedTool(_ name: String) -> Bool {
    ["Bash", "Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name) || name.hasPrefix("mcp__xcode__")
}

/// Whether a PreToolUse hook with no daemon decision must block: the session is a coordinator.
/// The launcher writes `--coordinator` on a coordinator's synchronous hook command. As a fallback,
/// `JOINER_ROLE=coordinator` in the environment counts too, but only for a gated tool named in the
/// payload, so the async hook (which can't block anyway) stays quiet.
func coordinatorFailsClosed(arguments: [String], environment: [String: String], payload: Data?) -> Bool {
    if arguments.contains("--coordinator") { return true }
    guard environment["JOINER_ROLE"] == "coordinator" else { return false }
    guard let payload, let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
          let tool = obj["tool_name"] as? String else { return true }   // unreadable: assume gated
    return isSyncGatedTool(tool)
}

/// Status line: tell the daemon (usage windows live in the payload), then print the user's own
/// status line if the session was launched with one, else a short JoinerCode line.
func runStatusLine(session: String, payload: Data, dir: String? = nil) -> Never {
    // Print first, then tell the daemon: Claude never waits on a slow or missing daemon. With `dir`,
    // a refresh that says nothing new since the last one the daemon got stays here.
    func finish(_ out: Data) -> Never {
        emit(out)
        let seen = dir.map { $0 + "/" + HookFiles.statusLine }
        let mark = seen.flatMap { _ in StatusLineDedup.fingerprint(payload) }
        if let seen, let mark, StatusLineDedup.alreadySent(mark, file: seen) { exit(0) }
        if let fd = sendHook(event: "StatusLine", session: session, payload: payload) {
            close(fd)
            if let seen, let mark { StatusLineDedup.remember(mark, file: seen) }
        }
        exit(0)
    }
    if let command = ProcessInfo.processInfo.environment["JOINER_USER_STATUSLINE"], !command.isEmpty {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            DispatchQueue.global().async {
                try? input.fileHandleForWriting.write(contentsOf: payload)
                try? input.fileHandleForWriting.close()
            }
            let out = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            finish(out)
        }
    }
    finish(Data((defaultStatusLine(payload) + "\n").utf8))
}

/// One short line, for example `Opus 5.5 · ctx 62% · 94% cached`. Missing fields are left out.
func defaultStatusLine(_ payload: Data) -> String {
    guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return "JoinerCode" }
    func num(_ v: Any?) -> Double? { (v as? NSNumber).map(\.doubleValue) }
    var parts: [String] = []
    if let m = obj["model"] as? [String: Any], let name = (m["display_name"] as? String) ?? (m["id"] as? String), !name.isEmpty {
        parts.append(name)
    } else { parts.append("JoinerCode") }
    if let w = obj["context_window"] as? [String: Any] {
        var pct = num(w["used_percentage"])
        var cache: Double?
        if let u = w["current_usage"] as? [String: Any] {
            let input = num(u["input_tokens"]) ?? 0, created = num(u["cache_creation_input_tokens"]) ?? 0
            let read = num(u["cache_read_input_tokens"]) ?? 0
            let total = input + created + read
            if total > 0 {
                cache = read / total * 100
                if pct == nil, let size = num(w["context_window_size"]), size > 0 { pct = total / size * 100 }
            }
        }
        if let pct { parts.append("ctx \(Int(min(max(pct, 0), 100).rounded()))%") }
        if let cache { parts.append("\(Int(cache.rounded()))% cached") }
    }
    return parts.joined(separator: " \u{00B7} ")
}

func sessionID(from payloadJSON: String?) -> String? {
    guard let payloadJSON, let obj = (try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8))) as? [String: Any] else { return nil }
    return obj["sessionID"] as? String
}

// MARK: ls, new, send

func runLs() -> Never {
    var c = ControlClient(connectOrExit: ())
    let state = hello(&c)
    let names = Dictionary(state.projects.map { ($0.id, $0.name) }) { a, _ in a }
    if state.sessions.isEmpty { print("No sessions."); exit(0) }
    func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
    print(pad("SESSION", 38) + pad("PROJECT", 20) + pad("HARNESS", 10) + pad("STATE", 12) + pad("MEM", 8) + "TITLE")
    for s in state.sessions {
        let mem = s.residentBytes.map { "\($0 / 1_048_576)M" } ?? "-"
        print(pad(s.id, 38) + pad(names[s.projectID] ?? s.projectID, 20) + pad(s.harnessID, 10)
              + pad(s.state.rawValue, 12) + pad(mem, 8) + s.title)
    }
    exit(0)
}

func runNew(_ rest: [String]) -> Never {
    guard let project = option("--project", in: rest), let harness = option("--harness", in: rest) else {
        fail("usage: joiner new --project <id> --harness <id> [--title T] [--prompt P] [--chat | --terminal]")
    }
    // Neither flag: the daemon decides from the harness and the owner's "Start in" setting.
    let chat = rest.contains("--chat"), terminal = rest.contains("--terminal")
    if chat && terminal { fail("joiner new: pick one of --chat and --terminal") }
    let chatMode: Bool? = chat ? true : (terminal ? false : nil)
    var c = ControlClient(connectOrExit: ())
    requestHello(&c)
    var created: String?
    c.send(.newSession(NewSessionRequest(projectID: project, harnessID: harness,
                                         title: option("--title", in: rest),
                                         initialPrompt: option("--prompt", in: rest), chatMode: chatMode)), id: "new")
    var error: String?
    let got = c.read(timeout: 30) { e in
        guard case .reply(let id, let ok, let err, let payload) = e, id == "new" else { return false }
        if !ok { error = err ?? "failed" } else { created = sessionID(from: payload) }
        return true
    }
    if !got { fail("joiner: no reply from joinerd") }
    if let error { fail("joiner: \(error)") }
    print(created ?? "started")
    exit(0)
}

func runSend(_ rest: [String]) -> Never {
    var words = rest
    let noEnter = words.contains("--no-enter")
    words.removeAll { $0 == "--no-enter" }
    guard words.count >= 2 else { fail("usage: joiner send <session> <text> [--no-enter]") }
    let text = words.dropFirst().joined(separator: " ")
    var c = ControlClient(connectOrExit: ())
    requestHello(&c)
    // A message goes through the daemon's delivery rules: typed when the agent can take it, with the
    // submit key sent apart so the TUI doesn't fold it into the paste. --no-enter types raw text.
    c.send(noEnter ? .sendInput(sessionID: words[0], text: text) : .message(sessionID: words[0], text: text), id: "send")
    var error: String?
    let got = c.read(timeout: 5) { e in
        if case .reply("send", let ok, let err, _) = e { if !ok { error = err ?? "failed" }; return true }
        return false
    }
    if !got { fail("joiner: no reply from joinerd") }
    if let error { fail("joiner: \(error)") }
    exit(0)
}

// MARK: stop-all

/// `joiner stop-all`: stops joinerd and every agent. A plain daemon stop (SIGTERM, an update, launchd) leaves the
/// agents running for the next daemon; SIGINT is the one that ends them.
func runStopAll() -> Never {
    let path = socketPath()
    guard let fd = try? UnixSocket.connect(path: path) else { fail("joiner: joinerd isn't running at \(path)") }
    var pid: pid_t = 0
    var size = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0, kill(pid, SIGINT) == 0 else {
        fail("joiner: couldn't tell joinerd to stop")
    }
    // The connection ends when the daemon has stopped.
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard poll(&p, 1, 10_000) > 0 else { fail("joiner: joinerd (pid \(pid)) is still stopping") }
    print("Stopped joinerd and its agents.")
    exit(0)
}

// MARK: heavy

/// `joiner heavy [--label L] [--expected MIN] [--wait SEC] -- command args…`: runs a build or test
/// command inside the Mac's heavy-job slot. It waits its turn like heavy_job_begin, runs the command
/// with the terminal as is, and frees the slot when the command ends, however it ends. For agents
/// running builds in their own shell (`"$JOINER_CLI" heavy -- xcodebuild …`).
func runHeavy(_ rest: [String]) async -> Never {
    guard let dash = rest.firstIndex(of: "--"), dash + 1 < rest.count else {
        fail("usage: joiner heavy [--label L] [--expected MIN] [--wait SEC] -- command args...")
    }
    let opts = Array(rest[..<dash]), command = Array(rest[(dash + 1)...])
    let env = ProcessInfo.processInfo.environment
    let backend = SocketToolBackend(socketURL: URL(fileURLWithPath: socketPath()), sessionID: env["JOINER_SESSION_ID"],
                                    clientVersion: "cli-heavy", sessionToken: env["JOINER_SESSION_TOKEN"])
    let label = option("--label", in: opts) ?? String(command.joined(separator: " ").prefix(80))
    // `block`: a shell command can wait, so one call waits the whole time (no repeated tool calls, no
    // "slot granted" message to the agent while this command holds its place).
    var call: [String: Any] = ["label": label, "timeoutSeconds": Int(option("--wait", in: opts) ?? "") ?? 3600, "block": true]
    if let e = option("--expected", in: opts).flatMap(Int.init) { call["expected_minutes"] = e }
    let json = String(decoding: (try? JSONSerialization.data(withJSONObject: call)) ?? Data("{}".utf8), as: UTF8.self)
    func text(_ r: ToolCallResult) -> String {
        r.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }
    emitError("joiner heavy: waiting for the build slot (\(label))\n")
    // One blocking call waits for the slot. An older daemon returns early with a waitId: ask again with it.
    var begin = await backend.call(name: "heavy_job_begin", argumentsJSON: json)
    var said = text(begin)
    while begin.ok, !said.contains("jobId: "), let line = said.split(separator: "\n").first(where: { $0.hasPrefix("waitId: ") }) {
        call["waitId"] = String(line.dropFirst("waitId: ".count))
        let again = String(decoding: (try? JSONSerialization.data(withJSONObject: call)) ?? Data("{}".utf8), as: UTF8.self)
        begin = await backend.call(name: "heavy_job_begin", argumentsJSON: again)
        said = text(begin)
    }
    guard begin.ok, let line = said.split(separator: "\n").first(where: { $0.hasPrefix("jobId: ") }) else {
        fail("joiner heavy: \(said)")
    }
    let jobID = String(line.dropFirst("jobId: ".count))
    emitError("joiner heavy: holding the build slot\n")
    // The command gets the terminal; ^C reaches it (same process group) and the slot is still freed.
    signal(SIGINT, SIG_IGN)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = command
    var status: Int32 = 127
    do {
        try p.run()
        p.waitUntilExit()
        status = p.terminationReason == .uncaughtSignal ? 128 + p.terminationStatus : p.terminationStatus
    } catch {
        emitError("joiner heavy: couldn't run \(command[0]): \(error.localizedDescription)\n")
    }
    _ = await backend.call(name: "heavy_job_end", argumentsJSON: #"{"jobId":"\#(jobID)"}"#)
    exit(status)
}

// MARK: sim

/// `joiner sim boot|shutdown|mode|fold <udid>`: simulators for project scripts, through the daemon
/// (device lease, memory check, slim policy, the iPhone Duo hinge). Blocks until done; prints
/// "<udid> <mode>" (or "<udid> <pose>" for fold) on stdout and the daemon's notes on stderr.
func runSim(_ rest: [String]) async -> Never {
    let call: SimCLI.Call
    switch SimCLI.parse(rest) {
    case .success(let c): call = c
    case .failure(let e): fail(e.message, code: 2)
    }
    let env = ProcessInfo.processInfo.environment
    let backend = SocketToolBackend(socketURL: URL(fileURLWithPath: socketPath()), sessionID: env["JOINER_SESSION_ID"],
                                    clientVersion: "cli-sim", sessionToken: env["JOINER_SESSION_TOKEN"])
    func text(_ r: ToolCallResult) -> String {
        r.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }
    let r = await backend.call(name: call.tool, argumentsJSON: call.argumentsJSON)
    let said = text(r)
    guard r.ok else { fail("joiner sim: \(said)") }
    if !said.isEmpty { emitError(said + "\n") }
    if call.tool == "sim_shutdown" { print("\(call.udid) shutdown"); exit(0) }
    if call.tool == "sim_fold" { print(SimCLI.foldLine(udid: call.udid, structured: r.structured)); exit(0) }
    let report = await backend.call(name: "sim_mode", argumentsJSON: #"{"json":true}"#)
    print("\(call.udid) \(SimCLI.mode(of: call.udid, inReport: text(report)) ?? "unknown")")
    exit(0)
}

// MARK: remote

/// Copies what the daemon appends to a file onto our stdout or stderr as it arrives (kqueue, no polling).
final class FileFollower: @unchecked Sendable {
    private let fd: Int32
    private let out: FileHandle
    private let queue = DispatchQueue(label: "joiner.remote.follow")
    private let source: DispatchSourceFileSystemObject

    init?(path: String, out: FileHandle) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        self.fd = fd
        self.out = out
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.extend, .write], queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.resume()
    }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            emit(Data(buf[0..<n]), to: out)
        }
    }

    /// Reads what is left and stops.
    func finish() {
        queue.sync { drain(); source.cancel() }
        close(fd)
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.lock(); on = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

/// A private, empty temp file for the daemon to append the job's output to.
func makeStreamFile(_ suffix: String) -> String? {
    var template = Array((NSTemporaryDirectory() + "joiner-remote-XXXXXX" + suffix).utf8CString)
    let fd = mkstemps(&template, Int32(suffix.utf8.count))
    guard fd >= 0 else { return nil }
    close(fd)
    return String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// `joiner remote run|ls|test|add|rm|enable|disable`: build Macs from the shell. `run` behaves like the
/// command run here: its output streams live, and joiner exits with its exit code (255 when the build Mac
/// couldn't be reached). ^C stops the job on the build Mac.
func runRemote(_ rest: [String]) async -> Never {
    let action: RemoteCLI.Action
    switch RemoteCLI.parse(rest) {
    case .success(let a): action = a
    case .failure(let e): fail(e.message, code: 2)
    }
    let env = ProcessInfo.processInfo.environment
    let backend = SocketToolBackend(socketURL: URL(fileURLWithPath: socketPath()), sessionID: env["JOINER_SESSION_ID"],
                                    clientVersion: "cli-remote", sessionToken: env["JOINER_SESSION_TOKEN"])
    // build-hosts.json sits next to the daemon's socket (its support folder).
    let fileURL = BuildHostsFile.url(supportRoot: URL(fileURLWithPath: socketPath()).deletingLastPathComponent())
    func text(_ r: ToolCallResult) -> String {
        r.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }
    func save(_ f: BuildHostsFile) {
        do { try f.write(to: fileURL) } catch { fail("joiner remote: can't write \(fileURL.path): \(error.localizedDescription)") }
    }

    switch action {
    case .list(let refresh):
        let r = await backend.call(name: "build_hosts", argumentsJSON: refresh ? #"{"refresh":true}"# : "{}")
        print(text(r))
        exit(r.ok ? 0 : 1)

    case .test(let name):
        var call: [String: JSONValue] = ["refresh": .bool(true), "json": .bool(true)]
        if let name { call["host"] = .string(name) }
        let r = await backend.call(name: "build_hosts", argumentsJSON: JSONValue.object(call).jsonString)
        let said = text(r)
        struct Row: Decodable { var host: BuildHost; var health: BuildHostHealth? }
        guard r.ok, let rows = try? JoinerWire.decoder.decode([Row].self, from: Data(said.utf8)) else { fail("joiner remote: \(said)") }
        if rows.isEmpty { fail("joiner remote: no build Macs are set up. Add one with: joiner remote add NAME HOST") }
        var allGood = true
        for row in rows {
            let h = row.health
            print("\(row.host.name) (\(row.host.address)): \(h?.summary ?? "not checked")")
            for w in h?.warnings ?? [] { print("  note: \(w)") }
            for b in h?.blockers ?? [] where h?.reachable == true { print("  not used now: \(b)") }
            if h?.reachable != true { allGood = false }
        }
        exit(allGood ? 0 : 1)

    case .add(let host):
        var f = BuildHostsFile.load(from: fileURL)
        let replaced = f.host(named: host.name) != nil
        f.upsert(host)
        save(f)
        print("\(replaced ? "Updated" : "Added") \(host.name) (\(host.address)). Check it with: joiner remote test \(host.name)")
        exit(0)

    case .remove(let name):
        var f = BuildHostsFile.load(from: fileURL)
        guard f.remove(named: name) else { fail("joiner remote: no build Mac named \(name)") }
        save(f)
        print("Removed \(name).")
        exit(0)

    case .setEnabled(let name, let on):
        var f = BuildHostsFile.load(from: fileURL)
        guard var h = f.host(named: name) else { fail("joiner remote: no build Mac named \(name)") }
        h.enabled = on
        f.upsert(h)
        save(f)
        print("\(h.name) is \(on ? "on" : "off").")
        exit(0)

    case .move(let call, let opens):
        let r = await backend.call(name: "agent_move", argumentsJSON: JSONValue.object(call).jsonString)
        guard r.ok else { fail("joiner remote: \(text(r))") }
        guard opens, let argv = r.structured?["argv"]?.arrayValue?.compactMap(\.stringValue), let exe = argv.first else {
            print(text(r))
            exit(0)
        }
        var words = argv.map { strdup($0) } + [nil]
        execv(exe, &words)
        fail("joiner remote: can't run \(exe): \(String(cString: strerror(errno)))")

    case .run(var call):
        call["cwd"] = .string(FileManager.default.currentDirectoryPath)
        guard let outPath = makeStreamFile(".out"), let errPath = makeStreamFile(".err"),
              let outFollow = FileFollower(path: outPath, out: .standardOutput),
              let errFollow = FileFollower(path: errPath, out: .standardError) else {
            fail("joiner remote: can't create temporary files for the output")
        }
        call["stdoutFile"] = .string(outPath)
        call["stderrFile"] = .string(errPath)
        let json = JSONValue.object(call).jsonString
        let task = Task { await backend.call(name: "remote_run", argumentsJSON: json) }
        // ^C, a closed terminal or a kill: end the call; the daemon then stops the job on the build Mac.
        let interrupted = Flag()
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { interrupted.set(); task.cancel() }
            s.resume()
            sources.append(s)
        }
        let r = await task.value
        outFollow.finish()
        errFollow.finish()
        unlink(outPath); unlink(errPath)
        _ = sources
        if interrupted.isSet {
            emitError("joiner remote: interrupted; the job on the build Mac is being stopped.\n")
            exit(130)
        }
        let said = text(r)
        guard let code = RemoteCLI.exitCode(structured: r.structured, text: said) else { fail("joiner remote: \(said)", code: 255) }
        exit(code)
    }
}

// MARK: agy-plugin

/// Installs, removes or reports the opt-in Antigravity (agy) plugin that gives agy the JoinerCode MCP
/// server and skills. The Mac app's Settings toggle runs this.
func runAgyPlugin(_ rest: [String]) -> Never {
    let root = option("--dir", in: rest).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? AntigravityPlugin.defaultPluginsRoot
    switch rest.first ?? "status" {
    case "status":
        print(AntigravityPlugin.isInstalled(pluginsRoot: root) ? "installed \(AntigravityPlugin.directory(pluginsRoot: root).path)" : "not installed")
    case "install":
        let cli = option("--cli", in: rest) ?? Bundle.main.executablePath ?? CommandLine.arguments[0]
        do { print(try AntigravityPlugin.install(joinerCLIPath: cli, pluginsRoot: root).path) }
        catch { fail("joiner agy-plugin: \(error.localizedDescription)") }
    case "remove":
        do { try AntigravityPlugin.remove(pluginsRoot: root); print("removed") }
        catch { fail("joiner agy-plugin: \(error.localizedDescription)") }
    default:
        fail("usage: joiner agy-plugin [status | install [--cli <path>] | remove] [--dir <plugins folder>]")
    }
    exit(0)
}

// MARK: skills

/// Prints or exports the JoinerCode skill pack (Agent Skills format: <dir>/<name>/SKILL.md).
func runSkills(_ rest: [String]) -> Never {
    switch rest.first ?? "list" {
    case "list":
        for s in SkillPack.all { print("\(s.name)\t\(s.description)") }
    case "show":
        guard rest.count >= 2, let s = SkillPack.skill(named: rest[1]) else { fail("usage: joiner skills show <name>") }
        print(s.markdown, terminator: "")
    case "export":
        guard rest.count >= 2 else { fail("usage: joiner skills export <dir>") }
        let root = URL(fileURLWithPath: (rest[1] as NSString).expandingTildeInPath)
        do { for f in try SkillPack.export(to: root) { print(f.path) } }
        catch { fail("joiner skills: cannot write \(root.path): \(error.localizedDescription)") }
    default:
        fail("usage: joiner skills [list | show <name> | export <dir>]")
    }
    exit(0)
}

switch args.first {
case "attach": runAttach(Array(args.dropFirst()))
case "hook": runHook(Array(args.dropFirst()))
case "statusline":
    let rest = Array(args.dropFirst())
    let session = option("--session", in: rest) ?? ProcessInfo.processInfo.environment["JOINER_SESSION_ID"] ?? ""
    signal(SIGPIPE, SIG_IGN)
    runStatusLine(session: session, payload: readStdin().data, dir: option("--dir", in: rest))
case "ls": runLs()
case "new": runNew(Array(args.dropFirst()))
case "send": runSend(Array(args.dropFirst()))
case "__ctty":
    // Internal: runs as session leader on the PTY slave (fd 0). Adopt it as controlling tty, then exec.
    guard args.count >= 2 else { exit(127) }
    _ = ioctl(STDIN_FILENO, TIOCSCTTY, 0)
    let argv = Array(args.dropFirst()).map { strdup($0) } + [nil]
    execv(args[1], argv)
    exit(127)
case "__keeper":
    // Internal: holds the agents' terminals so they outlive joinerd (TerminalKeeper.swift). joinerd starts it with
    // its connection on fd 3.
    guard args.count >= 2, fcntl(3, F_GETFD) >= 0 else { exit(127) }
    signal(SIGPIPE, SIG_IGN)
    let limit = ProcessInfo.processInfo.environment["JOINER_KEEPER_ORPHAN_LIMIT"].flatMap(TimeInterval.init)
    TerminalKeeper(daemonSocket: args[1], connection: 3, orphanLimit: limit ?? TerminalKeeper.orphanLimit).run()
    exit(0)
case "stop-all": runStopAll()
case "mcp":
    let rest = Array(args.dropFirst())
    var profile: ToolProfile?
    if let p = option("--profile", in: rest) {
        guard let parsed = ToolProfile(rawValue: p) else { fail("joiner mcp: --profile must be full, core or nano") }
        profile = parsed
    }
    let code = await MCPEntry.runStdio(sessionID: option("--session", in: rest) ?? ProcessInfo.processInfo.environment["JOINER_SESSION_ID"],
                                       socketURL: URL(fileURLWithPath: socketPath()),
                                       tools: option("--tools", in: rest).map(parseToolKinds),
                                       role: option("--role", in: rest), profile: profile,
                                       // The environment first: an argument shows in `ps`. Some harnesses
                                       // (Codex) filter the environment, so `--token` stays as the fallback.
                                       sessionToken: ProcessInfo.processInfo.environment["JOINER_SESSION_TOKEN"] ?? option("--token", in: rest))
    exit(code)
case "skills": runSkills(Array(args.dropFirst()))
case "heavy": await runHeavy(Array(args.dropFirst()))
case "sim": await runSim(Array(args.dropFirst()))
case "remote": await runRemote(Array(args.dropFirst()))
case "agy-plugin": runAgyPlugin(Array(args.dropFirst()))
default:
    fail("""
    usage: joiner <command>
      attach <session> [--cols N] [--rows N]
      heavy [--label L] [--expected MIN] [--wait SEC] -- command args...
      hook <EventName> --session <id> [--dir <session folder>]
      statusline --session <id> [--dir <session folder>]
      ls
      new --project <id> --harness <id> [--title T] [--prompt P] [--chat | --terminal]
      send <session> <text> [--no-enter]
      stop-all
      sim boot|mode <udid> [--mode slim|stock|auto] [--keep cat,cat] | sim shutdown <udid>
      sim fold <udid> closed|half-open|open|toggle [--angle N] | sim fold <udid> --status
      remote run [--host NAME] [--pull PATH]... [--timeout SEC] -- <command...>
      remote ls [--refresh] | remote test [NAME] | remote rm NAME | remote enable|disable NAME
      remote add NAME HOST [--user USER] [--key PATH] [--port N] [--root DIR]
      mcp [--session <id>] [--tools kind,kind] [--role worker|coordinator] [--profile full|core] [--token T]
      skills [list | show <name> | export <dir>]
      agy-plugin [status | install [--cli <path>] | remove] [--dir <plugins folder>]
    """, code: args.isEmpty ? 2 : 2)
}
