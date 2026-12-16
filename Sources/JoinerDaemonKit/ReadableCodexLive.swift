import Foundation
import Darwin
import Synchronization
import JoinerProtocol

// Codex live streaming. `codex app-server --listen unix://PATH` serves its threads over a WebSocket on a
// unix socket. The session's TUI (`codex --remote unix://PATH`) is one client; while a reader looks, the
// daemon is a second one: `thread/resume { threadId, excludeTurns: true }` subscribes it to the thread's
// item events (agent text token by token, command output line by line) without disturbing the TUI.
// Verified against codex-cli 0.157.1 (see the Reader notes). The SQLite history stays the source of
// history and the fallback.

// MARK: WebSocket framing (RFC 6455, client side)

enum CodexWebSocket {
    enum Frame: Equatable {
        case text(String)
        case ping([UInt8])
        case pong([UInt8])
        case close
    }

    /// One masked client frame.
    static func encode(opcode: UInt8, payload: [UInt8], maskKey: [UInt8]? = nil) -> [UInt8] {
        let key: [UInt8] = maskKey ?? (0..<4).map { _ in UInt8.random(in: 0...255) }
        var out: [UInt8] = [0x80 | opcode]
        let n = payload.count
        if n < 126 { out.append(0x80 | UInt8(n)) }
        else if n <= 0xFFFF { out += [0x80 | 126, UInt8(n >> 8), UInt8(n & 0xFF)] }
        else { out.append(0x80 | 127); for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(n) >> UInt64(s)) & 0xFF)) } }
        out += key
        for (i, b) in payload.enumerated() { out.append(b ^ key[i % 4]) }
        return out
    }

    static func text(_ s: String, maskKey: [UInt8]? = nil) -> [UInt8] { encode(opcode: 0x1, payload: Array(s.utf8), maskKey: maskKey) }

    /// Incremental decoder: feed bytes as they arrive, get whole messages (fragments joined).
    /// Uses an advancing head cursor so draining bursts of frames stays O(n) with zero per-frame memmove.
    struct Decoder {
        private var buffer: [UInt8] = []
        private var head = 0
        private var fragments: [UInt8] = []
        private var fragmentOpcode: UInt8?
        /// A frame past this size is a broken stream.
        static let maxPayload = 64 << 20
        private(set) var failed = false

        mutating func feed(_ bytes: [UInt8]) -> [Frame] {
            guard !failed else { return [] }
            if head == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
                head = 0
            }
            buffer.append(contentsOf: bytes)
            var frames: [Frame] = []
            var pos = head
            let count = buffer.count
            parsing: while count - pos >= 2 {
                let b0 = buffer[pos], b1 = buffer[pos + 1]
                let fin = b0 & 0x80 != 0, opcode = b0 & 0x0F, masked = b1 & 0x80 != 0
                var len = Int(b1 & 0x7F), hdr = 2
                if len == 126 {
                    guard count - pos >= 4 else { break parsing }
                    len = Int(buffer[pos + 2]) << 8 | Int(buffer[pos + 3]); hdr = 4
                } else if len == 127 {
                    guard count - pos >= 10 else { break parsing }
                    var v: UInt64 = 0
                    for i in 0..<8 { v = v << 8 | UInt64(buffer[pos + 2 + i]) }
                    guard v <= UInt64(Self.maxPayload) else { failed = true; break parsing }
                    len = Int(v); hdr = 10
                }
                let maskLen = masked ? 4 : 0
                guard count - pos >= hdr + maskLen + len else { break parsing }
                let payloadStart = pos + hdr + maskLen
                let payloadEnd = payloadStart + len
                var payload = Array(buffer[payloadStart..<payloadEnd])
                if masked {
                    let m0 = buffer[pos + hdr], m1 = buffer[pos + hdr + 1], m2 = buffer[pos + hdr + 2], m3 = buffer[pos + hdr + 3]
                    let mask = (m0, m1, m2, m3)
                    for i in payload.indices {
                        let k: UInt8
                        switch i & 3 {
                        case 0: k = mask.0
                        case 1: k = mask.1
                        case 2: k = mask.2
                        default: k = mask.3
                        }
                        payload[i] ^= k
                    }
                }
                pos = payloadEnd
                switch opcode {
                case 0x0:   // continuation
                    fragments.append(contentsOf: payload)
                    if fin, let op = fragmentOpcode {
                        if op == 0x1, let s = String(bytes: fragments, encoding: .utf8) { frames.append(.text(s)) }
                        fragments.removeAll(keepingCapacity: fragments.count <= 65_536); fragmentOpcode = nil
                    }
                case 0x1, 0x2:
                    if fin {
                        if opcode == 0x1, let s = String(bytes: payload, encoding: .utf8) { frames.append(.text(s)) }
                    } else { fragmentOpcode = opcode; fragments = payload }
                case 0x8: frames.append(.close)
                case 0x9: frames.append(.ping(payload))
                case 0xA: frames.append(.pong(payload))
                default: break
                }
            }
            head = pos
            if head == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
                head = 0
            } else if head >= buffer.count / 2 && head >= 4096 {
                buffer.removeFirst(head)
                head = 0
            }
            return frames
        }
    }
}

