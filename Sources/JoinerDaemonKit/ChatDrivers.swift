import Foundation
import Darwin
import Synchronization
import JoinerProtocol

// Single-writer protocol drivers for Reader v2 Chat sessions (zero PTY mirroring).
// Each driver owns its child process over raw stdin/stdout pipes and emits canonical `DriverEvent`s
// with declared `DriverCapabilities` so the UI never branches on harness names.

/// Declared capabilities of a chat driver. Clients read these flags instead of harness names.
public struct DriverCapabilities: Codable, Sendable, Hashable {
    public var streaming: Bool
    public var thinking: Bool
    public var approvals: Bool
    public var questions: Bool
    public var planning: Bool
    public var subagents: Bool
    public var checkpoints: Bool
    public var interrupt: Bool
    public var resume: Bool
    public var steer: Bool
    /// The agent can compact its context on request (`ChatDriver.compact()`).
    public var compact: Bool
    /// The model can change while the agent runs (`ChatDriver.setModel(_:effort:)`), no restart needed.
    public var liveModel: Bool
    /// The agent takes images in a prompt.
    public var images: Bool

    public init(
        streaming: Bool = true, thinking: Bool = false, approvals: Bool = false,
        questions: Bool = false, planning: Bool = false, subagents: Bool = false,
        checkpoints: Bool = true, interrupt: Bool = true, resume: Bool = true, steer: Bool = false,
        compact: Bool = false, liveModel: Bool = false, images: Bool = false
    ) {
        self.streaming = streaming; self.thinking = thinking; self.approvals = approvals
        self.questions = questions; self.planning = planning; self.subagents = subagents
        self.checkpoints = checkpoints; self.interrupt = interrupt; self.resume = resume; self.steer = steer
        self.compact = compact; self.liveModel = liveModel; self.images = images
    }

    public static let claudePipe = DriverCapabilities(
        streaming: true, thinking: true, approvals: true, questions: true,
        planning: true, subagents: true, checkpoints: true, interrupt: true, resume: true, steer: true,
        compact: true
    )

    public static let codexStdio = DriverCapabilities(
        streaming: true, thinking: true, approvals: true, questions: false,
        planning: true, subagents: false, checkpoints: true, interrupt: true, resume: true, steer: true,
        compact: true
    )
}

/// Whether a pending approval or question can still be answered on a live control channel.
public enum RequestResponseCapability: String, Codable, Sendable, Hashable {
    /// Active protocol channel open: answer directly.
    case live
    /// Process restarted or disconnected: degrade to a plain chat follow-up message.
    case message
    /// Cannot be resumed cleanly.
    case notResumable
}

/// Why a chat driver gave up. The daemon turns each into a failure card (`ChatFailure.kind` on the wire).
public enum ChatFailureKind: String, Sendable, Equatable, Codable {
    /// The agent is not logged in, or its login was refused.
    case auth
    /// The model the session names is not available with this login.
    case model
    /// The process never got as far as a first answer.
    case startFailed
    /// The process stopped in the middle of its work.
    case crashed
}

/// Canonical event emitted by any single-writer chat driver.
public enum DriverEvent: Sendable, Equatable {
    case started(threadID: String?)
    case turn(ReadableTurn)
    case textDelta(itemID: String, offset: Int, delta: String)
    case thinkingDelta(itemID: String, offset: Int, delta: String)
    case permissionRequest(ChatControlRequest, capability: RequestResponseCapability)
    case usage(ChatStreamUsage)
    case turnCompleted
    case error(message: String, retryAfter: Date?)
    case exited(exitCode: Int32)
    /// The driver can't go on. The process may still be running; the daemon ends the session.
    case failed(kind: ChatFailureKind, message: String)
    /// `capabilities` (or `permissionModes`) changed after start; the daemon reads them again.
    case capabilitiesChanged
    /// The account's usage windows as the agent reports them ("5h", "weekly"), for `Account.usage`.
    case rateLimits([UsageSnapshot])
    /// An image payload attached to an ACP turn (`ReadableImage.id`), stored by `DriverTurnSource`.
    case image(id: String, data: ReadableImageData)
    /// The agent's background tasks (shells, subagents), the whole list, when it changed.
    case backgroundTasks([TrackedBackgroundTask])
}

