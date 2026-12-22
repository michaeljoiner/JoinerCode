#if os(macOS)
import Foundation
import Darwin
import JoinerProtocol

// Agents outlive the daemon. joinerd opens every agent's terminal and does all the reading and writing; the
// terminal keeper (`joiner __keeper <daemon socket>`) only holds a second copy of each terminal's two
// descriptors. A terminal hangs up on its program when the last descriptor closes, so while the keeper
// holds one, joinerd can stop, crash or be replaced without the agent noticing. The next joinerd asks
// for the descriptors back and carries on.
//
// The keeper never reads or writes a terminal. It sits in one poll() with no timer while a daemon is
// connected. It leaves when nothing is held and no daemon is connected; when no daemon has come for
// `orphanLimit` of awake time it ends the agents, which nobody could reach any more, and leaves too.
//
// Messages, both ways: 8 bytes (magic "JTK1", big-endian body length) and a JSON body. Descriptors travel with
// the 8 bytes (SCM_RIGHTS). Fields may be added; a reader ignores the ones it doesn't know.

/// One agent's terminal as the keeper knows it.
public struct KeptTerminal: Codable, Sendable, Equatable {
    public var sessionID: String
    public var pid: Int32
    /// The process's start time, so a pid the system has given to another program is never taken for the agent.
    public var startedAt: ProcessStart
    public init(sessionID: String, pid: Int32, startedAt: ProcessStart) {
        self.sessionID = sessionID; self.pid = pid; self.startedAt = startedAt
    }
}

/// When a process started, to the microsecond: with the pid, it names one process.
public struct ProcessStart: Codable, Sendable, Equatable {
    public var seconds: UInt64
    public var micros: UInt64
    public init(seconds: UInt64, micros: UInt64) { self.seconds = seconds; self.micros = micros }

    /// Nil when there is no such process, or it has exited and only waits to be reaped.
    public static func of(_ pid: pid_t) -> ProcessStart? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        return ProcessStart(seconds: info.pbi_start_tvsec, micros: info.pbi_start_tvusec)
    }
}

public struct KeeperMessage: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Daemon to keeper. `hello` starts a connection, `keep` carries two descriptors, `drop` forgets a
        /// terminal, `list` asks for the ids held (`fds`: with their descriptors).
        case hello, keep, drop, list
        /// Keeper to daemon: `count` first, then that many `terminal` messages.
        case count, terminal
    }
    public var kind: Kind
    public var version: Int?
    public var terminal: KeptTerminal?
    public var count: Int?
    public var fds: Bool?
    public init(_ kind: Kind, terminal: KeptTerminal? = nil, count: Int? = nil, fds: Bool? = nil) {
        self.kind = kind; self.version = KeeperWire.version
        self.terminal = terminal; self.count = count; self.fds = fds
    }
}

public enum KeeperWire {
    public static let version = 1
    static let magic: [UInt8] = Array("JTK1".utf8)
    static let maxBody = 64 * 1024

    public static func socketPath(daemonSocket: String) -> String { daemonSocket + ".keep" }
    static func lockPath(daemonSocket: String) -> String { daemonSocket + ".keep.lock" }