// MARK: Live overlay

/// Items the app-server is writing now, keyed by the item id the history rows use for the same item,
/// so a row replaces its live version when it lands. A value type: the source owns one and mutates it
/// on its queue.
struct CodexLiveOverlay {
    private struct Entry {
        var item: [String: Any]
        var started: Date
        var done: Bool
        /// Streamed text the item JSON doesn't carry yet (agent or plan text, reasoning, command output).
        var text = ""
        var reasoning = ""
        var output = ""
        /// Changes with every update, for `TurnCache`.
        var rev = CodexLiveOverlay.nextRev()
    }

    /// The turn last built for each entry, and from what: rebuilding a command's turn means scanning
    /// its whole output, and a page is built several times a second while it streams. A reference, so
    /// `turns` stays non-mutating; entry revisions are unique, so copies of an overlay can share it.
    private final class TurnCache {
        var byID: [String: (rev: Int, row: ReadableTurn?, running: Bool?, turn: ReadableTurn?)] = [:]
    }

    static let maxEntries = 200
    /// Streamed output and reasoning stop growing past this many bytes: a turn only shows their start
    /// (`ToolSummary.fill`, `ReadableThinking`), and this is more than that even in 4-byte characters.
    static let maxStreamed = 4 * ToolSummary.maxOutputChars
    /// Streamed agent text stops growing past this (a row with the whole text replaces it).
    static let maxText = 256 << 10
    private static let revs = Atomic<Int>(0)
    private static func nextRev() -> Int { revs.add(1, ordering: .relaxed).newValue }

    let threadID: String
    private var order: [String] = []
    private var entries: [String: Entry] = [:]
    private let cache = TurnCache()