/// Common interface for protocol-driven Chat sessions (Claude pipe, Codex app-server stdio, ACP).
public protocol ChatDriver: AnyObject, Sendable {
    var capabilities: DriverCapabilities { get }
    var events: AsyncStream<DriverEvent> { get }
    func start() throws
    func sendUserMessage(_ text: String) throws
    func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws
    /// Like `replyPermission`, also passing the permission changes an "always allow" stands for (JSON array).
    /// Drivers without that concept ignore them.
    func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?,
                         updatedPermissionsJSON: String?) throws
    /// Sends `text` into the turn that is running. Drivers that can't (`capabilities.steer` false) must not
    /// be asked: the daemon queues instead.
    func steer(_ text: String) throws
    func interrupt() throws
    /// The permission modes the agent can be switched between while it runs (empty: none).
    var permissionModes: [String] { get }
    /// Switches the agent's permission mode. Throws `ChatDriverError.unsupported` for a mode it doesn't have.
    func setPermissionMode(_ mode: String) throws
    /// Asks the agent to compact its context. Throws `ChatDriverError.unsupported` when it has no way to.
    func compact() throws
    func stop()
    /// Stops the process and returns once it has exited (after `grace` seconds it is killed). A handoff
    /// to a terminal waits for this so two writers never share a transcript.
    func stopAndWait(grace: TimeInterval) async
    /// The last few KB the process wrote to stderr, for a failure card. Empty when not kept.
    var stderrTail: String { get }
    /// Switches the model (and effort, when given) while the agent runs. Throws `ChatDriverError.unsupported`
    /// when the driver can't (`capabilities.liveModel` false): the daemon restarts the session instead.
    func setModel(_ model: String?, effort: String?) throws
}

public enum ChatDriverError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsupported(String)
    public var description: String { if case .unsupported(let m) = self { return m }; return "" }
}

public extension ChatDriver {
    var permissionModes: [String] { [] }
    func setPermissionMode(_ mode: String) throws { throw ChatDriverError.unsupported("This agent can't switch permission modes while it runs.") }
    func compact() throws { throw ChatDriverError.unsupported("This agent can't compact from here.") }
    func stopAndWait(grace: TimeInterval) async { stop() }
    var stderrTail: String { "" }
    func setModel(_ model: String?, effort: String?) throws {
        throw ChatDriverError.unsupported("This agent can't change its model while it runs.")
    }
    func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?,
                         updatedPermissionsJSON: String?) throws {
        try replyPermission(requestID: requestID, allow: allow, updatedInputJSON: updatedInputJSON, message: message)
    }
    func steer(_ text: String) throws { try sendUserMessage(text) }
}

// MARK: - Raw Pipe Subprocess Helper (Zero PTY)

/// The last few KB a driver's process wrote to stderr, for a failure card. Safe from any thread.
final class StderrTail: Sendable {
    static let limit = 4096
    private let buffer = Mutex(Data())

    func append(_ chunk: Data) {
        buffer.withLock { b in
            b.append(chunk)
            if b.count > Self.limit { b = Data(b.suffix(Self.limit)) }
        }
    }

