import Foundation
import JoinerProcess

public struct CommandSpec: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    public var stdin: Data?
    public var timeout: TimeInterval?
    public var currentDirectory: String?
    /// Bytes kept per stream by `run` (the first and last half; the middle is dropped). Long-lived
    /// children (`start`, `stream`) keep 64 KB regardless.
    public var outputLimit: Int

    public init(_ executable: String, _ arguments: [String] = [], environment: [String: String] = [:],
                stdin: Data? = nil, timeout: TimeInterval? = 60, currentDirectory: String? = nil,
                outputLimit: Int = JoinerProcess.defaultOutputLimit) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.stdin = stdin; self.timeout = timeout; self.currentDirectory = currentDirectory
        self.outputLimit = outputLimit
    }

    public var display: String { ([executable] + arguments).joined(separator: " ") }
}

public struct CommandResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public init(exitCode: Int32 = 0, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false) {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr; self.timedOut = timedOut
    }
    public init(exitCode: Int32 = 0, out: String, err: String = "") {
        self.init(exitCode: exitCode, stdout: Data(out.utf8), stderr: Data(err.utf8))
    }
    public var out: String { String(decoding: stdout, as: UTF8.self) }
    public var err: String { String(decoding: stderr, as: UTF8.self) }
}

/// A running long-lived process (screen recording, emulator, log stream).
public protocol RunningCommand: Sendable {
    var pid: Int32 { get }
    /// SIGINT. Needed to finalize `simctl io recordVideo`.
    func interrupt()
    func terminate()
    /// Resolves true when `needle` appears on stdout or stderr, false on timeout/exit.
    func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool
    func wait() async -> CommandResult
}

public protocol CommandRunner: Sendable {
    /// Runs to completion. Honors `spec.timeout` and task cancellation (process is terminated).
    func run(_ spec: CommandSpec) async throws -> CommandResult
    func start(_ spec: CommandSpec) async throws -> any RunningCommand
    /// stdout lines as they arrive. Cancelling the consumer terminates the process.
    func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error>
}

extension CommandRunner {
    /// Runs and throws `commandFailed` on a nonzero exit.
    @discardableResult
    public func runChecked(_ spec: CommandSpec) async throws -> CommandResult {
        let r = try await run(spec)
        if r.timedOut { throw AppDevError.timedOut(command: spec.display) }
        if r.exitCode != 0 {
            throw AppDevError.commandFailed(command: spec.display, exitCode: r.exitCode,
                                            stderr: r.err.isEmpty ? r.out : r.err)
        }
        return r
    }
}

// MARK: Real implementation

public struct ProcessRunner: CommandRunner {
    public var searchPaths: [String]

    public init(extraSearchPaths: [String] = []) {
        let home = NSHomeDirectory()
        let sdk = ProcessInfo.processInfo.environment["ANDROID_HOME"] ?? home + "/Library/Android/sdk"
        let envPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        // The SDK's platform-tools come before Homebrew: the emulator uses the SDK's adb, and two adb
        // versions keep replacing each other's server, which can leave an emulator unauthorized.
        self.searchPaths = extraSearchPaths + [
            "/usr/bin", sdk + "/platform-tools", sdk + "/emulator", sdk + "/cmdline-tools/latest/bin",
            "/opt/homebrew/bin", "/usr/local/bin", home + "/.maestro/bin", home + "/.local/bin",
        ] + envPath
    }

    static let hints: [String: String] = [
        "axe": "Install with: brew install cameroncooke/axe/axe",
        "adb": "Install the Android SDK platform-tools (Android Studio, or brew install --cask android-platform-tools).",
        "emulator": "Install the Android SDK emulator package (sdkmanager emulator).",
        "xcodebuild": "Install Xcode and run xcode-select --switch.",
        "xcrun": "Install Xcode command line tools: xcode-select --install",
        "maestro": MaestroTool.installHint,
        "ffmpeg": "Install with: brew install ffmpeg",
        "simslim": SimSlim.installHint,
        "android": ApkSim.installHint,
    ]

    func resolve(_ name: String) throws -> String {
        if name.contains("/") {
            if FileManager.default.isExecutableFile(atPath: name) { return name }
        } else {
            for dir in searchPaths {
                let p = dir + "/" + name
                if FileManager.default.isExecutableFile(atPath: p) { return p }
            }
        }
        let base = (name as NSString).lastPathComponent
        throw AppDevError.toolMissing(tool: base, installHint: Self.hints[base] ?? "Install \(base) and make sure it is on PATH.")
    }

