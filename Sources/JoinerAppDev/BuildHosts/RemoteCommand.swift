import Foundation
import Synchronization

/// Runs one local process for the build-host transport (ssh, rsync, tar) with live output.
///
/// Unlike `ChildProcess`, stdin can stay open for the life of the process: a remote job is killed when its
/// ssh session's stdin closes (`RemoteScripts.run`), so an open pipe here is what keeps it alive, and
/// closing it is how a cancel reaches the build Mac.
/// `@unchecked`: `Process` isn't Sendable; it is only touched at start, by `isRunning` and by kill(2) via the pid.
public final class RemoteCommand: @unchecked Sendable {
    public enum Input: Sendable {
        /// /dev/null.
        case none
        /// These bytes, then end of file.
        case data(Data)
        /// A pipe nobody writes to, closed by `closeInput()`, `cancel()` or the end of the process.
        case holdOpen
        /// `prefix` (scripts and arguments for a Windows host, a few KB), then `body`.
        case scripted(prefix: Data, body: Body)
    }

    /// What follows a `.scripted` prefix on stdin.
    public enum Body: Sendable {
        /// Nothing more, and stdin stays open until `closeInput()` (a lock holder, a running job).
        case hold
        case none
        case data(Data)
        /// A file streamed in 1 MB pieces (a tar archive).
        case file(URL)
    }

    public struct Result: Sendable {
        public var exitCode: Int32
        /// The last `tailLimit` bytes of each stream (whatever `onOutput` also saw).
        public var stdoutTail: Data
        public var stderrTail: Data
        public var cancelled: Bool
        public var stdoutText: String { String(decoding: stdoutTail, as: UTF8.self) }
        public var stderrText: String { String(decoding: stderrTail, as: UTF8.self) }
    }

    private struct State {
        var exit: Int32?
        var openStreams = 2
        var finished = false
        var cancelled = false
        var inputClosed = false
        var waiters: [CheckedContinuation<Result, Never>] = []
        var out = Data(), err = Data()
    }

    public var pid: Int32 { process.processIdentifier }
    private let process: Process
    private let input: FileHandle?
    /// `.data` input is closed by its writer thread, never from elsewhere (a close racing a write could
    /// send the bytes to whatever file reuses the descriptor).
    private let writerOwnsInput: Bool
    private let readers: [FileHandle]
    private let state: Mutex<State>
    private let tailLimit: Int
    private let onOutput: (@Sendable (Data, Bool) -> Void)?

