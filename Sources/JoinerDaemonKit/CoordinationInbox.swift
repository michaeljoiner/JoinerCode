import Foundation
import Darwin
import JoinerProtocol

// Claude Code's own cross-session inbox (checked against 2.1.312). Every interactive Claude binds a
// unix socket (`$TMPDIR/cc-socks/<pid>.sock` or `/tmp/cc-socks-<uid>/<pid>.sock`, also exported to its
// children as CLAUDE_CODE_MESSAGING_SOCKET) and records it in its session registry,
// `<config dir>/sessions/<pid>.json` (`pid`, `sessionId`, `messagingSocketPath`). Peers authenticate
// with the `peerToken` in `<config dir>/sessions/<pid>.<hash>.key`; on macOS the auth line is optional.
// The wire is newline-delimited JSON:
//   {"type":"auth","token":"<peerToken>"}
//   {"type":"user","message":{"role":"user","content":"..."},"priority":"next","from":"joinercode"}
// Claude queues the message as a prompt (priority now|next|later): it runs at once when idle and is
// folded into the turn at the next tool boundary when busy. That beats typing into the PTY, so peer
// messages and digests to Claude sessions go this way; any failure falls back to `deliver`.
//
// Since 2.1.224 this is documented (code.claude.com/docs/en/cross-session-messaging, "The session's
// inbox socket"): Claude exports the socket path and a per-session token to every hook as
// CLAUDE_CODE_MESSAGING_SOCKET and CLAUDE_CODE_MESSAGING_TOKEN. `joiner hook` passes both up in its
// header line, so the daemon learns the address straight from the session without reading Claude's
// registry files; the registry stays as the fallback for older Claude versions. The address lives in
// memory only: never in state.json, never in a log line.
// Inbound controls: a session that bypasses permission prompts holds a message from a sender that
// doesn't attest its mode (joinerd doesn't), so the settings JoinerCode writes for each Claude
// session set `crossSessionInbound: "accept"` (HarnessRegistry.claudeSettings).

struct ClaudeInboxAddress: Sendable, Equatable, CustomStringConvertible {
    enum Source: Sendable { case hook, registry }
    var socketPath: String
    var token: String?
    var pid: Int32
    var source: Source = .registry

    /// Never prints the token.
    var description: String { "ClaudeInboxAddress(\(socketPath), pid \(pid), \(source), token \(token == nil ? "none" : "set"))" }
}

enum ClaudeInbox {
    /// The inbox of the Claude process `pid`, from its registry entry in `configDir/sessions`. When
    /// `conversationID` is given the entry must be on that conversation.
    static func locate(configDir: String, pid: Int32, conversationID: String?) -> ClaudeInboxAddress? {
        let dir = NSString(string: configDir).expandingTildeInPath + "/sessions"
        guard let data = FileManager.default.contents(atPath: dir + "/\(pid).json"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let socket = obj["messagingSocketPath"] as? String, socket.hasPrefix("/") else { return nil }
        if let p = obj["pid"] as? Int, p != Int(pid) { return nil }
        if let want = conversationID, let have = obj["sessionId"] as? String, !have.isEmpty, have != want { return nil }
        return ClaudeInboxAddress(socketPath: socket, token: peerToken(dir: dir, pid: pid), pid: pid)
    }

    static func peerToken(dir: String, pid: Int32) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        for n in names where n.hasPrefix("\(pid).") && n.hasSuffix(".key") {
            guard let data = FileManager.default.contents(atPath: dir + "/" + n),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let token = obj["peerToken"] as? String, !token.isEmpty else { continue }
            return token
        }
        return nil
    }

    /// A token as Claude exports it: short, printable, no whitespace. Anything else is dropped.
    static func validToken(_ t: String) -> String? {
        guard !t.isEmpty, t.utf8.count <= 512, t.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else { return nil }
        return t
    }

    /// An absolute path to a unix socket (not a symlink) owned by this user, short enough to connect to.
    static func isOwnSocket(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return false }
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFSOCK && st.st_uid == getuid()
    }

    /// The bytes to write: an auth line when there is a token, then the message.
    static func frames(text: String, token: String?, from: String = "joinercode", priority: String = "next") -> Data {
        var out = Data()
        func line(_ obj: [String: Any]) {
            guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
            out.append(d); out.append(0x0A)
        }
        if let token { line(["type": "auth", "token": token]) }
        line(["type": "user", "message": ["role": "user", "content": text], "priority": priority,
              "from": from, "uuid": UUID().uuidString.lowercased()])
        return out
    }

    /// Connects, writes `data` and closes. Blocking (call off the daemon queue); false on any failure.
    static func send(_ data: Data, to path: String, timeout: TimeInterval = 2) -> Bool {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        // Non-blocking connect with a timeout: a stuck listener must not hold a thread.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return false }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { return false }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var sent = 0
        let written: Bool = data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return false }
            while sent < buf.count {
                let n = write(fd, base + sent, buf.count - sent)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        shutdown(fd, SHUT_WR)
        return written
    }
}

