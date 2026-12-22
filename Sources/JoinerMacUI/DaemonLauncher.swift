import Foundation
import Darwin
import JoinerProtocol
import JoinerCore

/// Starts the bundled `joinerd` when nothing answers on the daemon socket. The daemon is spawned in its
/// own session (setsid), so quitting or crashing the app never stops it or its agents.
enum DaemonLauncher {
    /// joinerd in its helper app (`Contents/Helpers/JoinerCode Agents.app`), then the `Contents/Helpers/joinerd` of
    /// older builds; falls back to a SwiftPM build during development. The real path inside the helper
    /// app, not the link beside it, so launchd and macOS's privacy checks see the bundle.
    static func daemonPath() -> String? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appending(path: "Contents/Helpers/JoinerCode Agents.app/Contents/MacOS/joinerd").path,
            Bundle.main.bundleURL.appending(path: "Contents/Helpers/joinerd").path,
            Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "joinerd").path ?? "",
            fm.currentDirectoryPath + "/.build/debug/joinerd",
            fm.currentDirectoryPath + "/.build/release/joinerd",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    static func isAnswering(socket: URL = JoinerWire.socketURL()) -> Bool {
        guard FileManager.default.fileExists(atPath: socket.path),
              let fd = try? UnixSocket.connect(path: socket.path) else { return false }
        close(fd)
        return true
    }

    /// Caps for the Go runtime inside the Tailscale node embedded in joinerd: it is most of the daemon's
    /// memory and threads. joinerd removes these from its own environment once Go has read them
    /// (`JOINER_GO_TUNED` lists what was set), so agents never inherit them. A value the user already
    /// set is left alone.
    static let goTuning: [String: String] = ["GOMAXPROCS": "2", "GOMEMLIMIT": "32MiB"]

    /// `base` plus the Go caps it doesn't set already.
    static func daemonEnvironment(base: [String: String]) -> [String: String] {
        var env = base
        var tuned: [String] = []
        for (k, v) in goTuning where env[k] == nil {
            env[k] = v
            tuned.append(k)
        }
        if !tuned.isEmpty { env["JOINER_GO_TUNED"] = tuned.sorted().joined(separator: ",") }
        return env
    }

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/JoinerCode/joinerd.log")
    }

    /// Returns true when a daemon answers already or was just started (it may need a moment to listen;
    /// the transport retries with backoff).
    @discardableResult
    static func ensureRunning() -> Bool {
        if isAnswering() { return true }
        // Under launchd when start at login is on, so a crash restarts it.
        if LoginItems.kickstartDaemon() { return true }
        guard let path = daemonPath() else { return false }
        let logDir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        // stderr apart, as under launchd (LoginItems): the tailnet runtime prints there.
        let stderrPath = (logURL.path as NSString).deletingPathExtension + ".stderr.log"
        posix_spawn_file_actions_addopen(&actions, 2, stderrPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?] = daemonEnvironment(base: ProcessInfo.processInfo.environment)
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        let rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)
        return rc == 0
    }
}
