import Foundation

public enum SpawnError: Error, CustomStringConvertible {
    case failed(String, Int32)
    public var description: String {
        switch self { case .failed(let what, let code): return "Could not start \(what): \(String(cString: strerror(code)))" }
    }
}

/// posix_spawn wrapper: maps explicit fds into the child, puts it in its own process group, and
/// closes every other descriptor (Foundation's Process cannot do the first and gives no control over the rest).
enum Spawn {
    struct Result { var pid: pid_t }

    /// `fdMap` entries are (parent fd, child fd). Child fds 0, 1, 2 default to /dev/null unless mapped.
    static func start(executable: String, arguments: [String], environment: [String: String],
                      cwd: String? = nil, fdMap: [(Int32, Int32)]) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        let mapped = Set(fdMap.map { $0.1 })
        for fd in Int32(0)...2 where !mapped.contains(fd) {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        // Source fds are first moved above 9 so a low source cannot be clobbered by an earlier dup2.
        var staged: [(Int32, Int32)] = []
        for (src, dst) in fdMap {
            let hi = fcntl(src, F_DUPFD_CLOEXEC, 10)
            if hi < 0 { throw SpawnError.failed(executable, errno) }
            staged.append((hi, dst))
        }
        defer { for (hi, _) in staged { close(hi) } }
        for (hi, dst) in staged { posix_spawn_file_actions_adddup2(&actions, hi, dst) }
        if let cwd { posix_spawn_file_actions_addchdir(&actions, cwd) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        if rc != 0 { throw SpawnError.failed(executable, rc) }
        return pid
    }

    /// Calls `handler` once when the process exits, after reaping it. Returns the wait status.
    static func onExit(pid: pid_t, handler: @escaping @Sendable (Int32) -> Void) {
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: DispatchQueue(label: "joiner.spawn.exit"))
        src.setEventHandler {
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            src.cancel()
            handler(status)
        }
        src.resume()
    }

    static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
}
