import Foundation

/// Last lines of a dev server's output. Written from a dispatch queue, read from the actor.
final class LogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var partial = ""
    private let limit = 500
    /// Longest line kept, and the most unterminated output held (progress bars print no newlines).
    static let maxLine = 4096
    static let maxPartial = 16 * 1024
    private var count = 0
    /// Called after each append, on the log queue. Set it before output starts.
    var onAppend: (@Sendable () -> Void)?

    func append(_ data: Data) {
        guard let s = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return }
        lock.lock()
        var parts = (partial + s).components(separatedBy: "\n")
        partial = parts.removeLast()
        if partial.utf8.count > Self.maxPartial {
            parts.append(String(partial.suffix(Self.maxLine)))
            partial = ""
        }
        lines.append(contentsOf: parts.map { line in
            let t = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            return t.utf8.count > Self.maxLine ? String(t.prefix(Self.maxLine)) : t
        })
        if lines.count > limit { lines.removeFirst(lines.count - limit) }
        count += 1
        lock.unlock()
        onAppend?()
    }

    /// Bumped by every append, so a reader can skip rescanning unchanged output.
    var revision: Int { lock.withLock { count } }

    var partialBytes: Int { lock.withLock { partial.utf8.count } }

    func tail(_ n: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        let all = partial.isEmpty ? lines : lines + [partial]
        return Array(all.suffix(max(1, n)))
    }

    var joined: String { tail(limit).joined(separator: "\n") }
}

/// Wakes one waiter: a fire with nobody waiting is kept for the next wait.
final class WakeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        lock.lock()
        if let w = waiter { waiter = nil; lock.unlock(); w.resume() } else { pending = true; lock.unlock() }
    }

    /// Returns at the next fire (at once if one came since the last wait), after `timeout`, or on cancellation.
    func wait(timeout: Duration) async {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { self?.fire() }
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if pending { pending = false; lock.unlock(); c.resume() } else { waiter = c; lock.unlock() }
            }
        } onCancel: { [weak self] in
            self?.fire()
        }
    }
}

public struct PreviewStatus: Sendable {
    public var name: String
    public var running: Bool
    public var url: URL?
    public var command: String
    public var detected: Bool
    public var pid: Int?
}

public enum PreviewError: Error, CustomStringConvertible {
    case noConfig(String)
    case unknown(String, [String])
    case notRunning(String)
    case startFailed(String, String)

    public var description: String {
        switch self {
        case .noConfig(let ws): return "No dev server found in \(ws). Add .claude/launch.json with a configurations list, or a package.json with a dev or start script."
        case .unknown(let n, let known): return "No preview named '\(n)'. Known: \(known.joined(separator: ", "))."
        case .notRunning(let n): return "Preview '\(n)' is not running. Call preview_start first."
        case .startFailed(let n, let log): return "Preview '\(n)' did not become ready.\n\(log)"
        }
    }
}