    public func run(_ spec: CommandSpec) async throws -> CommandResult {
        let handle = try launch(spec, outputLimit: spec.outputLimit, onOutput: nil)
        return await withTaskCancellationHandler { await handle.wait() } onCancel: { handle.terminate() }
    }

    /// What the child sees: the spec's own variables on top of the daemon's, with PATH set to the
    /// directories this runner resolves tools in (so `maestro` finds `java`, and build script phases find
    /// their tools, even when the daemon started with launchd's short PATH), and JAVA_HOME for Maestro.
    func childEnvironment(for spec: CommandSpec, java: String? = JavaHome.resolved) -> [String: String] {
        var env = spec.environment
        if env["PATH"] == nil {
            var seen = Set<String>()
            env["PATH"] = (searchPaths + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
                .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        }
        if env["JAVA_HOME"] == nil, ProcessInfo.processInfo.environment["JAVA_HOME"] == nil,
           (spec.executable as NSString).lastPathComponent == "maestro", let java {
            env["JAVA_HOME"] = java
        }
        return env
    }

    func launch(_ spec: CommandSpec, outputLimit: Int, onOutput: (@Sendable (Data, Bool) -> Void)?) throws -> ProcessHandle {
        let path = try resolve(spec.executable)
        var env = ProcessInfo.processInfo.environment
        if env["DEVELOPER_DIR"] == nil, let dir = DeveloperDir.newest { env["DEVELOPER_DIR"] = dir }
        for (k, v) in childEnvironment(for: spec) { env[k] = v }
        let router = OutputRouter(sink: onOutput)
        let child: ChildProcessHandle
        do {
            child = try ChildProcess.start(
                ChildProcessSpec(executable: path, arguments: spec.arguments, environment: env, currentDirectory: spec.currentDirectory,
                                 stdin: spec.stdin, timeout: spec.timeout.map { .seconds($0) }, outputLimit: outputLimit),
                onOutput: { chunk, isOut in router.received(chunk, isOut: isOut) })
        } catch {
            throw AppDevError.toolMissing(tool: (path as NSString).lastPathComponent,
                                          installHint: "Could not launch \(path): \(error)")
        }
        return ProcessHandle(child: child, router: router)
    }

    public func start(_ spec: CommandSpec) async throws -> any RunningCommand {
        // A long-lived child with no consumer must not grow without bound: keep a small head and tail.
        try launch(spec, outputLimit: 64 * 1024, onOutput: nil)
    }

    /// stdout and stderr lines as they arrive, in the order they were read.
    public func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            do {
                let out = LineBuffer(), err = LineBuffer()
                let handle = try launch(spec, outputLimit: 64 * 1024, onOutput: { chunk, isOut in
                    for line in (isOut ? out : err).append(chunk) { continuation.yield(line) }
                })
                continuation.onTermination = { _ in handle.terminate() }
                Task {
                    let r = await handle.wait()
                    if let tail = out.flush() { continuation.yield(tail) }
                    if let tail = err.flush() { continuation.yield(tail) }
                    if r.exitCode != 0 && !r.timedOut && !handle.wasTerminatedByUs {
                        continuation.finish(throwing: AppDevError.commandFailed(
                            command: spec.display, exitCode: r.exitCode, stderr: r.err))
                    } else {
                        continuation.finish()
                    }
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

/// Splits chunks into lines. A line longer than `maxLine` bytes is emitted in pieces rather than held forever.
final class LineBuffer: @unchecked Sendable {
    static let maxLine = 64 * 1024
    private let lock = NSLock()
    private var pending = Data()
    func append(_ data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        pending.append(data)
        var lines: [String] = []
        var start = pending.startIndex
        while let idx = pending[start...].firstIndex(of: 0x0A) {
            lines.append(String(decoding: pending[start..<idx], as: UTF8.self))
            start = pending.index(after: idx)
        }
        // One compaction per call, not one copy per line.
        if start > pending.startIndex { pending = Data(pending[start...]) }
        if pending.count > Self.maxLine { lines.append(String(decoding: pending, as: UTF8.self)); pending = Data() }
        return lines
    }
    func flush() -> String? {
        lock.lock(); defer { lock.unlock() }
        defer { pending = Data() }
        return pending.isEmpty ? nil : String(decoding: pending, as: UTF8.self)
    }
}

/// Receives output chunks from the child and answers `waitForOutput`. Each wait only searches the new
/// chunk plus a small overlap with what came before, not the whole history again.
final class OutputRouter: @unchecked Sendable {
    private struct Waiter { var needle: Data; var continuation: CheckedContinuation<Bool, Never> }
    private let lock = NSLock()
    private var waiters: [UUID: Waiter] = [:]
    /// The last bytes of each stream (stdout, stderr): what a later `waitForOutput` can still match.
    private var recent = [Data(), Data()]
    private static let recentLimit = 64 * 1024
    private var finished = false
    private let sink: (@Sendable (Data, Bool) -> Void)?

    init(sink: (@Sendable (Data, Bool) -> Void)?) { self.sink = sink }

    func received(_ d: Data, isOut: Bool) {
        let i = isOut ? 0 : 1
        lock.lock()
        var ready: [CheckedContinuation<Bool, Never>] = []
        for (id, w) in waiters {
            let overlap = recent[i].suffix(max(0, w.needle.count - 1))
            var hay = Data(overlap); hay.append(d)
            if hay.range(of: w.needle) != nil { ready.append(w.continuation); waiters[id] = nil }
        }
        recent[i].append(d)
        if recent[i].count > Self.recentLimit { recent[i] = Data(recent[i].suffix(Self.recentLimit)) }
        lock.unlock()
        for c in ready { c.resume(returning: true) }
        sink?(d, isOut)
    }

    func wait(for needle: String, timeout: TimeInterval) async -> Bool {
        let id = UUID()
        let data = Data(needle.utf8)
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if data.isEmpty || recent.contains(where: { $0.range(of: data) != nil }) { lock.unlock(); c.resume(returning: true); return }
            if finished { lock.unlock(); c.resume(returning: false); return }
            waiters[id] = Waiter(needle: data, continuation: c)
            lock.unlock()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        lock.lock(); let w = waiters.removeValue(forKey: id); lock.unlock()
        w?.continuation.resume(returning: false)
    }

    func finish() {
        lock.lock(); finished = true; let ws = waiters.values; waiters = [:]; lock.unlock()
        for w in ws { w.continuation.resume(returning: false) }
    }
}

/// `RunningCommand` over a `ChildProcessHandle`: its own process group, group-wide kill, output caps,
/// and a return from `wait()` even when a grandchild keeps the pipes open.
final class ProcessHandle: RunningCommand, @unchecked Sendable {
    private let child: ChildProcessHandle
    private let router: OutputRouter
    private let lock = NSLock()
    private var terminatedByUs = false

    var wasTerminatedByUs: Bool { lock.lock(); defer { lock.unlock() }; return terminatedByUs }
    var pid: Int32 { child.pid }

    init(child: ChildProcessHandle, router: OutputRouter) {
        self.child = child; self.router = router
        Task { [child, router] in _ = await child.wait(); router.finish() }
    }

    func interrupt() { if child.isRunning { child.interrupt() } }

    func terminate() {
        lock.lock(); terminatedByUs = true; lock.unlock()
        child.terminate()
    }

    func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool {
        await router.wait(for: needle, timeout: timeout)
    }

    func wait() async -> CommandResult {
        let r = await child.wait()
        return CommandResult(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr, timedOut: r.timedOut)
    }
}

/// The JDK that `/usr/libexec/java_home` picks, looked up once. Maestro runs on the JVM and fails with
/// "Unable to locate a Java Runtime" when JAVA_HOME and PATH don't lead to one.
public enum JavaHome {
    public static let resolved: String? = {
        let tool = "/usr/libexec/java_home"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 && path.hasPrefix("/") ? path : nil
    }()
}

/// The newest Xcode in /Applications, used as DEVELOPER_DIR for xcodebuild and xcrun when none is
/// set. xcode-select often still points at an older Xcode that cannot see the newest simulator
/// runtimes, which leaves xcode_build with no eligible destination.
public enum DeveloperDir {
    public static let newest: String? = pick(from: "/Applications")

    static func pick(from folder: String) -> String? {
        let apps = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }
        let versioned: [(version: [Int], beta: Bool, path: String)] = apps.compactMap { app in
            let plist = folder + "/" + app + "/Contents/Info.plist"
            let developer = folder + "/" + app + "/Contents/Developer"
            guard FileManager.default.fileExists(atPath: developer + "/usr/bin/xcodebuild"),
                  let info = NSDictionary(contentsOfFile: plist),
                  let v = info["CFBundleShortVersionString"] as? String else { return nil }
            return (v.split(separator: ".").compactMap { Int($0) }, app.lowercased().contains("beta"), developer)
        }
        // Highest version wins; a release beats a beta of the same version.
        return versioned.max { a, b in
            a.version.lexicographicallyPrecedes(b.version) || (a.version == b.version && a.beta && !b.beta)
        }?.path
    }
}