    /// Send and receive limits, so neither side can hang on the other.
    public static func setTimeouts(_ fd: Int32, seconds: Int) {
        var t = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// `cmsghdr` is 12 bytes and its data is 4-byte aligned on Darwin, so no padding is needed.
    private static let controlHeader = MemoryLayout<cmsghdr>.size

    public static func send(_ fd: Int32, _ message: KeeperMessage, fds: [Int32] = []) -> Bool {
        guard let body = try? JSONEncoder().encode(message), body.count <= maxBody else { return false }
        var head = magic
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { head.append(contentsOf: $0) }
        var control = [UInt8](repeating: 0, count: controlHeader + fds.count * 4)
        control.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: cmsghdr(cmsg_len: socklen_t(raw.count), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
            for (i, f) in fds.enumerated() { raw.storeBytes(of: f, toByteOffset: controlHeader + i * 4, as: Int32.self) }
        }
        let sent = head.withUnsafeMutableBytes { h in
            control.withUnsafeMutableBytes { c -> Int in
                var iov = iovec(iov_base: h.baseAddress, iov_len: h.count)
                return withUnsafeMutablePointer(to: &iov) { iov in
                    var msg = msghdr()
                    msg.msg_iov = iov; msg.msg_iovlen = 1
                    if !fds.isEmpty { msg.msg_control = c.baseAddress; msg.msg_controllen = socklen_t(c.count) }
                    while true {
                        let n = sendmsg(fd, &msg, 0)
                        if n < 0, errno == EINTR { continue }
                        return n
                    }
                }
            }
        }
        guard sent > 0 else { return false }
        return (sent == head.count || UnixSocket.writeAll(fd, Data(head[sent...]))) && UnixSocket.writeAll(fd, body)
    }

    /// The next message, or nil when the connection ended, timed out or made no sense. Received
    /// descriptors are the caller's to close.
    public static func receive(_ fd: Int32) -> (message: KeeperMessage, fds: [Int32])? {
        var head = [UInt8](repeating: 0, count: 8)
        var got = 0
        var fds: [Int32] = []
        func give() -> (message: KeeperMessage, fds: [Int32])? { for f in fds { close(f) }; return nil }
        while got < head.count {
            var control = [UInt8](repeating: 0, count: controlHeader + 8 * 4)
            var flags: Int32 = 0
            var controlLength = 0
            let n = head.withUnsafeMutableBytes { h in
                control.withUnsafeMutableBytes { c -> Int in
                    guard let base = h.baseAddress else { return -1 }
                    var iov = iovec(iov_base: base + got, iov_len: h.count - got)
                    return withUnsafeMutablePointer(to: &iov) { iov in
                        var msg = msghdr()
                        msg.msg_iov = iov; msg.msg_iovlen = 1
                        msg.msg_control = c.baseAddress; msg.msg_controllen = socklen_t(c.count)
                        let n = recvmsg(fd, &msg, 0)
                        flags = msg.msg_flags; controlLength = Int(msg.msg_controllen)
                        return n
                    }
                }
            }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return give() }
            got += n
            control.withUnsafeBytes { c in
                guard controlLength > controlHeader else { return }
                let h = c.loadUnaligned(as: cmsghdr.self)
                guard h.cmsg_level == SOL_SOCKET, h.cmsg_type == SCM_RIGHTS else { return }
                for at in stride(from: controlHeader, to: min(Int(h.cmsg_len), controlLength) - 3, by: 4) {
                    let f = c.loadUnaligned(fromByteOffset: at, as: Int32.self)
                    _ = fcntl(f, F_SETFD, FD_CLOEXEC)
                    fds.append(f)
                }
            }
            if flags & MSG_CTRUNC != 0 { return give() }
        }
        guard Array(head[0..<4]) == magic else { return give() }
        let length = head[4...].reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= maxBody else { return give() }
        var body = [UInt8](repeating: 0, count: length)
        var at = 0
        while at < length {
            let n = body.withUnsafeMutableBytes { raw in raw.baseAddress.map { read(fd, $0 + at, length - at) } ?? -1 }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return give() }
            at += n
        }
        guard let m = try? JSONDecoder().decode(KeeperMessage.self, from: Data(body)) else { return give() }
        return (m, fds)
    }
}

/// The keeper process: `run` returns when there is nothing left to do.
public final class TerminalKeeper {
    /// Awake time without a daemon after which the held agents are ended.
    public static let orphanLimit: TimeInterval = 30 * 60

    private let daemonSocket: String
    private let orphanLimit: TimeInterval
    private var daemon: Int32
    private var held: [String: (terminal: KeptTerminal, fds: [Int32])] = [:]