/// Dev servers started on behalf of agents. Each has owners, the sessions that started or verified
/// it: it stops when the last owner's session ends, or after `idleLimit` without a preview call.
/// Pids and process start times are kept in `stateFile`, so a daemon that crashed can reap the
/// servers it left behind when it starts again.
public actor DevServerManager {
    public static let shared = DevServerManager(stateFile: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/JoinerCode/preview-servers.json"))

    private struct Running {
        var config: LaunchConfiguration
        var workspace: String
        var pid: pid_t
        var startTime: Int64?
        var url: URL
        var log: LogBuffer
        var owners: Set<String>
        var lastUsed: ContinuousClock.Instant
    }
    /// What the state file holds per server.
    struct Persisted: Codable, Equatable {
        var workspace: String
        var name: String
        var pid: Int32
        var startTime: Int64
    }
    private var running: [String: Running] = [:]
    /// Starts in flight: a second caller shares the first one's wait instead of seeing "ready" early.
    private var starting: [String: Task<PreviewStatus, Error>] = [:]
    private let stateFile: URL?
    private let idleLimit: Duration
    private var idleTask: Task<Void, Never>?
    private var reaped = false

    public init(stateFile: URL? = nil, idleLimit: Duration = .seconds(3600)) {
        self.stateFile = stateFile
        self.idleLimit = idleLimit
    }

    private func key(_ ws: String, _ name: String) -> String { ws + "\u{0}" + name }

    public func configurations(workspace: String) -> [LaunchConfiguration] { LaunchConfigLoader.load(workspace: workspace) }

    public func list(workspace: String) async -> [PreviewStatus] {
        await reapOnce()
        return LaunchConfigLoader.load(workspace: workspace).map { c in
            let r = running[key(workspace, c.name)]
            let alive = r.map { Spawn.isAlive($0.pid) } ?? false
            return PreviewStatus(name: c.name, running: alive, url: alive ? r?.url : nil, command: c.displayCommand,
                                 detected: c.detected, pid: alive ? r.map { Int($0.pid) } : nil)
        }
    }

    /// Sessions that own the server, for tests and the pane.
    public func owners(workspace: String, name: String) -> Set<String> { running[key(workspace, name)]?.owners ?? [] }

    /// Tracks an already started process as `name`'s server, as `launch` does once the port opens
    /// (for tests, which must not start a real dev server).
    func track(workspace: String, name: String, pid: pid_t, owner: String) {
        let config = LaunchConfiguration(name: name, runtimeExecutable: "", runtimeArgs: [], port: 0, cwd: workspace,
                                         env: [:], autoPort: false, url: nil, detected: false)
        running[key(workspace, name)] = Running(config: config, workspace: workspace, pid: pid, startTime: Self.startTime(of: pid),
                                                url: URL(fileURLWithPath: "/"), log: LogBuffer(), owners: [owner], lastUsed: .now)
        persist()
        armIdle()
    }

    private func resolve(workspace: String, name: String?) throws -> LaunchConfiguration {
        let configs = LaunchConfigLoader.load(workspace: workspace)
        guard !configs.isEmpty else { throw PreviewError.noConfig(workspace) }
        guard let name, !name.isEmpty else { return configs[0] }
        guard let c = configs.first(where: { $0.name == name }) else { throw PreviewError.unknown(name, configs.map(\.name)) }
        return c
    }

    private func status(_ r: Running) -> PreviewStatus {
        PreviewStatus(name: r.config.name, running: true, url: r.url, command: r.config.displayCommand, detected: r.config.detected, pid: Int(r.pid))
    }

    private func adopt(_ k: String, owner: String) {
        running[k]?.owners.insert(owner)
        running[k]?.lastUsed = .now
        armIdle()
    }

    /// Starts the server (or returns the one already running) and waits until its port accepts
    /// connections. `owner` is the calling session; nil counts as a shared "default" owner that only
    /// the idle limit ends.
    public func start(workspace: String, name: String?, owner: String? = nil, readyTimeout: Duration = .seconds(60)) async throws -> PreviewStatus {
        await reapOnce()
        let config = try resolve(workspace: workspace, name: name)
        let k = key(workspace, config.name)
        let who = owner ?? "default"
        if let t = starting[k] {
            let s = try await t.value
            adopt(k, owner: who)
            return s
        }
        if let r = running[k] {
            if Spawn.isAlive(r.pid) { adopt(k, owner: who); return status(r) }
            running.removeValue(forKey: k)
        }
        let t = Task { try await self.launch(config, workspace: workspace, key: k, owner: who, readyTimeout: readyTimeout) }
        starting[k] = t
        do {
            let s = try await t.value
            if starting[k] == t { starting.removeValue(forKey: k) }
            adopt(k, owner: who)
            return s
        } catch {
            if starting[k] == t { starting.removeValue(forKey: k) }
            throw error
        }
    }

    private func launch(_ config: LaunchConfiguration, workspace: String, key k: String, owner: String,
                        readyTimeout: Duration) async throws -> PreviewStatus {
        var port = config.port
        var args = config.runtimeArgs
        if Self.canConnect(port: port) {
            guard config.autoPort else { throw PreviewError.startFailed(config.name, "Port \(port) is already in use. Set autoPort in launch.json or stop the other server.") }
            let free = Self.freePort()
            args = Self.replacingPort(in: args, old: port, new: free)
            port = free
        }
        var env = ProcessInfo.processInfo.environment
        let extraPath = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.volta/bin", NSHomeDirectory() + "/.bun/bin"]
        env["PATH"] = (extraPath + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        env["BROWSER"] = "none"
        env["PORT"] = "\(port)"
        for (kk, v) in config.env { env[kk] = (kk == "PORT" && port != config.port) ? "\(port)" : v }

        let command = ([config.runtimeExecutable] + args).map(Self.shellQuote).joined(separator: " ")
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw PreviewError.startFailed(config.name, "pipe failed") }
        let log = LogBuffer()
        let wake = WakeSignal()
        log.onAppend = { wake.fire() }
        let readFD = fds[0]
        let src = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: DispatchQueue(label: "joiner.preview.log"))
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            let n = read(readFD, &buf, buf.count)
            if n > 0 { log.append(Data(buf[0..<n])) } else if n == 0 || errno != EINTR { src.cancel() }
        }
        src.setCancelHandler { close(readFD) }
        src.resume()
        let pid: pid_t
        do {
            pid = try Spawn.start(executable: "/bin/zsh", arguments: ["-lc", "exec " + command], environment: env,
                                  cwd: config.cwd, fdMap: [(fds[1], 1), (fds[1], 2)])
        } catch {
            close(fds[1]); src.cancel()
            throw PreviewError.startFailed(config.name, "\(error)")
        }
        close(fds[1])
        Spawn.onExit(pid: pid) { _ in src.cancel(); wake.fire() }
        running[k] = Running(config: config, workspace: workspace, pid: pid, startTime: Self.startTime(of: pid),
                             url: Self.previewURL(configured: config.url, port: port, configuredPort: config.port),
                             log: log, owners: [owner], lastUsed: .now)
        persist()

        // Woken by output and by exit; a server that printed before it listened is caught by the slow fallback.
        let deadline = ContinuousClock.now.advanced(by: readyTimeout)
        var seen = -1
        while ContinuousClock.now < deadline {
            if Task.isCancelled { break }
            if !Spawn.isAlive(pid) {
                running.removeValue(forKey: k)
                persist()
                throw PreviewError.startFailed(config.name, "The process exited.\n" + log.tail(30).joined(separator: "\n"))
            }
            let rev = log.revision
            if rev != seen {
                seen = rev
                if let p = LaunchConfigLoader.loggedPort(inLog: log.tail(60).joined(separator: "\n"), expected: port) { port = p }
            }
            if Self.canConnect(port: port) {
                let url = Self.previewURL(configured: config.url, port: port, configuredPort: config.port)
                running[k]?.url = url
                return PreviewStatus(name: config.name, running: true, url: url, command: config.displayCommand, detected: config.detected, pid: Int(pid))
            }
            await wake.wait(timeout: min(.seconds(2), deadline - ContinuousClock.now))
        }
        await Self.stopProcess(pid)
        running.removeValue(forKey: k)
        persist()
        if Task.isCancelled { throw CancellationError() }
        throw PreviewError.startFailed(config.name, "Timed out waiting for port \(port).\n" + log.tail(30).joined(separator: "\n"))
    }

    /// The URL to open: launch.json's `url` with the port the server really took, else localhost.
    static func previewURL(configured: String?, port: Int, configuredPort: Int) -> URL {
        let local = URL(string: "http://localhost:\(port)") ?? URL(fileURLWithPath: "/")
        guard let configured, var c = URLComponents(string: configured), c.host != nil else { return local }
        if port != configuredPort, c.port == nil || c.port == configuredPort { c.port = port }
        return c.url ?? local
    }

    public func stop(workspace: String, name: String) async throws {
        let k = key(workspace, name)
        guard let r = running.removeValue(forKey: k) else { throw PreviewError.notRunning(name) }
        persist()
        await Self.stopProcess(r.pid)
    }

    public func stopAll() async {
        let all = running
        running.removeAll()
        idleTask?.cancel(); idleTask = nil
        persist()
        for (_, r) in all { await Self.stopProcess(r.pid) }
    }

    /// A session ended: it no longer owns any server, and servers left with no owner stop.
    /// The daemon's tool router calls it through `BrowserEngine.endSession`.
    public func sessionEnded(_ session: String) async {
        var orphaned: [pid_t] = []
        for (k, r) in running where r.owners.contains(session) {
            running[k]?.owners.remove(session)
            if running[k]?.owners.isEmpty == true {
                running.removeValue(forKey: k)
                orphaned.append(r.pid)
            }
        }
        guard !orphaned.isEmpty else { return }
        persist()
        armIdle()
        for pid in orphaned { await Self.stopProcess(pid) }
    }

    public func logs(workspace: String, name: String, tail: Int) throws -> String {
        let k = key(workspace, name)
        guard let r = running[k] else { throw PreviewError.notRunning(name) }
        running[k]?.lastUsed = .now
        armIdle()
        return r.log.tail(tail).joined(separator: "\n")
    }

    public func url(workspace: String, name: String?) -> URL? {
        guard let c = try? resolve(workspace: workspace, name: name) else { return nil }
        return running[key(workspace, c.name)]?.url
    }

    // MARK: idle stop

    /// One timer, armed only while servers run: it fires when the least recently used one expires.
    private func armIdle() {
        idleTask?.cancel()
        guard let oldest = running.values.map(\.lastUsed).min() else { idleTask = nil; return }
        let fire = oldest.advanced(by: idleLimit)
        idleTask = Task { [weak self] in
            try? await Task.sleep(until: fire, clock: .continuous)
            if Task.isCancelled { return }
            await self?.sweepIdle()
        }
    }

    private func sweepIdle() async {
        let limit = idleLimit
        let expired = running.filter { $0.value.lastUsed.advanced(by: limit) <= .now }
        for k in expired.keys { running.removeValue(forKey: k) }
        if !expired.isEmpty { persist() }
        armIdle()
        for (_, r) in expired { await Self.stopProcess(r.pid) }
    }

    // MARK: orphans

    private func persist() {
        guard let stateFile else { return }
        let entries = running.values.compactMap { r in
            r.startTime.map { Persisted(workspace: r.workspace, name: r.config.name, pid: r.pid, startTime: $0) }
        }.sorted { $0.pid < $1.pid }
        if entries.isEmpty { try? FileManager.default.removeItem(at: stateFile); return }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: stateFile, options: .atomic)
    }

    private func reapOnce() async {
        guard !reaped else { return }
        _ = await reapOrphans()
    }

    /// Stops dev servers a previous daemon started and never stopped (it crashed or was killed). A pid
    /// is only signalled when its process start time still matches, so a reused pid is left alone.
    /// The daemon may call this at startup; the first preview call runs it otherwise. Returns how many
    /// servers it stopped.
    @discardableResult
    public func reapOrphans() async -> Int {
        reaped = true
        guard let stateFile, let data = try? Data(contentsOf: stateFile),
              let entries = try? JSONDecoder().decode([Persisted].self, from: data) else { return 0 }
        let mine = Set(running.values.map(\.pid))
        var stopped = 0
        for e in entries where !mine.contains(e.pid) {
            guard Spawn.isAlive(e.pid), Self.startTime(of: e.pid) == e.startTime else { continue }
            await Self.stopProcess(e.pid)
            stopped += 1
        }
        persist()
        return stopped
    }

    /// The process's start time in microseconds, from the kernel.
    static func startTime(of pid: pid_t) -> Int64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        return Int64(tv.tv_sec) * 1_000_000 + Int64(tv.tv_usec)
    }

    /// SIGTERM to the server's process group, SIGKILL if it is still there after 3 s. Waits on the
    /// kernel's exit event, not a poll.
    static func stopProcess(_ pid: pid_t) async {
        killpg(pid, SIGTERM)
        if await !waitForExit(pid, timeout: .seconds(3)) {
            killpg(pid, SIGKILL)
            _ = await waitForExit(pid, timeout: .seconds(2))
        }
    }

    static func waitForExit(_ pid: pid_t, timeout: Duration) async -> Bool {
        if !Spawn.isAlive(pid) { return true }
        let box = ContinuationBox<Void>(oneShot: true)
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        src.setEventHandler { box.resumeAll(with: ()) }
        src.resume()
        defer { src.cancel() }
        // It may have gone before the source was armed.
        if !Spawn.isAlive(pid) { return true }
        if await ChromeHost.wait(box, timeout: timeout) { return true }
        return !Spawn.isAlive(pid)
    }

    // MARK: helpers

    static func shellQuote(_ s: String) -> String {
        if s.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func replacingPort(in args: [String], old: Int, new: Int) -> [String] {
        var out = args
        for (i, a) in out.enumerated() {
            if a == "--port" || a == "-p", i + 1 < out.count { out[i + 1] = "\(new)" }
            else if a == "--port=\(old)" { out[i] = "--port=\(new)" }
        }
        return out
    }

    static func canConnect(port: Int) -> Bool {
        for (family, addrString) in [(AF_INET, "127.0.0.1"), (AF_INET6, "::1")] {
            let fd = socket(Int32(family), SOCK_STREAM, 0)
            if fd < 0 { continue }
            defer { close(fd) }
            var ok = false
            if family == AF_INET {
                var a = sockaddr_in()
                a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
                a.sin_port = UInt16(port).bigEndian
                inet_pton(AF_INET, addrString, &a.sin_addr)
                ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
            } else {
                var a = sockaddr_in6()
                a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6)
                a.sin6_port = UInt16(port).bigEndian
                inet_pton(AF_INET6, addrString, &a.sin6_addr)
                ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 } }
            }
            if ok { return true }
        }
        return false
    }

    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return Int(UInt16(bigEndian: a.sin_port))
    }
}