    init(threadID: String) { self.threadID = threadID }

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }
    func holds(_ id: String) -> Bool { entries[id] != nil }

    /// True when a page would change.
    mutating func apply(method: String, params: [String: Any], now: Date = Date()) -> Bool {
        if let t = params["threadId"] as? String, t != threadID { return false }
        switch method {
        case "item/started", "item/completed":
            guard let item = params["item"] as? [String: Any], let id = item["id"] as? String, !id.isEmpty else { return false }
            let done = method == "item/completed"
            if var e = entries[id] {
                // The completed item is the whole truth; a started one only refreshes what we have.
                e.item = item
                if done { e.done = true; e.text = "" }
                e.rev = Self.nextRev()
                entries[id] = e
            } else {
                insert(id, Entry(item: item, started: now, done: done))
            }
            return true
        case "item/agentMessage/delta":
            return delta(params, type: "agentMessage") { e, d in Self.grow(&e.text, d, limit: Self.maxText) }
        case "item/plan/delta":
            return delta(params, type: "plan") { e, d in Self.grow(&e.text, d, limit: Self.maxText) }
        case "item/commandExecution/outputDelta":
            return delta(params, type: "commandExecution") { e, d in Self.grow(&e.output, d, limit: Self.maxStreamed) }
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            return delta(params, type: "reasoning") { e, d in Self.grow(&e.reasoning, d, limit: Self.maxStreamed) }
        case "turn/completed":
            // Nothing is writing any more: what is left is the database's to show.
            var any = false
            for id in order where entries[id]?.done == false { entries[id]?.done = true; entries[id]?.rev = Self.nextRev(); any = true }
            return any
        default:
            return false
        }
    }

    private mutating func delta(_ params: [String: Any], type: String, _ add: (inout Entry, String) -> Void) -> Bool {
        guard let id = params["itemId"] as? String, !id.isEmpty, let d = params["delta"] as? String, !d.isEmpty else { return false }
        if entries[id] == nil { insert(id, Entry(item: ["id": id, "type": type, "status": "inProgress"], started: Date(), done: false)) }
        // Taken out while it grows, so appending doesn't copy the text the dictionary still holds.
        guard var e = entries.removeValue(forKey: id) else { return false }
        add(&e, d)
        e.rev = Self.nextRev()
        entries[id] = e
        return true
    }

    private static func grow(_ s: inout String, _ d: String, limit: Int) {
        if s.utf8.count < limit { s += d }
    }

    private mutating func insert(_ id: String, _ e: Entry) {
        entries[id] = e
        order.append(id)
        if order.count > Self.maxEntries {
            for old in order.prefix(order.count - Self.maxEntries) { entries[old] = nil; cache.byID[old] = nil }
            order.removeFirst(order.count - Self.maxEntries)
        }
    }

    /// The live turns, oldest first. `row` gives the history row's turn for an id (and whether it is
    /// still running). A row that is complete wins; a live item with no turn yet (empty text) is skipped.
    func turns(row: (String) -> (ReadableTurn, Bool)?) -> [ReadableTurn] {
        order.compactMap { id in
            guard let e = entries[id] else { return nil }
            let fromRow = row(id)
            if let r = fromRow, !r.1 { return nil }
            if let c = cache.byID[id], c.rev == e.rev, c.row == fromRow?.0, c.running == fromRow?.1 { return c.turn }
            let t = build(id, e, fromRow)
            cache.byID[id] = (e.rev, fromRow?.0, fromRow?.1, t)
            return t
        }
    }

    private func build(_ id: String, _ e: Entry, _ fromRow: (ReadableTurn, Bool)?) -> ReadableTurn? {
        var item = e.item
        if !e.text.isEmpty { item["text"] = ((item["text"] as? String) ?? "") + e.text }
        let type = item["type"] as? String
        if type == "reasoning", !e.reasoning.isEmpty, ((item["summary"] as? [String]) ?? []).isEmpty {
            item["summary"] = [e.reasoning]
        }
        if !e.done, item["status"] == nil { item["status"] = "inProgress" }
        var turn: ReadableTurn?
        if type == "commandExecution", fromRow != nil, item["command"] == nil {
            turn = fromRow?.0   // joined mid-command: the row has the command, we have the output
        } else if let t = CodexThreadItems.turn(item, ordinal: 0, at: e.started, itemID: id)?.turn {
            turn = t
        }
        guard var t = turn else { return nil }
        if type == "commandExecution", !e.output.isEmpty, !e.done || (item["aggregatedOutput"] as? String ?? "").isEmpty {
            var call = t.call ?? ReadableToolCall()
            ToolSummary.fill(&call, tool: "Bash", output: e.output, extra: nil)
            t.call = call
        }
        if !e.done { t.streaming = true; t.at = fromRow?.0.at ?? t.at }
        return t
    }

    /// Drops items the database now holds complete.
    mutating func settle(rowDone: (String) -> Bool) {
        for id in order where rowDone(id) { entries[id] = nil; cache.byID[id] = nil }
        order.removeAll { entries[$0] == nil }
    }

    /// Forgets everything (a dropped connection: the database shows what happened). True if it held anything.
    @discardableResult
    mutating func finishAll() -> Bool {
        let had = !entries.isEmpty
        entries = [:]; order = []
        cache.byID = [:]
        return had
    }
}

