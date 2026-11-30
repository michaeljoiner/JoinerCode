import Foundation
import Darwin
import JoinerCore

enum PTY {
    struct Spawned { var pid: pid_t; var master: Int32; var slave: Int32 }

    /// Opens a PTY pair and spawns `executable` as a new session leader with the slave as its controlling tty.
    /// posix_spawn only (no fork), so it is safe from a multithreaded process.
    static func spawn(executable: String, arguments: [String], environment: [String: String],
                      cwd: String, cols: Int, rows: Int) throws -> Spawned {
        var master: Int32 = -1, slave: Int32 = -1
        var ws = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            throw DaemonError.message("openpty failed: \(String(cString: strerror(errno)))")
        }
        var nameBuf = [CChar](repeating: 0, count: 128)
        guard ttyname_r(slave, &nameBuf, nameBuf.count) == 0 else {
            close(master); close(slave)
            throw DaemonError.message("ttyname_r failed")
        }
        let slavePath = String(decoding: nameBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)

        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        // Opened by the new session leader without O_NOCTTY, so it becomes the controlling terminal.
        posix_spawn_file_actions_addopen(&fa, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&fa, 0, 1)
        posix_spawn_file_actions_adddup2(&fa, 0, 2)
        posix_spawn_file_actions_addchdir(&fa, cwd)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let setsid: Int32 = 0x0400   // POSIX_SPAWN_SETSID
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK) | Int16(setsid)
        posix_spawnattr_setflags(&attr, flags)
        var defaults = sigset_t(); sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var mask = sigset_t(); sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attr, &mask)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &fa, &attr, argv, envp)
        guard rc == 0 else {
            close(master); close(slave)
            throw DaemonError.message("could not start \(executable): \(String(cString: strerror(rc)))")
        }
        UnixSocket.setNonBlocking(master)
        // The parent keeps the slave open until the child is reaped and drained: on Darwin, output
        // still queued when the last slave fd closes can be lost.
        return Spawned(pid: pid, master: master, slave: slave)
    }

    static func setWindowSize(_ fd: Int32, cols: Int, rows: Int) {
        var ws = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    static func windowSize(_ fd: Int32) -> (cols: Int, rows: Int)? {
        var ws = winsize()
        guard ioctl(fd, TIOCGWINSZ, &ws) == 0 else { return nil }
        return (Int(ws.ws_col), Int(ws.ws_row))
    }

    static func resolveExecutable(_ name: String, path: String) -> String {
        if name.contains("/") { return name }
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return name
    }
}

enum ProcessStats {
    /// Resident bytes summed over each root pid and all of its descendants.
    /// One `sysctl(KERN_PROC_ALL)` gives every process's parent, and the trees are walked from that:
    /// asking `proc_listchildpids` per node made the kernel scan the whole process table once per
    /// agent process (about 0.45 ms a tick for 14 agents, against 0.12 ms this way).
    static func residentBytes(roots: [pid_t]) -> [pid_t: UInt64] {
        let kids = childrenByParent()
        var result: [pid_t: UInt64] = [:]
        for root in roots where root > 0 {
            var total: UInt64 = 0
            var stack = [root]
            var seen = Set<pid_t>()
            while let p = stack.popLast() {
                guard seen.insert(p).inserted, seen.count <= 4096 else { continue }
                total += rss(p)
                stack.append(contentsOf: kids?[p] ?? children(of: p))
            }
            result[root] = total
        }
        return result
    }

    /// Every process's children, from one snapshot of the process table. Nil if the table can't be read
    /// (the walk then asks per process).
    static func childrenByParent() -> [pid_t: [pid_t]]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            size += size / 8   // room for processes started since
            var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
            let rc = procs.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
            if rc != 0 { if errno == ENOMEM { continue }; return nil }
            var kids: [pid_t: [pid_t]] = [:]
            for p in procs.prefix(size / MemoryLayout<kinfo_proc>.stride) where p.kp_proc.p_pid > 0 {
                kids[p.kp_eproc.e_ppid, default: []].append(p.kp_proc.p_pid)
            }
            return kids
        }
        return nil
    }

    /// Direct children of `pid`.
    static func children(of pid: pid_t) -> [pid_t] {
        var buf = [pid_t](repeating: 0, count: 64)
        while true {
            let n = Int(buf.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) })
            guard n > 0 else { return [] }
            // A full buffer may have cut the list short: grow and ask again.
            if n < buf.count || buf.count >= 8192 { return buf.prefix(min(n, buf.count)).filter { $0 > 0 } }
            buf = [pid_t](repeating: 0, count: buf.count * 4)
        }
    }

    private static func rss(_ pid: pid_t) -> UInt64 {
        var ru = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &ru) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return rc == 0 ? ru.ri_resident_size : 0
    }
}