    var text: String {
        let d = buffer.withLock { $0 }
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Manages a child process speaking newline-delimited JSON over clean POSIX pipes (no PTY wrapping,
/// no `\r\n` mangling, no terminal echo).
final class PipeProcess: @unchecked Sendable {
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let currentDirectory: String?
    private let queue: DispatchQueue

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    /// What's left in the pipes when the process exits is read before the exit is reported, so a last
    /// error line (a `result`, a message on stderr) is never lost to the race. Each read runs on `queue`.
    private let drains = Mutex<[@Sendable () -> Void]>([])
    private let lock = Mutex(false)
    /// Set once the process has exited (or never launched), with what to run when it does.
    private let exitState = Mutex<(done: Bool, waiters: [@Sendable () -> Void])>((false, []))

    init(executable: String, arguments: [String], environment: [String: String],
         currentDirectory: String? = nil, queue: DispatchQueue) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.queue = queue
    }

    func launch(onStdout: @escaping @Sendable (Data) -> Void,
                onStderr: @escaping @Sendable (Data) -> Void = { _ in },
                onExit: @escaping @Sendable (Int32) -> Void) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.environment = environment
        if let cwd = currentDirectory { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        let q = queue
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            self?.markExited()
            q.async { [weak self] in
                self?.drainPipes()
                self?.cleanupSources()
                onExit(status)
            }
        }

        try p.run()
        self.process = p
        self.stdinHandle = inPipe.fileHandleForWriting

        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        _ = fcntl(outFD, F_SETFL, O_NONBLOCK)
        _ = fcntl(errFD, F_SETFL, O_NONBLOCK)

        let outSrc = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: queue)
        let outOpen = OpenFlag()
        let readOut: @Sendable () -> Void = { Self.readAll(outFD, size: 65_536, open: outOpen, source: outSrc, into: onStdout) }
        outSrc.setEventHandler(handler: readOut)
        outSrc.setCancelHandler { outOpen.isOpen = false; try? outPipe.fileHandleForReading.close() }
        self.stdoutSource = outSrc
        outSrc.resume()

        let errSrc = DispatchSource.makeReadSource(fileDescriptor: errFD, queue: queue)
        let errOpen = OpenFlag()
        let readErr: @Sendable () -> Void = { Self.readAll(errFD, size: 16_384, open: errOpen, source: errSrc, into: onStderr) }
        errSrc.setEventHandler(handler: readErr)
        errSrc.setCancelHandler { errOpen.isOpen = false; try? errPipe.fileHandleForReading.close() }
        self.stderrSource = errSrc
        errSrc.resume()
        drains.withLock { $0 = [readErr, readOut] }
    }

    /// Whether a pipe's read end is still open. Read and written on the driver's queue only.
    private final class OpenFlag: @unchecked Sendable { var isOpen = true }

    /// Reads what the pipe holds now; at end of file, cancels its source (which closes it).
    private static func readAll(_ fd: Int32, size: Int, open: OpenFlag, source: DispatchSourceRead,
                                into deliver: @Sendable (Data) -> Void) {
        guard open.isOpen else { return }
        var buf = [UInt8](repeating: 0, count: size)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 { deliver(Data(buf[0..<n])) }
            else {
                if n == 0 { source.cancel() }
                break
            }
        }
    }

    private func drainPipes() {
        let all = drains.withLock { d -> [@Sendable () -> Void] in defer { d = [] }; return d }
        for d in all { d() }
    }

    private func markExited() {
        let waiters = exitState.withLock { st -> [@Sendable () -> Void] in
            st.done = true
            defer { st.waiters = [] }
            return st.waiters
        }
        for w in waiters { w() }
    }

    /// Runs `f` once the process has exited; at once when it already has or never started.
    func onExit(_ f: @escaping @Sendable () -> Void) {
        let now = exitState.withLock { st -> Bool in
            if st.done || process == nil { return true }
            st.waiters.append(f)
            return false
        }
        if now { f() }
    }

    /// `stop()`, then waits for the exit; a process still alive after `grace` seconds is killed.
    func terminateAndWait(grace: TimeInterval) async {
        stop()
        let pid = process?.processIdentifier
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumed = Mutex(false)
            let finish: @Sendable () -> Void = {
                let first = resumed.withLock { r -> Bool in defer { r = true }; return !r }
                if first { cont.resume() }
            }
            onExit(finish)
            if let pid {
                queue.asyncAfter(deadline: .now() + grace) { [weak self] in
                    if self?.process?.isRunning == true { kill(pid, SIGKILL) }
                }
            }
        }
    }

    func write(_ data: Data) throws {
        guard let handle = stdinHandle else {
            throw NSError(domain: "JoinerChatDriver", code: 1, userInfo: [NSLocalizedDescriptionKey: "Driver stdin is not open."])
        }
        try handle.write(contentsOf: data)
    }

    func stop() {
        let already = lock.withLock { v -> Bool in defer { v = true }; return v }
        guard !already else { return }
        try? stdinHandle?.close()
        stdinHandle = nil
        if let p = process, p.isRunning { p.terminate() }
        queue.async { [weak self] in self?.cleanupSources() }
    }

    private func cleanupSources() {
        stdoutSource?.cancel(); stdoutSource = nil
        stderrSource?.cancel(); stderrSource = nil
    }
}