// MARK: Client

/// A second client of one thread on a session's app-server. Queue-confined: every callback runs on `queue`.
/// Event driven: a read source on the socket, no timers.
final class CodexAppServerClient: @unchecked Sendable {
    let path: String
    let threadID: String
    private let queue: DispatchQueue
    var onNotification: ((String, [String: Any]) -> Void)?
    var onSubscribed: (() -> Void)?
    var onClose: (() -> Void)?

    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var handshake: [UInt8] = []
    private var upgraded = false
    private var decoder = CodexWebSocket.Decoder()
    private var stopped = false
    private var nextID = 3

    /// Noise the Reader doesn't use.
    static let optOut = ["thread/tokenUsage/updated", "account/rateLimits/updated", "turn/moderationMetadata"]

    init(path: String, threadID: String, queue: DispatchQueue) {
        self.path = path; self.threadID = threadID; self.queue = queue
    }

    func start() {
        queue.async { [self] in
            guard !stopped, fd < 0 else { return }
            guard connectSocket() else { return closed() }
            let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            s.setEventHandler { [weak self] in self?.readable() }
            source = s
            s.resume()
            let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            let req = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
            if !write(Array(req.utf8)) { closed() }
        }
    }

    /// Stops without calling `onClose`.
    func stop() {
        queue.async { [self] in
            stopped = true
            teardown()
        }
    }

    private func connectSocket() -> Bool {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { Darwin.close(s); return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }
            p[bytes.count] = 0
        }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // A wedged server fails a write after two seconds instead of holding the queue.
        var limit = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } == 0
        }
        guard ok else { Darwin.close(s); return false }
        fd = s
        return true
    }

    private func teardown() {
        source?.cancel(); source = nil
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    private func closed() {
        guard !stopped else { return }
        teardown()
        stopped = true
        onClose?()
    }

    /// Blocking write of a small message to a local socket.
    @discardableResult
    private func write(_ bytes: [UInt8]) -> Bool {
        guard fd >= 0 else { return false }
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; return false }
            sent += n
        }
        return true
    }

    private func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return }
        if !write(CodexWebSocket.text(s)) { closed() }
    }

    private func readable() {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &buf, buf.count, MSG_DONTWAIT)
        if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) { return closed() }
        guard n > 0 else { return }
        var bytes = Array(buf[0..<n])
        if !upgraded {
            handshake += bytes
            let end = Array("\r\n\r\n".utf8)
            guard let r = handshake.firstRange(of: end) else { return }
            let head = String(decoding: handshake[0..<r.lowerBound], as: UTF8.self)
            guard head.hasPrefix("HTTP/1.1 101") else { return closed() }
            upgraded = true
            bytes = Array(handshake[r.upperBound...])
            handshake = []
            send(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                  "params": ["clientInfo": ["name": "joinercode", "title": "JoinerCode", "version": "1"],
                             "capabilities": ["experimentalApi": true, "optOutNotificationMethods": Self.optOut]]])
        }
        for frame in decoder.feed(bytes) {
            switch frame {
            case .text(let s): handle(s)
            case .ping(let p): if !write(CodexWebSocket.encode(opcode: 0xA, payload: p)) { return closed() }
            case .pong: break
            case .close: return closed()
            }
        }
        if decoder.failed { closed() }
    }

    private func handle(_ text: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        if let method = obj["method"] as? String {
            // Server requests (approvals) carry an id: the TUI answers those, so we stay silent.
            let params = (obj["params"] as? [String: Any]) ?? [:]
            if obj["id"] == nil {
                let thread = (params["thread"] as? [String: Any])?["id"] as? String ?? params["threadId"] as? String
                if thread == threadID, !subscribed, !resuming, ready,
                   method == "thread/started" || method == "thread/status/changed" || method == "turn/started" {
                    // A thread with no rollout yet (the TUI's, before its first message) can't be resumed;
                    // the server's own broadcasts say when it can.
                    resume()
                }
                if method == "thread/closed", thread == threadID { subscribed = false }
                onNotification?(method, params)
            }
            return
        }
        guard let id = obj["id"] as? Int else { return }
        switch id {
        case 1:
            send(["jsonrpc": "2.0", "method": "initialized"])
            ready = true
            resume()
        case 2:
            resuming = false
            if obj["error"] == nil { subscribed = true; onSubscribed?() }
            // An error means the thread has no rollout yet: the next status broadcast retries.
        default: break
        }
    }

    private var subscribed = false
    private var resuming = false
    private var ready = false

    private func resume() {
        resuming = true
        send(["jsonrpc": "2.0", "id": 2, "method": "thread/resume", "params": ["threadId": threadID, "excludeTurns": true]])
    }
}