extension Daemon {
    /// Claude's config dir for a session: its account's, else the one joinerd's Claude sessions inherit.
    func claudeConfigDir(_ s: Session) -> String {
        s.accountID.flatMap { accounts[$0]?.configDir } ?? readable.defaultConfigDir ?? Self.inheritedClaudeConfigDir ?? "~/.claude"
    }

    /// Re-reads the session's inbox address (a new process after resume or restart, `/clear`). An
    /// address the session's own hook reported for its current process stays: it is the fresher one.
    func refreshClaudeInbox(_ s: Session) {
        if let a = coord.extras.claudeInbox[s.id], a.source == .hook, a.pid == s.pid { return }
        coord.extras.claudeInbox[s.id] = nil
        _ = claudeInboxAddress(s)
    }

    /// The messaging address a Claude session's hook reported (`"messaging":{"socket","token"}` in the
    /// hook header). Kept only when the session is a live Claude and the path is a socket this user owns.
    func noteClaudeMessaging(_ sid: SessionID, _ value: Any?) {
        guard let m = value as? [String: Any], let socket = m["socket"] as? String,
              let s = sessions[sid], s.harnessID == "claude", let pid = s.pid, pid > 0 else { return }
        let token = (m["token"] as? String).flatMap { ClaudeInbox.validToken($0) }
        if let a = coord.extras.claudeInbox[sid], a.source == .hook, a.pid == pid, a.socketPath == socket, a.token == token { return }
        guard ClaudeInbox.isOwnSocket(socket) else { return }
        coord.extras.claudeInbox[sid] = ClaudeInboxAddress(socketPath: socket, token: token, pid: pid, source: .hook)
    }

    func claudeInboxAddress(_ s: Session) -> ClaudeInboxAddress? {
        guard s.harnessID == "claude", let pid = s.pid, pid > 0 else { return nil }
        if let a = coord.extras.claudeInbox[s.id], a.pid == pid { return a }
        guard let a = ClaudeInbox.locate(configDir: claudeConfigDir(s), pid: pid, conversationID: status.conversationIDs[s.id]) else { return nil }
        coord.extras.claudeInbox[s.id] = a
        return a
    }

    /// Sends through Claude's inbox. Nil when the session has none (the caller delivers another way).
    /// The same per-sender limits as typed delivery apply. A failed send falls back to the queue that
    /// types when idle or rides along on the next hook.
    func deliverThroughClaudeInbox(_ text: String, to s: Session, from source: DeliverySource) -> DeliveryOutcome? {
        guard s.state != .exited, let l = live[s.id], !l.exited, let addr = claudeInboxAddress(s) else { return nil }
        let wrapped = DeliveryQueue.wrap(text, from: source)
        guard !wrapped.isEmpty else { return .failed("The message is empty.") }
        let now = Date()
        if let refusal = status.sessions[s.id, default: SessionStatusState()].delivery.admit(wrapped, from: source, now: now) {
            return refusal
        }
        let data = ClaudeInbox.frames(text: wrapped, token: addr.token)
        let sid = s.id
        let sendQueue = coord.extras.claudeInboxQueues[sid] ?? DispatchQueue(label: "joinerd.inbox.\(sid.prefix(8))", qos: .utility)
        coord.extras.claudeInboxQueues[sid] = sendQueue
        sendQueue.async { [weak self] in
            let ok = ClaudeInbox.send(data, to: addr.socketPath)
            guard let self, !ok else { return }
            self.queue.async {
                self.log("session \(sid): Claude inbox at \(addr.socketPath) refused the message; delivering through the terminal")
                if self.coord.extras.claudeInbox[sid] == addr { self.coord.extras.claudeInbox[sid] = nil }
                _ = self.status.sessions[sid, default: SessionStatusState()].delivery.enqueue(wrapped, from: source, now: Date())
                self.hookQueueChanged(sid)
                self.flushDelivery(sid)
            }
        }
        return .sentViaAPI
    }
}
