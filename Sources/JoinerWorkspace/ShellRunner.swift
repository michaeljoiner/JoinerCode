import Foundation
import JoinerProcess

public struct ShellResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    /// Killed because it ran past its timeout (`exitCode` is then 128 + the signal).
    public var timedOut: Bool
    /// Output went past the runner's cap and its middle was dropped.
    public var truncated: Bool
    public init(exitCode: Int32 = 0, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false, truncated: Bool = false) {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
        self.timedOut = timedOut; self.truncated = truncated
    }
    public init(exitCode: Int32 = 0, out: String, err: String = "") {
        self.init(exitCode: exitCode, stdout: Data(out.utf8), stderr: Data(err.utf8))
    }
    public var out: String { String(decoding: stdout, as: UTF8.self) }
    public var err: String { String(decoding: stderr, as: UTF8.self) }
    public var ok: Bool { exitCode == 0 && !timedOut }
}

/// Runs an executable by name. Tests swap in a fake.
public protocol ShellRunner: Sendable {
    /// Throws `WorkspaceError.toolMissing` when the executable cannot be found.
    func run(_ executable: String, _ arguments: [String], cwd: String?, stdin: Data?, timeout: TimeInterval) async throws -> ShellResult
}

extension ShellRunner {
    public func run(_ executable: String, _ arguments: [String], cwd: String? = nil) async throws -> ShellResult {
        try await run(executable, arguments, cwd: cwd, stdin: nil, timeout: 60)
    }
}

/// Real runner: resolves executables on a PATH string (the daemon passes the login PATH). Runs through
/// `ChildProcess`: its own process group, SIGTERM then SIGKILL to the whole group on timeout or
/// cancellation, a cap on what is kept of each stream, and no thread parked per call.
public struct ProcessShellRunner: ShellRunner {
    private let pathProvider: @Sendable () -> String
    /// Bytes kept per stream. `git ls-files` on a big repo or a long CI log stays well under it; past it
    /// the middle is dropped and `ShellResult.truncated` is set.
    public static let outputLimit = 16 * 1024 * 1024

    public init(pathProvider: @escaping @Sendable () -> String) { self.pathProvider = pathProvider }

    public func run(_ executable: String, _ arguments: [String], cwd: String?, stdin: Data?, timeout: TimeInterval) async throws -> ShellResult {
        let path = pathProvider()
        guard let exe = Self.resolve(executable, path: path) else { throw WorkspaceError.toolMissing(executable) }
        try Task.checkCancellation()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GH_PROMPT_DISABLED"] = "1"
        env["NO_COLOR"] = "1"
        let spec = ChildProcessSpec(executable: exe, arguments: arguments, environment: env, currentDirectory: cwd,
                                    stdin: stdin, timeout: .milliseconds(Int64(max(timeout, 0.1) * 1000)),
                                    outputLimit: Self.outputLimit)
        let r = await ChildProcess.run(spec)
        if r.cancelled { throw CancellationError() }
        if r.exitCode == -1, let why = r.launchError { throw WorkspaceError.commandFailed(command: exe, message: why) }
        return ShellResult(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr,
                           timedOut: r.timedOut, truncated: r.truncatedBytes > 0)
    }

    static func resolve(_ name: String, path: String) -> String? {
        let fm = FileManager.default
        if name.contains("/") { return fm.isExecutableFile(atPath: name) ? name : nil }
        for dir in path.split(separator: ":") {
            let candidate = String(dir) + "/" + name
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