// MARK: Launch: TUI and app-server

/// Splits the argv the registry builds for `codex` into what a per-session `codex app-server` needs
/// and what the TUI keeps, so the TUI can run as `codex --remote unix://PATH ...`.
public enum CodexRemoteLaunch {
    /// Options whose next argument is their value, at the top level or under `resume`/`fork`.
    private static let valued: Set<String> = ["-c", "--config", "-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval",
                                              "-p", "--profile", "-i", "--image", "-C", "--cd", "--enable", "--disable",
                                              "--remote", "--remote-auth-token-env", "--local-provider"]

    /// `arguments` is the argv after the executable. The app-server gets every config override (`-c`,
    /// `--enable`, `--disable`, and `-m` as `-c model=`), because it is the process that runs the agent.
    /// The TUI keeps all of its own arguments and gains `--remote`, after `resume`/`fork` when it uses one.
    public static func rewrite(arguments: [String], socket: String) -> (tui: [String], server: [String]) {
        var server: [String] = []
        var i = 0
        var subcommand: Int?
        while i < arguments.count {
            let a = arguments[i]
            if a.hasPrefix("-") {
                let hasValue = valued.contains(a) && i + 1 < arguments.count
                let v = hasValue ? arguments[i + 1] : nil
                switch a {
                case "-c", "--config", "--enable", "--disable": if let v { server += [a, v] }
                case "-m", "--model": if let v { server += ["-c", "model=\(tomlString(v))"] }
                case "-p", "--profile": if let v { server += [a, v] }
                default: break
                }
                i += hasValue ? 2 : 1
            } else {
                if subcommand == nil, a == "resume" || a == "fork" { subcommand = i }
                break
            }
        }
        // Options after `resume <id>` (the registry puts its `-c`s anywhere): collect those too.
        if let s = subcommand {
            var j = s + 1
            while j < arguments.count {
                let a = arguments[j]
                if a.hasPrefix("-") {
                    let hasValue = valued.contains(a) && j + 1 < arguments.count
                    let v = hasValue ? arguments[j + 1] : nil
                    switch a {
                    case "-c", "--config", "--enable", "--disable": if let v { server += [a, v] }
                    case "-m", "--model": if let v { server += ["-c", "model=\(tomlString(v))"] }
                    default: break
                    }
                    j += hasValue ? 2 : 1
                } else { j += 1 }
            }
        }
        var tui = arguments
        let remote = ["--remote", "unix://\(socket)"]
        if let s = subcommand { tui.insert(contentsOf: remote, at: s + 1) } else { tui.insert(contentsOf: remote, at: 0) }
        return (tui, ["app-server", "--listen", "unix://\(socket)"] + server)
    }

    static func tomlString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The opt-in: the environment variable, or the `codexAppServer` default.
    public static var enabled: Bool {
        ProcessInfo.processInfo.environment["JOINER_CODEX_APP_SERVER"] == "1" || UserDefaults.standard.bool(forKey: "codexAppServer")
    }

