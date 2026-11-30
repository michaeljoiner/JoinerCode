import Foundation
import Darwin

public struct ChildProcessSpec: Sendable {
    /// Absolute path. No PATH search.
    public var executable: String
    public var arguments: [String]
    /// nil inherits the parent's environment.
    public var environment: [String: String]?
    public var currentDirectory: String?
    /// nil: the child reads /dev/null.
    public var stdin: Data?
    public var timeout: Duration?
    /// Bytes kept per stream. Keeps the first and last half, drops the middle.
    public var outputLimit: Int
    /// false when the caller only wants `onOutput`.
    public var collectOutput: Bool
    /// SIGTERM to SIGKILL.
    public var killGrace: Duration
    /// How long to wait for EOF on the pipes after the child exits.
    public var pipeGrace: Duration

    public init(executable: String, arguments: [String] = [], environment: [String: String]? = nil,
                currentDirectory: String? = nil, stdin: Data? = nil, timeout: Duration? = nil,
                outputLimit: Int = JoinerProcess.defaultOutputLimit, collectOutput: Bool = true,
                killGrace: Duration = .seconds(2), pipeGrace: Duration = .milliseconds(500)) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.stdin = stdin
        self.timeout = timeout
        self.outputLimit = outputLimit
        self.collectOutput = collectOutput
        self.killGrace = killGrace
        self.pipeGrace = pipeGrace
    }
}

public struct ChildProcessResult: Sendable {
    /// Exit status; 128 + signal when killed by a signal; -1 when it never started.
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool
    public var cancelled: Bool
    /// Bytes dropped by `outputLimit`, both streams.
    public var truncatedBytes: Int
    /// Set when `exitCode == -1`.
    public var launchError: String?

    public init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false,
                cancelled: Bool = false, truncatedBytes: Int = 0, launchError: String? = nil) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.cancelled = cancelled
        self.truncatedBytes = truncatedBytes
        self.launchError = launchError
    }

    public var succeeded: Bool { exitCode == 0 && !timedOut && !cancelled }
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

public struct ChildProcessLaunchError: Error, CustomStringConvertible, Sendable {
    public var executable: String
    public var code: Int32
    public var description: String { "Could not start \(executable): \(String(cString: strerror(code)))" }
}

public enum ChildProcess {
    /// Runs to completion. Honors Task cancellation (kills the group).
    public static func run(_ spec: ChildProcessSpec) async -> ChildProcessResult {
        let handle: ChildProcessHandle
        do { handle = try start(spec) } catch { return launchFailure(error) }
        return await withTaskCancellationHandler {
            await handle.wait()
        } onCancel: {
            handle.cancel()
        }
    }

    /// For callers with no async context (startup code). Never call from the cooperative pool.
    public static func runBlocking(_ spec: ChildProcessSpec) -> ChildProcessResult {
        let handle: ChildProcessHandle
        do { handle = try start(spec) } catch { return launchFailure(error) }
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        handle.core.onComplete { result in
            box.value = result
            done.signal()
        }
        done.wait()
        return box.value ?? ChildProcessResult(exitCode: -1, launchError: "No result")
    }

    /// Long-lived children (log streams, recordings, emulators). onOutput is called off the main thread, in order per stream.
    public static func start(_ spec: ChildProcessSpec,
                             onOutput: (@Sendable (_ chunk: Data, _ isStdout: Bool) -> Void)? = nil) throws -> ChildProcessHandle {
        let core = try ChildProcessCore.launch(spec, onOutput: onOutput)
        return ChildProcessHandle(core: core)
    }

    private static func launchFailure(_ error: Error) -> ChildProcessResult {
        ChildProcessResult(exitCode: -1, launchError: String(describing: error))
    }
}

/// Written once on the core's queue before the semaphore is signalled, read after the wait.
private final class ResultBox: @unchecked Sendable {
    var value: ChildProcessResult?
}

public final class ChildProcessHandle: Sendable {
    public let pid: Int32
    let core: ChildProcessCore

    init(core: ChildProcessCore) {
        self.core = core
        self.pid = core.pid
    }