    /// `connection`: the socket the daemon that started this keeper talks on.
    public init(daemonSocket: String, connection: Int32, orphanLimit: TimeInterval = TerminalKeeper.orphanLimit) {
        self.daemonSocket = daemonSocket; self.daemon = connection; self.orphanLimit = orphanLimit
    }

    private static func awake() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    public func run() {
        // One keeper per daemon socket, for as long as this process lives.
        let lock = open(KeeperWire.lockPath(daemonSocket: daemonSocket), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }
        let path = KeeperWire.socketPath(daemonSocket: daemonSocket)
        unlink(path)
        guard let listener = Self.listen(path) else { return }
        defer { unlink(path); close(listener); close(lock) }
        KeeperWire.setTimeouts(daemon, seconds: 2)
        var alone: TimeInterval?
        while true {
            if daemon < 0 {
                if held.isEmpty { RestartGap.end(socket: daemonSocket); return }
                let since = alone ?? Self.awake()
                alone = since
                if Self.awake() - since >= orphanLimit { endOrphans(); return }
            } else { alone = nil }
            var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: daemon, events: Int16(POLLIN), revents: 0)]
            let wait = alone.map { Int32(max(1, min(orphanLimit - (Self.awake() - $0) + 0.05, 3600) * 1000)) } ?? -1
            guard poll(&fds, 2, wait) >= 0 else { if errno == EINTR { continue }; return }
            if daemon >= 0, fds[1].revents != 0 {
                if let (m, got) = KeeperWire.receive(daemon) { handle(m, got) } else { daemonLeft() }
            }
            if fds[0].revents != 0 { acceptDaemon(listener) }
        }
    }

    private static func listen(_ path: String) -> Int32? {
        guard var addr = try? UnixSocket.makeAddress(path: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        umask(0o077)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 4) == 0 else { close(fd); return nil }
        return fd
    }

    /// A new daemon says hello and takes the old one's place.
    private func acceptDaemon(_ listener: Int32) {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { close(fd); return }
        KeeperWire.setTimeouts(fd, seconds: 2)
        guard let (m, got) = KeeperWire.receive(fd) else { close(fd); return }
        for f in got { close(f) }
        guard m.kind == .hello, KeeperWire.send(fd, KeeperMessage(.hello)) else { close(fd); return }
        if daemon >= 0 { close(daemon) }
        daemon = fd
        RestartGap.end(socket: daemonSocket)
    }

    private func daemonLeft() {
        close(daemon); daemon = -1
        if !held.isEmpty { RestartGap.open(socket: daemonSocket) }
    }

    private func handle(_ m: KeeperMessage, _ got: [Int32]) {
        switch m.kind {
        case .keep:
            guard let t = m.terminal, got.count == 2 else { for f in got { close(f) }; return }
            forget(t.sessionID)
            held[t.sessionID] = (t, got)
            return
        case .drop:
            // By process, so a late drop of an old run never lets go of the session's new one.
            if let t = m.terminal, held[t.sessionID]?.terminal == t { forget(t.sessionID) }
        case .list:
            var ok = KeeperWire.send(daemon, KeeperMessage(.count, count: held.count))
            for h in held.values where ok {
                ok = KeeperWire.send(daemon, KeeperMessage(.terminal, terminal: h.terminal), fds: m.fds == true ? h.fds : [])
            }
            if !ok { daemonLeft() }
        case .hello, .count, .terminal: break
        }
        for f in got { close(f) }
    }

    private func forget(_ id: String) {
        guard let old = held.removeValue(forKey: id) else { return }
        for f in old.fds { close(f) }
    }

    private func endOrphans() {
        for h in held.values where ProcessStart.of(h.terminal.pid) == h.terminal.startedAt {
            kill(-h.terminal.pid, SIGTERM); kill(h.terminal.pid, SIGTERM)
        }
        for id in Array(held.keys) { forget(id) }   // and the hang-up
        RestartGap.end(socket: daemonSocket)
    }
}
#endif