    /// A socket path short enough for sockaddr_un (104 bytes), in a folder only this user can open:
    /// `<per-user temp dir>/jc`, else `/tmp/jc-<uid>`. The server's socket is made 0600 once it is up.
    public static func socketPath(id: String) -> String {
        let slug = String(id.filter { $0.isLetter || $0.isNumber }.prefix(8)).lowercased()
        let name = "/jc-cx-\(slug).sock"
        let dirs = [(NSTemporaryDirectory() as NSString).appendingPathComponent("jc"), "/tmp/jc-\(getuid())"]
        for dir in dirs where (dir + name).utf8.count < 100 && privateDirectory(dir) { return dir + name }
        return dirs[1] + name   // unusable: connecting fails and the TUI runs on its own
    }

    /// True when `path` is (or now is) a real directory owned by this user with mode 0700.
    static func privateDirectory(_ path: String) -> Bool {
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid() else { return false }
        if st.st_mode & 0o077 != 0 { return chmod(path, 0o700) == 0 }
        return true
    }
}

/// A per-session `codex app-server`. `start` returns once the socket accepts connections (a bounded
/// wait at launch, the only wait), `stop` ends the server and its children.
public final class CodexAppServerProcess: @unchecked Sendable {
    public let socket: String
    private let process = Process()
    private let lock = NSLock()
    private var running = false

    public init(executable: String, serverArguments: [String], environment: [String: String], cwd: String?, socket: String) {
        self.socket = socket
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = serverArguments
        process.environment = environment
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
    }

    /// False when the server didn't come up within `timeout`.
    public func start(timeout: TimeInterval = 6) -> Bool {
        lock.lock(); defer { lock.unlock() }
        unlink(socket)
        // Woken when the server exits, as well as by its socket's folder changing.
        let wake = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in wake.signal() }
        do { try process.run() } catch { return false }
        running = true
        let process = process
        if Self.waitForSocket(socket, timeout: timeout, wake: wake, alive: { process.isRunning }) {
            chmod(socket, 0o600)
            return true
        }
        terminate()
        return false
    }

    /// Waits until a unix socket at `path` accepts connections, up to `timeout`. Sleeps until its
    /// folder changes (the server binding the socket), `wake` is signalled, or the time is up; no
    /// polling. Only while the socket file exists but isn't listening yet (bind comes just before
    /// listen) does it try again after a short, growing wait. False as soon as `alive` says the
    /// server is gone.
    static func waitForSocket(_ path: String, timeout: TimeInterval, wake: DispatchSemaphore? = nil,
                              alive: () -> Bool = { true }) -> Bool {
        let deadline = DispatchTime.now() + timeout
        let signal = wake ?? DispatchSemaphore(value: 0)
        let fd = open((path as NSString).deletingLastPathComponent, O_EVTONLY)
        var watch: (any DispatchSourceFileSystemObject)?
        if fd >= 0 {
            let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .link, .rename, .delete],
                                                              queue: .global(qos: .utility))
            s.setEventHandler { signal.signal() }
            s.setCancelHandler { close(fd) }
            s.resume()
            watch = s
        }
        defer { watch?.cancel() }
        var retry = 0.005
        while true {
            if accepts(path) { return true }
            guard alive() else { return false }
            var st = stat()
            // Bound but not listening yet, or no folder to watch: try again after a short wait.
            let timed = lstat(path, &st) == 0 || watch == nil
            let until = timed ? min(deadline, .now() + retry) : deadline
            if timed { retry = min(retry * 2, 0.2) }
            if signal.wait(timeout: until) == .timedOut, DispatchTime.now() >= deadline { return accepts(path) }
        }
    }

    public func stop() { lock.lock(); defer { lock.unlock() }; terminate() }

    private func terminate() {
        guard running else { return }
        running = false
        if process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        unlink(socket)
    }

    static func accepts(_ path: String) -> Bool {
        let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { Darwin.close(s) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }
            p[bytes.count] = 0
        }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } == 0
        }
    }
}