    /// - Parameters:
    ///   - stdout: write stdout straight to this file instead of reading it (a tar archive).
    ///   - onOutput: each chunk as it arrives, `true` for stdout. Called off the main thread, in order per stream.
    public init(_ argv: [String], input: Input = .none, currentDirectory: String? = nil,
                environment: [String: String]? = nil, stdout: FileHandle? = nil, tailLimit: Int = 256 * 1024,
                onOutput: (@Sendable (Data, Bool) -> Void)? = nil) throws {
        guard let exe = argv.first else { throw BuildHostError("Nothing to run.") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = Array(argv.dropFirst())
        if let currentDirectory { p.currentDirectoryURL = URL(fileURLWithPath: currentDirectory) }
        if let environment { p.environment = environment }
        var writer: FileHandle?
        switch input {
        case .none: p.standardInput = FileHandle.nullDevice
        case .data, .holdOpen, .scripted:
            let pipe = Pipe()
            // A write after the child is gone must fail, not raise SIGPIPE in this process.
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            p.standardInput = pipe
            writer = pipe.fileHandleForWriting
        }
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = stdout ?? outPipe
        p.standardError = errPipe
        self.process = p
        self.input = writer
        switch input {
        case .data: writerOwnsInput = true
        case .scripted(_, let body): if case .hold = body { writerOwnsInput = false } else { writerOwnsInput = true }
        default: writerOwnsInput = false
        }
        readers = stdout == nil ? [outPipe.fileHandleForReading, errPipe.fileHandleForReading] : [errPipe.fileHandleForReading]
        self.tailLimit = tailLimit
        self.onOutput = onOutput
        self.state = Mutex(State(openStreams: stdout == nil ? 2 : 1))
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationReason == .uncaughtSignal ? 128 + proc.terminationStatus : proc.terminationStatus
            self?.exited(code)
        }
        if stdout == nil { read(outPipe.fileHandleForReading, isStdout: true) }
        read(errPipe.fileHandleForReading, isStdout: false)
        do { try p.run() } catch {
            try? writer?.close()
            throw BuildHostError("Could not start \(exe): \(error.localizedDescription)")
        }
        // Our copies of the child's ends must close, or EOF never comes.
        try? (p.standardInput as? Pipe)?.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        if case .data(let d) = input, let writer {
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: d)
                try? writer.close()
            }
        }
        if case .scripted(let prefix, let body) = input, let writer {
            if case .hold = body {
                // Small enough for the pipe buffer, so this never blocks.
                try? writer.write(contentsOf: prefix)
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { try? writer.close() }
                    guard (try? writer.write(contentsOf: prefix)) != nil else { return }
                    switch body {
                    case .data(let d): try? writer.write(contentsOf: d)
                    case .file(let url):
                        guard let f = try? FileHandle(forReadingFrom: url) else { return }
                        defer { try? f.close() }
                        while let chunk = try? f.read(upToCount: 1 << 20), !chunk.isEmpty {
                            if (try? writer.write(contentsOf: chunk)) == nil { return }
                        }
                    case .hold, .none: break
                    }
                }
            }
        }
    }

    private func read(_ h: FileHandle, isStdout: Bool) {
        h.readabilityHandler = { [weak self] fh in
            let chunk = fh.availableData
            guard let self else { fh.readabilityHandler = nil; return }
            if chunk.isEmpty {
                fh.readabilityHandler = nil
                self.streamClosed()
                return
            }
            self.onOutput?(chunk, isStdout)
            self.state.withLock { s in
                if isStdout { Self.append(&s.out, chunk, limit: self.tailLimit) } else { Self.append(&s.err, chunk, limit: self.tailLimit) }
            }
        }
    }

    static func append(_ buf: inout Data, _ chunk: Data, limit: Int) {
        buf.append(chunk)
        if buf.count > limit { buf.removeFirst(buf.count - limit) }
    }

    private func exited(_ code: Int32) {
        state.withLock { $0.exit = code }
        closeInput()
        // A grandchild (an ssh ControlPersist master) can keep the pipes open: stop waiting for EOF soon.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in self?.finish() }
        finishIfDone()
    }

    private func streamClosed() {
        state.withLock { $0.openStreams -= 1 }
        finishIfDone()
    }

    private func finishIfDone() {
        let done = state.withLock { $0.exit != nil && $0.openStreams <= 0 }
        if done { finish() }
    }

    private func finish() {
        let (waiters, result): ([CheckedContinuation<Result, Never>], Result?) = state.withLock { s in
            guard let code = s.exit, !s.finished else { return ([], nil) }
            s.finished = true
            let w = s.waiters
            s.waiters = []
            return (w, Result(exitCode: code, stdoutTail: s.out, stderrTail: s.err, cancelled: s.cancelled))
        }
        guard let result else { return }
        // Outside the lock: a handler may be waiting for it right now.
        for r in readers { r.readabilityHandler = nil }
        for w in waiters { w.resume(returning: result) }
    }

    public var isRunning: Bool { process.isRunning }

    /// Waits for the process to end and its output to drain.
    public func wait() async -> Result {
        await withCheckedContinuation { (c: CheckedContinuation<Result, Never>) in
            let ready: Result? = state.withLock { s in
                if s.finished, let code = s.exit { return Result(exitCode: code, stdoutTail: s.out, stderrTail: s.err, cancelled: s.cancelled) }
                s.waiters.append(c)
                return nil
            }
            if let ready { c.resume(returning: ready) }
        }
    }

    /// Like `wait()`, but nil once `timeout` passes first (the process keeps running).
    public func wait(timeout: Duration) async -> Result? {
        let once = Once<Result?>()
        return await withCheckedContinuation { (c: CheckedContinuation<Result?, Never>) in
            once.arm(c)
            Task { once.resume(await self.wait()) }
            Task { try? await Task.sleep(for: timeout); once.resume(nil) }
        }
    }

    /// Ends stdin (`holdOpen`). On a build Mac this ends the remote job or releases the lock.
    public func closeInput() {
        guard !writerOwnsInput, let input else { return }
        let first = state.withLock { s -> Bool in
            defer { s.inputClosed = true }
            return !s.inputClosed
        }
        if first { try? input.close() }
    }

    /// Writes a few bytes to a held-open stdin (frame credits). False once the pipe is closed.
    @discardableResult
    public func send(_ d: Data) -> Bool {
        guard !writerOwnsInput, let input else { return false }
        return state.withLock { s in
            guard !s.inputClosed else { return false }
            return (try? input.write(contentsOf: d)) != nil
        }
    }

    /// Closes stdin, then SIGTERM after `grace` and SIGKILL two seconds later if it's still running.
    public func cancel(grace: Duration = .seconds(5)) {
        state.withLock { $0.cancelled = true }
        closeInput()
        let pid = self.pid
        let secs = Double(grace.components.seconds) + Double(grace.components.attoseconds) / 1e18
        DispatchQueue.global().asyncAfter(deadline: .now() + secs) { [weak self] in
            guard let self, self.process.isRunning else { return }
            kill(pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
                if self?.process.isRunning == true { kill(pid, SIGKILL) }
            }
        }
    }

    /// Starts, waits, and cancels (closing stdin first) if the calling task is cancelled or `timeout` passes.
    public static func run(_ argv: [String], input: Input = .none, currentDirectory: String? = nil,
                           stdout: FileHandle? = nil, timeout: Duration? = nil, tailLimit: Int = 256 * 1024,
                           onOutput: (@Sendable (Data, Bool) -> Void)? = nil) async throws -> Result {
        let c = try RemoteCommand(argv, input: input, currentDirectory: currentDirectory, stdout: stdout, tailLimit: tailLimit,
                                  onOutput: onOutput)
        let timer = timeout.map { t in Task { try? await Task.sleep(for: t); if !Task.isCancelled { c.cancel(grace: .seconds(3)) } } }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler { await c.wait() } onCancel: { c.cancel() }
    }
}

public struct BuildHostError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// A continuation resumed by whichever caller comes first.
public final class Once<T: Sendable>: Sendable {
    private let state = Mutex<(CheckedContinuation<T, Never>?, T?)>((nil, nil))
    public init() {}
    public func arm(_ c: CheckedContinuation<T, Never>) {
        let early: T? = state.withLock { s in
            if let v = s.1 { return v }
            s.0 = c
            return nil
        }
        if let early { c.resume(returning: early) }
    }
    public func resume(_ value: T) {
        let c: CheckedContinuation<T, Never>? = state.withLock { s in
            guard s.1 == nil else { return nil }
            s.1 = value
            let c = s.0
            s.0 = nil
            return c
        }
        c?.resume(returning: value)
    }
}