// MARK: - Claude Pipe Driver

/// Single-writer driver for Claude Code over raw stdin/stdout NDJSON pipes (zero PTY).
/// Uses `--input-format stream-json --output-format stream-json --include-partial-messages --verbose
/// --permission-prompts host --permission-prompt-tool stdio`.
public final class ClaudePipeDriver: ChatDriver, @unchecked Sendable {
    public let capabilities = DriverCapabilities.claudePipe
    public let events: AsyncStream<DriverEvent>

    private let continuation: AsyncStream<DriverEvent>.Continuation
    private let queue = DispatchQueue(label: "joiner.driver.claude")
    private let pipe: PipeProcess
    private var parser = ChatStreamParser()
    private var lastLengths: [String: Int] = [:]
    /// The usage last reported, so an unchanged one isn't sent again with every chunk.
    private var reportedUsage = ChatStreamUsage()
    private var reportedStarts = 0
    private let stderr = StderrTail()

    /// The flags that make `claude` a pipe driver. A launcher adds them to its own arguments.
    public static let streamArguments = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--include-partial-messages",
        "--verbose",
        "--permission-prompts", "host",
        "--permission-prompt-tool", "stdio",
    ]

    public static func launchArguments(resumeID: String? = nil, model: String? = nil, effort: String? = nil,
                                       extraArgs: [String] = []) -> [String] {
        var args = streamArguments
        if let resumeID, !resumeID.isEmpty { args += ["--resume", resumeID] }
        if let model, !model.isEmpty { args += ["--model", model] }
        if let effort, !effort.isEmpty { args += ["--effort", effort] }
        args += extraArgs
        return args
    }

    public init(executable: String, arguments: [String], environment: [String: String], currentDirectory: String? = nil) {
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
        self.pipe = PipeProcess(executable: executable, arguments: arguments, environment: environment,
                                currentDirectory: currentDirectory, queue: queue)
    }

    public func start() throws {
        let tail = stderr
        try pipe.launch(
            onStdout: { [weak self] chunk in self?.handleStdout(chunk) },
            onStderr: { chunk in tail.append(chunk) },
            onExit: { [weak self] code in
                self?.continuation.yield(.exited(exitCode: code))
                self?.continuation.finish()
            }
        )
        continuation.yield(.started(threadID: nil))
    }

    public var stderrTail: String { stderr.text }

    public func sendUserMessage(_ text: String) throws {
        try pipe.write(ChatStreamParser.userMessage(text))
    }

    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws {
        try replyPermission(requestID: requestID, allow: allow, updatedInputJSON: updatedInputJSON, message: message,
                            updatedPermissionsJSON: nil)
    }

    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?,
                                updatedPermissionsJSON: String?) throws {
        let updated: [String: Any]? = updatedInputJSON.flatMap { s in
            (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
        }
        let permissions: [Any]? = updatedPermissionsJSON.flatMap { s in
            (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [Any]
        }
        try pipe.write(ChatStreamParser.permissionResponse(requestID: requestID, allow: allow, updatedInput: updated,
                                                           message: message, updatedPermissions: permissions))
    }

    public func interrupt() throws {
        try pipe.write(ChatStreamParser.interrupt())
    }

    /// What Claude takes for `set_permission_mode` that is safe to offer (bypass and don't-ask stay out).
    public var permissionModes: [String] { ["default", "acceptEdits", "plan", "auto"] }

    public func setPermissionMode(_ mode: String) throws {
        guard permissionModes.contains(mode) else { throw ChatDriverError.unsupported("Claude has no permission mode called \(mode).") }
        try pipe.write(ChatStreamParser.setPermissionMode(mode))
    }

    /// `/compact` as a user message: the stream-json input runs slash commands.
    public func compact() throws { try sendUserMessage("/compact") }

    public func stop() {
        pipe.stop()
        continuation.finish()
    }

    public func stopAndWait(grace: TimeInterval) async {
        continuation.finish()
        await pipe.terminateAndWait(grace: grace)
    }

    func handleStdout(_ chunk: Data) {
        let changed = parser.feed(chunk)
        if let cid = parser.takeConversationID() { continuation.yield(.started(threadID: cid)) }
        if changed {
            for t in parser.turns {
                let fullText = t.tool == ReadableThinking.tool ? (t.call?.output ?? "") : t.text
                let prevLen = lastLengths[t.id] ?? 0
                let utf8Count = fullText.utf8.count
                if utf8Count > prevLen, prevLen > 0 {
                    let start = fullText.utf8.index(fullText.utf8.startIndex, offsetBy: prevLen)
                    let delta = String(decoding: fullText.utf8[start...], as: UTF8.self)
                    if t.tool == ReadableThinking.tool {
                        continuation.yield(.thinkingDelta(itemID: t.id, offset: prevLen, delta: delta))
                    } else {
                        continuation.yield(.textDelta(itemID: t.id, offset: prevLen, delta: delta))
                    }
                } else {
                    continuation.yield(.turn(t))
                }
                lastLengths[t.id] = utf8Count
            }
        }
        // A block that finished is a settled turn: it replaces the streaming one under the same id.
        for t in parser.takeFinished() {
            lastLengths[t.id] = nil
            continuation.yield(.turn(t))
        }
        for req in parser.takeControlRequests() {
            continuation.yield(.permissionRequest(req, capability: .live))
        }
        let u = parser.lastUsage
        if u != reportedUsage || parser.messageStarts != reportedStarts, u.inputTokens > 0 || u.outputTokens > 0 || u.cacheReadTokens > 0
            || u.contextWindow != nil || u.costUSD != nil || u.model != nil {
            reportedUsage = u
            reportedStarts = parser.messageStarts
            continuation.yield(.usage(u))
        }
        let limits = parser.takeRateLimits()
        if !limits.isEmpty { continuation.yield(.rateLimits(limits)) }
        if let tasks = parser.takeBackgroundTasks() { continuation.yield(.backgroundTasks(tasks)) }
        // A turn that ended in an error (not logged in, a refused model, an API error) says why; the
        // daemon decides whether that is a failure card or an error card.
        for message in parser.takeResultErrors() { continuation.yield(.error(message: message, retryAfter: nil)) }
        // `message_stop` ends one API message; only `result` ends the user's turn (after every tool round).
        if parser.takeTurnEnds() > 0 {
            lastLengths.removeAll(keepingCapacity: true)
            continuation.yield(.turnCompleted)
        }
    }
}

// MARK: - Codex Single-Client Stdio Driver

/// Sole-client driver for `codex app-server` over stdio JSON-RPC (no WebSocket multi-client races).
/// Mirrors how the official Codex desktop app and T3 Code drive Codex reliably.
public final class CodexStdioDriver: ChatDriver, @unchecked Sendable {
    public let capabilities = DriverCapabilities.codexStdio
    public let events: AsyncStream<DriverEvent>

    private let continuation: AsyncStream<DriverEvent>.Continuation
    private let queue = DispatchQueue(label: "joiner.driver.codex")
    private let pipe: PipeProcess
    private var framer = Data()
    private var framerHead = 0
    private var nextRequestID = 1
    private var threadID: String?
    private var pendingResumeID: String?
    private var cwd: String?
    private var itemOffsets: [String: Int] = [:]
    private var activeTurnID: String?
    /// The model `thread/start` or `thread/resume` said the thread runs, for the usage ledger.
    private var model: String?
    /// Codex's own approval policy name (`untrusted`, `on-request`, `never`), sent with the thread and each turn.
    private let policy: Mutex<String?>
    private let stderr = StderrTail()

    public init(executable: String, arguments: [String] = ["app-server"], environment: [String: String],
                currentDirectory: String? = nil, resumeThreadID: String? = nil, approvalPolicy: String? = nil) {
        self.policy = Mutex(approvalPolicy)
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
        self.cwd = currentDirectory
        self.pendingResumeID = resumeThreadID
        self.pipe = PipeProcess(executable: executable, arguments: arguments, environment: environment,
                                currentDirectory: currentDirectory, queue: queue)
    }

    public var stderrTail: String { stderr.text }

    public func start() throws {
        let tail = stderr
        try pipe.launch(
            onStdout: { [weak self] chunk in self?.handleStdout(chunk) },
            onStderr: { chunk in tail.append(chunk) },
            onExit: { [weak self] code in
                self?.continuation.yield(.exited(exitCode: code))
                self?.continuation.finish()
            }
        )
        try sendRPC(method: "initialize", params: [
            "clientInfo": ["name": "joinercode", "version": "1.0.0"],
        ])
    }

    public func sendUserMessage(_ text: String) throws {
        var params: [String: Any] = ["input": [["type": "text", "text": text]]]
        if let tid = threadID { params["threadId"] = tid }
        if let p = policy.withLock({ $0 }) { params["approvalPolicy"] = p }
        try sendRPC(method: "turn/start", params: params)
    }

    public var permissionModes: [String] { ["untrusted", "on-request", "never"] }

    /// Applies from the next turn on (Codex takes the policy with `turn/start`).
    public func setPermissionMode(_ mode: String) throws {
        guard permissionModes.contains(mode) else { throw ChatDriverError.unsupported("Codex has no approval mode called \(mode).") }
        policy.withLock { $0 = mode }
    }

    public func compact() throws {
        guard let tid = threadID else { throw ChatDriverError.unsupported("The Codex thread has not started yet.") }
        try sendRPC(method: "thread/compact/start", params: ["threadId": tid])
    }

    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws {
        try replyPermission(requestID: requestID, allow: allow, updatedInputJSON: updatedInputJSON, message: message,
                            updatedPermissionsJSON: nil)
    }

    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?,
                                updatedPermissionsJSON: String?) throws {
        // `updatedPermissionsJSON` set means "always": Codex's session-scoped approval.
        let decision = allow ? (updatedPermissionsJSON != nil ? "acceptForSession" : "accept") : "decline"
        var result: [String: Any] = ["decision": decision]
        if let message, !allow { result["reason"] = message }
        let idVal: Any = Int(requestID) ?? requestID
        try sendRaw(["jsonrpc": "2.0", "id": idVal, "result": result])
    }

    public func steer(_ text: String) throws {
        guard let tid = threadID, let turn = activeTurnID else { return try sendUserMessage(text) }
        try sendRPC(method: "turn/steer", params: [
            "threadId": tid, "expectedTurnId": turn, "input": [["type": "text", "text": text]],
        ])
    }

    public func interrupt() throws {
        var params: [String: Any] = [:]
        if let tid = threadID { params["threadId"] = tid }
        if let turn = activeTurnID { params["turnId"] = turn }
        try sendRPC(method: "turn/interrupt", params: params)
    }

    public func stop() {
        pipe.stop()
        continuation.finish()
    }

    public func stopAndWait(grace: TimeInterval) async {
        continuation.finish()
        await pipe.terminateAndWait(grace: grace)
    }

    private func sendRPC(method: String, params: [String: Any]) throws {
        let id = nextRequestID
        nextRequestID += 1
        try sendRaw(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func sendRaw(_ obj: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        try pipe.write(data)
    }

    /// Pure line parser exposed for unit tests.
    func handleJSONLine(_ line: Data) {
        guard let brace = line.firstIndex(of: UInt8(ascii: "{")),
              let obj = (try? JSONSerialization.jsonObject(with: Data(line[brace...]))) as? [String: Any] else { return }

        // Response to initialize or thread/start.
        if let result = obj["result"] as? [String: Any] {
            if let m = result["model"] as? String, !m.isEmpty { model = m }
            if let tid = (result["thread"] as? [String: Any])?["id"] as? String ?? (result["threadId"] as? String) {
                threadID = tid
                continuation.yield(.started(threadID: tid))
            } else if result["userAgent"] != nil, threadID == nil {
                try? sendRaw(["jsonrpc": "2.0", "method": "initialized"])
                // Initialized: start or resume thread.
                if let resume = pendingResumeID {
                    var p: [String: Any] = ["threadId": resume]
                    if let pol = policy.withLock({ $0 }) { p["approvalPolicy"] = pol }
                    try? sendRPC(method: "thread/resume", params: p)
                } else {
                    var p: [String: Any] = [:]
                    if let cwd { p["cwd"] = cwd }
                    if let pol = policy.withLock({ $0 }) { p["approvalPolicy"] = pol }
                    try? sendRPC(method: "thread/start", params: p)
                }
            }
            return
        }

        guard let method = obj["method"] as? String else { return }
        let params = (obj["params"] as? [String: Any]) ?? [:]

        switch method {
        case "item/agentMessage/delta":
            if let itemID = params["itemId"] as? String, let delta = params["delta"] as? String {
                let offset = itemOffsets[itemID] ?? 0
                itemOffsets[itemID] = offset + delta.utf8.count
                continuation.yield(.textDelta(itemID: itemID, offset: offset, delta: delta))
            }
        case "item/reasoning/textDelta", "item/reasoning/delta", "item/reasoning/summaryTextDelta":
            if let itemID = params["itemId"] as? String, let delta = params["delta"] as? String {
                let offset = itemOffsets[itemID] ?? 0
                itemOffsets[itemID] = offset + delta.utf8.count
                continuation.yield(.thinkingDelta(itemID: itemID, offset: offset, delta: delta))
            }
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            let reqID = (obj["id"].map { "\($0)" }) ?? UUID().uuidString
            let tool = method.contains("command") ? "commandExecution" : "fileChange"
            let inputJSON = (try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
            continuation.yield(.permissionRequest(
                ChatControlRequest(requestID: reqID, subtype: method, toolName: tool, inputJSON: inputJSON),
                capability: .live
            ))
        case "turn/started":
            activeTurnID = (params["turn"] as? [String: Any])?["id"] as? String ?? (params["turnId"] as? String)
        case "turn/completed":
            activeTurnID = nil
            itemOffsets.removeAll(keepingCapacity: true)
            continuation.yield(.turnCompleted)
        case "thread/tokenUsage/updated":
            let tokenUsage = params["tokenUsage"] as? [String: Any]
            let usage = tokenUsage?["last"] as? [String: Any]
            func n(_ k: String) -> Int { (usage?[k] as? NSNumber)?.intValue ?? 0 }
            let cached = n("cachedInputTokens")
            var u = ChatStreamUsage(inputTokens: max(0, n("inputTokens") - cached), outputTokens: n("outputTokens"),
                                    cacheReadTokens: cached, cacheCreationTokens: n("cacheWriteInputTokens"))
            // The model's window, when this build sends it (the context meter's denominator).
            if let w = ((tokenUsage?["modelContextWindow"] ?? params["modelContextWindow"]) as? NSNumber)?.intValue, w > 0 {
                u.contextWindow = w
            }
            // For the usage ledger: the thread's running total, so a repeated report (Codex sends the same
            // numbers again when its rate limits refresh) counts nothing.
            if let total = tokenUsage?["total"] as? [String: Any] {
                u.ledger = DriverLedgerUsage(amount: .cumulative(total: Self.ledgerTokens(total), last: Self.ledgerTokens(usage ?? [:])),
                                             model: model)
            }
            if u.inputTokens + u.outputTokens + u.cacheReadTokens > 0 || u.contextWindow != nil || u.ledger != nil {
                continuation.yield(.usage(u))
            }
        case "account/rateLimits/updated":
            let windows = Self.rateLimitWindows(params["rateLimits"] as? [String: Any] ?? params)
            if !windows.isEmpty { continuation.yield(.rateLimits(windows)) }
        case "error":
            // The notification nests it (`params.error.message`); older builds sent `params.message`.
            let msg = ((params["error"] as? [String: Any])?["message"] as? String)
                ?? (params["message"] as? String) ?? "Codex app-server error."
            // `willRetry` errors are transient: the turn goes on, so no card for them.
            if (params["willRetry"] as? Bool) != true { continuation.yield(.error(message: msg, retryAfter: nil)) }
        default:
            break
        }
    }

    /// One of Codex's `tokenUsage` breakdowns as ledger tokens. `inputTokens` includes the cache reads (and
    /// writes), `outputTokens` the reasoning.
    static func ledgerTokens(_ u: [String: Any]) -> UsageTokens {
        func n(_ k: String) -> Int { max((u[k] as? NSNumber)?.intValue ?? 0, 0) }
        let read = n("cachedInputTokens"), written = n("cacheWriteInputTokens")
        return UsageTokens(requests: 0, input: max(n("inputTokens") - read - written, 0), cacheWrite5m: written,
                           cacheRead: read, output: n("outputTokens"))
    }

    /// Codex's `rateLimits` (`primary` and `secondary`, each with `usedPercent`, `windowDurationMins` and
    /// `resetsAt` in unix seconds) as the account's "5h" and "weekly" windows. A window without a used
    /// percentage is left out: the account keeps its last known value.
    static func rateLimitWindows(_ limits: [String: Any], now: Date = Date()) -> [UsageSnapshot] {
        var out: [UsageSnapshot] = []
        for (key, fallback) in [("primary", "5h"), ("secondary", "weekly")] {
            guard let w = limits[key] as? [String: Any], let used = (w["usedPercent"] as? NSNumber)?.doubleValue else { continue }
            var label = fallback
            if let mins = (w["windowDurationMins"] as? NSNumber)?.intValue {
                if mins <= 6 * 60 { label = "5h" } else if mins >= 6 * 24 * 60 { label = "weekly" } else { continue }
            }
            let reset = (w["resetsAt"] as? NSNumber).map { n -> Date in
                let v = n.doubleValue
                return Date(timeIntervalSince1970: v > 1e12 ? v / 1000 : v)
            }
            out.append(UsageSnapshot(windowLabel: label, fraction: min(max(used / 100, 0), 1), resetsAt: reset, updatedAt: now))
        }
        return out
    }

    private func handleStdout(_ chunk: Data) {
        if framerHead == framer.count {
            framer.removeAll(keepingCapacity: framer.count <= 262_144)
            framerHead = 0
        }
        framer.append(chunk)
        let base = framer.startIndex
        var start = base + framerHead
        let end = framer.endIndex
        while start < end, let nl = framer[start..<end].firstIndex(of: 0x0A) {
            handleJSONLine(Data(framer[start..<nl]))
            start = framer.index(after: nl)
        }
        framerHead = start - base
        if framerHead == framer.count {
            framer.removeAll(keepingCapacity: framer.count <= 262_144)
            framerHead = 0
        } else if framerHead >= framer.count / 2 && framerHead >= 4096 {
            framer = Data(framer[start..<end])
            framerHead = 0
        }
    }
}
