import Foundation
import ServiceManagement
import CoreServices

/// Start at login. Two parts:
/// - `joinerd` as a per-user launchd agent (~/Library/LaunchAgents), so the daemon and its embedded
///   Tailscale node come up at login without the window, and launchd restarts it if it crashes.
/// - The app itself as a login item (`SMAppService.mainApp`).
/// On by default. A plain plist is used for the daemon instead of `SMAppService.agent`: the plist points
/// at the build the app runs from (build/ or a copy elsewhere), and a running daemon is never stopped
/// to swap it. `ProgramArguments` names joinerd inside its helper app (`DaemonLauncher.daemonPath`).
enum LoginItems {
    static let defaultsKey = "startAtLogin"
    static let label = "com.joinercode.joinerd"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/\(label).plist")
    }

    private static var domain: String { "gui/\(getuid())" }

    /// Brings the system in line with the setting. Called at launch and when the switch changes.
    /// Never touches a running daemon: a new agent only takes over at the next login or restart.
    static func apply(enabled: Bool = isEnabled) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }   // not from SwiftPM test runs
        registerHelperApp()
        UserDefaults.standard.set(enabled, forKey: defaultsKey)
        if enabled {
            installAgent()
            if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
        } else {
            removeAgent()
            if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        }
    }

    /// Tells Launch Services where joinerd's helper app is now. Privacy & Security looks its name and icon
    /// up there; a build made under another name and then moved (JoinerCode-next.app swapped in) left
    /// the row as a bare "joinerd" with a blank icon. Cheap, and safe to repeat.
    static func registerHelperApp() {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/JoinerCode Agents.app")
        guard FileManager.default.fileExists(atPath: helper.path) else { return }
        LSRegisterURL(helper as CFURL, true)
    }

    /// True when launchd knows the daemon agent.
    static var agentLoaded: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    /// Starts the daemon through launchd, so it is supervised. False when the agent isn't installed.
    /// Installs the agent first when needed (the first run, or after it was booted out), so even the
    /// first daemon of a session is supervised.
    static func kickstartDaemon() -> Bool {
        guard isEnabled, Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        installAgent()
        guard agentLoaded else { return false }
        // Nothing answers, so nothing is stopped: a job still naming another path (an older layout, a
        // moved app) is reloaded from the plist, which also starts it (RunAtLoad).
        if loadedProgramIsStale { return reload() }
        return launchctl(["kickstart", "\(domain)/\(label)"]) == 0
    }

    /// Restart service (Settings, banners): restarts the daemon through launchd. When the loaded job
    /// still names another program than the plist (the app moved, or an older build ran joinerd from
    /// another path), it is reloaded instead, so the daemon always runs from this app's helper and macOS
    /// keeps one permission row for it.
    static func restartDaemon() {
        guard isEnabled, Bundle.main.bundlePath.hasSuffix(".app") else {
            launchctl(["kickstart", "-k", "\(domain)/\(label)"])
            return
        }
        installAgent()
        if loadedProgramIsStale { reload() } else { launchctl(["kickstart", "-k", "\(domain)/\(label)"]) }
    }

    /// The program launchd runs for the job now (`launchctl print`), nil when it isn't loaded.
    static var loadedProgram: String? {
        guard let out = launchctlOutput(["print", "\(domain)/\(label)"]) else { return nil }
        return programLine(in: out)
    }

    /// `program = /path` from `launchctl print` output.
    static func programLine(in printOut: String) -> String? {
        for line in printOut.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("program = ") { return String(t.dropFirst("program = ".count)) }
        }
        return nil
    }

    private static var loadedProgramIsStale: Bool {
        guard let want = DaemonLauncher.daemonPath(), let have = loadedProgram else { return false }
        return have != want
    }

    /// bootout returns before launchd has let go of the job; a bootstrap then fails with an I/O error
    /// and the daemon stays down. So wait for the job to go (the daemon stops its agents first, a few
    /// seconds), then load it, trying again briefly. Only on an explicit restart or with no daemon up.
    @discardableResult
    private static func reload() -> Bool {
        launchctl(["bootout", "\(domain)/\(label)"])
        for _ in 0..<60 where agentLoaded { usleep(250_000) }
        for attempt in 0..<8 {
            if launchctl(["bootstrap", domain, plistURL.path]) == 0 || agentLoaded { return true }
            usleep(attempt < 3 ? 500_000 : 1_000_000)
        }
        return false
    }

    private static func launchctlOutput(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    static func agentPlist(daemonPath: String, logPath: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [daemonPath],
            "RunAtLoad": true,
            // Restart after a crash; a clean exit (quit, update, a second copy finding the first) stays down.
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            // Not Interactive: that turns off timer coalescing, and the embedded Tailscale node's Go
            // timers then cost about 25 times more idle CPU (measured 0.45 s vs 0.02 s a minute).
            "ProcessType": "Standard",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": logPath,
            // Its own file: the embedded Tailscale node and the runtime write there, not the app log.
            "StandardErrorPath": (logPath as NSString).deletingPathExtension + ".stderr.log",
            "EnvironmentVariables": DaemonLauncher.daemonEnvironment(base: [:]),
        ]
    }

    private static func installAgent() {
        guard let daemon = DaemonLauncher.daemonPath(), daemon.contains(".app/") else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: DaemonLauncher.logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = agentPlist(daemonPath: daemon, logPath: DaemonLauncher.logURL.path)
        let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let changed = data != nil && (try? Data(contentsOf: plistURL)) != data
        // A changed plist (the app moved, new settings) takes effect at the next login or daemon start
        // through launchd. Never bootout here: that would stop the running daemon and its agents.
        if changed, let data { try? data.write(to: plistURL, options: .atomic) }
        if !agentLoaded { launchctl(["bootstrap", domain, plistURL.path]) }
    }

    private static func removeAgent() {
        // bootout would stop the running daemon and its agents. Deleting the plist is enough: launchd
        // forgets the job at logout and nothing starts at the next login.
        try? FileManager.default.removeItem(at: plistURL)
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
