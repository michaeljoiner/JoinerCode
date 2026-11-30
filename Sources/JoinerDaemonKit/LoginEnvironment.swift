import Foundation
import JoinerProcess

public enum LoginEnvironment {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: String?

    /// The login PATH, resolved once via `/bin/zsh -lic 'echo $PATH'`. Safe to call from any thread.
    public static var cachedPATH: String {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let resolved = resolve()
        cached = resolved
        return resolved
    }

    public static func prime(_ path: String) {
        lock.lock(); cached = path; lock.unlock()
    }

    nonisolated(unsafe) private static var lastRefresh: Date?

    /// Resolves the login PATH again (a tool installed after the daemon started). Blocks for up to
    /// 5 s, so call it off the daemon queue. Returns the new PATH.
    @discardableResult
    public static func refresh() -> String {
        let resolved = resolve()
        lock.lock(); cached = resolved; lastRefresh = Date(); lock.unlock()
        return resolved
    }

    /// `name`'s full path on the login PATH. When it isn't there, the PATH is resolved again (at most
    /// once a minute) before giving up, so a newly installed tool is found without a daemon restart.
    /// Blocks on a miss; call it off the daemon queue.
    public static func locate(_ name: String) -> String? {
        let first = PTY.resolveExecutable(name, path: cachedPATH)
        if first.contains("/") { return first }
        lock.lock()
        let recent = lastRefresh.map { Date().timeIntervalSince($0) < 60 } ?? false
        lock.unlock()
        guard !recent else { return nil }
        let again = PTY.resolveExecutable(name, path: refresh())
        return again.contains("/") ? again : nil
    }

    private static func resolve() -> String {
        let fallback = [ProcessInfo.processInfo.environment["PATH"], "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
            .compactMap { $0 }.joined(separator: ":")
        // Its own process group with a 5 s timeout for the whole group, and a return even when
        // something the rc files start in the background inherits stdout and keeps the pipe open.
        let result = ChildProcess.runBlocking(ChildProcessSpec(
            executable: "/bin/zsh", arguments: ["-lic", "echo $PATH"],
            timeout: .seconds(5), outputLimit: 64 << 10, killGrace: .milliseconds(500)))
        guard result.launchError == nil else { return fallback }
        return parsePATH(result.stdout) ?? fallback
    }

    /// The last line of the shell's output that looks like a PATH (rc files may print banners first).
    static func parsePATH(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline).map(String.init)
            .last { $0.contains("/") }?
            .trimmingCharacters(in: .whitespaces)
    }
}