    /// True until the child has been reaped.
    public var isRunning: Bool { core.isRunning }
    public func wait() async -> ChildProcessResult { await core.wait() }
    /// SIGINT to the group.
    public func interrupt() { core.signalGroup(SIGINT) }
    /// SIGTERM to the group, SIGKILL after killGrace.
    public func terminate() { core.beginKill(reason: .terminate) }
    func cancel() { core.beginKill(reason: .cancel) }
}

// MARK: - Implementation

/// All mutable state is confined to `q`.
final class ChildProcessCore: @unchecked Sendable {
    enum KillReason { case timeout, cancel, terminate }

    let pid: pid_t
    private let spec: ChildProcessSpec
    private let q: DispatchQueue
    private let callbackQueue: DispatchQueue?
    private let onOutput: (@Sendable (Data, Bool) -> Void)?

    private var out: Capture
    private var err: Capture
    private var readers: [Int32: DispatchSourceRead] = [:]
    private var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)
    private var stdinSource: DispatchSourceWrite?
    private var stdinData = Data()
    private var stdinOffset = 0
    private var processSource: DispatchSourceProcess?
    private var exitStatus: Int32?
    private var statusLost = false
    private var timedOut = false
    private var cancelled = false
    private var killing = false
    private var timeoutTimer: DispatchSourceTimer?
    private var graceTimer: DispatchSourceTimer?
    private var fallbackTimer: DispatchSourceTimer?
    private var killTimer: DispatchSourceTimer?
    private var result: ChildProcessResult?
    private var waiters: [CheckedContinuation<ChildProcessResult, Never>] = []
    private var completions: [@Sendable (ChildProcessResult) -> Void] = []

    private init(pid: pid_t, spec: ChildProcessSpec, onOutput: (@Sendable (Data, Bool) -> Void)?) {
        self.pid = pid
        self.spec = spec
        self.q = DispatchQueue(label: "joiner.process.\(pid)")
        self.callbackQueue = onOutput == nil ? nil : DispatchQueue(label: "joiner.process.\(pid).output")
        self.onOutput = onOutput
        self.out = Capture(limit: spec.outputLimit)
        self.err = Capture(limit: spec.outputLimit)
    }

    static func launch(_ spec: ChildProcessSpec, onOutput: (@Sendable (Data, Bool) -> Void)?) throws -> ChildProcessCore {
        var opened: [Int32] = []
        func closeAll() { for fd in opened { close(fd) } }
        func makePipe() throws -> (read: Int32, write: Int32) {
            var fds: [Int32] = [-1, -1]
            if pipe(&fds) != 0 { throw ChildProcessLaunchError(executable: spec.executable, code: errno) }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC); opened.append(fd) }
            return (fds[0], fds[1])
        }
        let outPipe: (read: Int32, write: Int32)
        let errPipe: (read: Int32, write: Int32)
        var inPipe: (read: Int32, write: Int32)?
        do {
            outPipe = try makePipe()
            errPipe = try makePipe()
            if spec.stdin != nil { inPipe = try makePipe() }
        } catch {
            closeAll()
            throw error
        }

        let pid: pid_t
        do {
            pid = try spawn(spec, stdin: inPipe?.read, stdout: outPipe.write, stderr: errPipe.write)
        } catch {
            closeAll()
            throw error
        }
        // Parent keeps only its ends.
        close(outPipe.write)
        close(errPipe.write)
        if let inPipe { close(inPipe.read) }

        let core = ChildProcessCore(pid: pid, spec: spec, onOutput: onOutput)
        core.q.sync {
            core.arm(stdout: outPipe.read, stderr: errPipe.read, stdin: inPipe?.write)
        }
        return core
    }

    private static func spawn(_ spec: ChildProcessSpec, stdin: Int32?, stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Move sources above 9 first so an earlier dup2 cannot clobber a low source fd.
        var staged: [Int32] = []
        defer { for fd in staged { close(fd) } }
        func stage(_ src: Int32, to dst: Int32) throws {
            let hi = fcntl(src, F_DUPFD_CLOEXEC, 10)
            if hi < 0 { throw ChildProcessLaunchError(executable: spec.executable, code: errno) }
            staged.append(hi)
            posix_spawn_file_actions_adddup2(&actions, hi, dst)
        }
        if let stdin { try stage(stdin, to: 0) } else { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) }
        try stage(stdout, to: 1)
        try stage(stderr, to: 2)
        if let cwd = spec.currentDirectory { posix_spawn_file_actions_addchdir(&actions, cwd) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                              | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attr, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        // The parent may ignore SIGPIPE; the child gets the default back.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attr, &defaults)

        let argv = ([spec.executable] + spec.arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let environment = spec.environment ?? ProcessInfo.processInfo.environment
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        let rc = posix_spawn(&pid, spec.executable, &actions, &attr, argv, envp)
        if rc != 0 { throw ChildProcessLaunchError(executable: spec.executable, code: rc) }
        return pid
    }

    // MARK: Setup (on q)

    private func arm(stdout: Int32, stderr: Int32, stdin: Int32?) {
        addReader(fd: stdout, isStdout: true)
        addReader(fd: stderr, isStdout: false)
        if let stdin, let data = spec.stdin { feed(stdin, data) }

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: q)
        source.setEventHandler { [self] in reap(blocking: true) }
        processSource = source
        source.resume()
        // The child may have exited before the source was armed.
        reap(blocking: false)

        if let timeout = spec.timeout, result == nil {
            timeoutTimer = after(timeout) { [self] in beginKillOnQueue(.timeout) }
        }
    }

    private func addReader(fd: Int32, isStdout: Bool) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
        source.setEventHandler { [self] in drain(fd: fd, isStdout: isStdout) }
        source.setCancelHandler { close(fd) }
        readers[fd] = source
        source.resume()
    }

    private func feed(_ fd: Int32, _ data: Data) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        if data.isEmpty { close(fd); return }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        stdinData = data
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: q)
        source.setEventHandler { [self] in writeStdin(fd) }
        source.setCancelHandler { close(fd) }
        stdinSource = source
        source.resume()
    }

    // MARK: Events (on q)

    private func writeStdin(_ fd: Int32) {
        while stdinOffset < stdinData.count {
            let n = stdinData.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return write(fd, base + stdinOffset, raw.count - stdinOffset)
            }
            if n > 0 { stdinOffset += n; continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN { return }
            break  // EPIPE or another error: the child stopped reading.
        }
        stdinSource?.cancel()
        stdinSource = nil
        stdinData = Data()
    }

    private func drain(fd: Int32, isStdout: Bool) {
        // Bounded per event so one chatty stream cannot starve the other or the exit handler.
        for _ in 0..<16 {
            let n = readBuffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                let chunk = Data(readBuffer[0..<n])
                if spec.collectOutput {
                    if isStdout { out.append(chunk) } else { err.append(chunk) }
                }
                if let onOutput, let callbackQueue {
                    callbackQueue.async { onOutput(chunk, isStdout) }
                }
                continue
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN { return }
            // EOF or a read error.
            readers.removeValue(forKey: fd)?.cancel()
            checkDone()
            return
        }
    }

    private func reap(blocking: Bool) {
        guard exitStatus == nil, !statusLost else { return }
        var status: Int32 = 0
        var r: pid_t
        repeat { r = waitpid(pid, &status, blocking ? 0 : WNOHANG) } while r < 0 && errno == EINTR
        if r == pid {
            exitStatus = status
        } else if r < 0 {
            statusLost = true  // ECHILD: reaped by someone else.
        } else {
            return  // Still running.
        }
        processSource?.cancel()
        processSource = nil
        checkDone()
        if result == nil, graceTimer == nil {
            graceTimer = after(spec.pipeGrace) { [self] in finish() }
        }
    }

    private func checkDone() {
        if (exitStatus != nil || statusLost) && readers.isEmpty { finish() }
    }

    private func finish() {
        guard result == nil else { return }
        timeoutTimer?.cancel(); timeoutTimer = nil
        graceTimer?.cancel(); graceTimer = nil
        fallbackTimer?.cancel(); fallbackTimer = nil
        // killTimer is left to fire: grandchildren in the group still get SIGKILL.
        for source in readers.values { source.cancel() }
        readers = [:]
        stdinSource?.cancel(); stdinSource = nil
        out.finish(); err.finish()

        var launchError: String?
        let code: Int32
        if let exitStatus {
            code = Self.decode(exitStatus)
        } else if statusLost {
            code = -1
            launchError = "Exit status lost: the child was reaped elsewhere"
        } else {
            code = 128 + SIGKILL  // Gave up after SIGKILL; the process source still reaps it later.
        }
        let r = ChildProcessResult(exitCode: code, stdout: out.data, stderr: err.data, timedOut: timedOut,
                                   cancelled: cancelled, truncatedBytes: out.dropped + err.dropped,
                                   launchError: launchError)
        result = r
        out = Capture(limit: 0); err = Capture(limit: 0)
        let waiters = self.waiters, completions = self.completions
        self.waiters = []; self.completions = []
        let deliver: @Sendable () -> Void = {
            for w in waiters { w.resume(returning: r) }
            for c in completions { c(r) }
        }
        // After any pending onOutput callbacks, so callers see all output before the result.
        if let callbackQueue { callbackQueue.async(execute: deliver) } else { deliver() }
    }

    // MARK: Public entry points

    var isRunning: Bool { q.sync { exitStatus == nil && !statusLost } }

    func wait() async -> ChildProcessResult {
        await withCheckedContinuation { (c: CheckedContinuation<ChildProcessResult, Never>) in
            q.async { [self] in
                if let result {
                    c.resume(returning: result)
                } else {
                    waiters.append(c)
                }
            }
        }
    }

    func onComplete(_ body: @escaping @Sendable (ChildProcessResult) -> Void) {
        q.async { [self] in
            if let result { body(result) } else { completions.append(body) }
        }
    }

    func signalGroup(_ sig: Int32) {
        q.async { [self] in
            guard result == nil else { return }
            killpg(pid, sig)
        }
    }

    func beginKill(reason: KillReason) {
        q.async { [self] in beginKillOnQueue(reason) }
    }

    private func beginKillOnQueue(_ reason: KillReason) {
        guard result == nil else { return }
        switch reason {
        case .timeout: if !killing { timedOut = true }
        case .cancel: if !killing { cancelled = true }
        case .terminate: break
        }
        guard !killing else { return }
        killing = true
        timeoutTimer?.cancel(); timeoutTimer = nil
        killpg(pid, SIGTERM)
        killTimer = after(spec.killGrace) { [self] in
            killpg(pid, SIGKILL)
            killTimer = nil
            if result == nil {
                // Return unconditionally once the group has had SIGKILL.
                fallbackTimer = after(spec.pipeGrace) { [self] in finish() }
            }
        }
    }

    // MARK: Helpers

    private func after(_ delay: Duration, _ body: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + Self.interval(delay))
        timer.setEventHandler {
            timer.cancel()
            body()
        }
        timer.resume()
        return timer
    }

    private static func interval(_ d: Duration) -> DispatchTimeInterval {
        let c = d.components
        let ns = Double(c.seconds) * 1e9 + Double(c.attoseconds) / 1e9
        return .nanoseconds(Int(min(max(ns, 0), Double(Int.max / 2))))
    }

    /// Decodes a waitpid status (WIFEXITED / WTERMSIG are macros Swift can't import).
    static func decode(_ status: Int32) -> Int32 {
        let low = status & 0x7f
        if low == 0 { return (status >> 8) & 0xff }
        if low != 0x7f { return 128 + low }
        return -1
    }
}

/// Keeps the first half and the last half of a stream, counting what falls in between.
struct Capture {
    let headLimit: Int
    let tailLimit: Int
    private(set) var head = Data()
    private var tail = Data()
    private(set) var dropped = 0

    init(limit: Int) {
        let limit = max(0, limit)
        headLimit = limit / 2
        tailLimit = limit - limit / 2
    }

    mutating func append(_ chunk: Data) {
        var rest = chunk[...]
        if head.count < headLimit {
            let n = min(headLimit - head.count, rest.count)
            head.append(rest.prefix(n))
            rest = rest.dropFirst(n)
        }
        guard !rest.isEmpty else { return }
        tail.append(rest)
        // Trim in batches so trimming stays cheap; tail never exceeds tailLimit + 64 KB or 2 x tailLimit.
        if tail.count > max(tailLimit * 2, tailLimit + 64 * 1024) { trim() }
    }

    mutating func finish() { trim() }

    private mutating func trim() {
        guard tail.count > tailLimit else { return }
        dropped += tail.count - tailLimit
        tail = Data(tail.suffix(tailLimit))
    }

    var data: Data { head + tail }
}
