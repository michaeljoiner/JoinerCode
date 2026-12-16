import Foundation

/// Google's apksim (droidsim): one Android app run natively on the Mac, with the Android 17 framework on a
/// Mac build of ART and the system services faked in the app's own process. About 0.3 GB and 2 seconds
/// to open, against several GB and a minute for an emulator. No Play Services, camera or window blur.
///
/// JoinerCode names a running app `apksim:<instance>` (the instance is droidsim's data sandbox under
/// ~/.apksim/run, by default the app's package name) and drives it with droidsim's own commands. Its adb
/// bridge (`apksim adbd`) installs and starts apps but refuses screencap and uiautomator and drops
/// `input`, so the adb tools would not work against it. `Adb` routes `apksim:` serials here.
///
/// It is experimental: it runs only through the Android CLI (`android apksim`, behind ANDROID_CLI_APKSIM=1),
/// and the bundled binary refuses to start any other way.
public struct ApkSim: Sendable {
    public let runner: any CommandRunner
    public init(runner: any CommandRunner = ProcessRunner()) { self.runner = runner }

    public static let prefix = "apksim:"
    public static let installHint = "Install the Android CLI: curl -fsSL https://dl.google.com/android/cli/latest/darwin_arm64/install.sh | bash "
        + "(the first apksim run then downloads about 280 MB)."

    /// The Android CLI (`android`) is where the runner looks for tools. apksim itself downloads on first use.
    public static var isInstalled: Bool {
        ProcessRunner().searchPaths.contains { FileManager.default.isExecutableFile(atPath: $0 + "/android") }
    }

    public static func isApkSim(_ serial: String) -> Bool { serial.hasPrefix(prefix) }
    public static func serial(instance: String) -> String { prefix + instance }
    public static func instance(of serial: String) -> String { String(serial.dropFirst(prefix.count)) }

    /// Instance names reach droidsim's command line and a path under ~/.apksim/run.
    public static func isValidInstance(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.first != "." && s.first != "-"
            && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    public static var runRoot: String { NSHomeDirectory() + "/.apksim/run" }

    // MARK: Running instances

    /// Instances whose control socket accepts a connection. droidsim leaves the socket file behind when an
    /// app exits, so the file alone proves nothing. A connect is cheap and starts no process, so this can
    /// back `adb devices`.
    public static func runningInstances(root: String = runRoot) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else { return [] }
        return names.filter { isValidInstance($0) && socketAnswers(root + "/" + $0 + "/control.sock") }.sorted()
    }

    static func socketAnswers(_ path: String) -> Bool {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) == 0 }
        }
    }

    /// Running instances as adb would list them.
    public static func devices(root: String = runRoot) -> [AdbDevice] {
        runningInstances(root: root).map { AdbDevice(serial: serial(instance: $0), state: "device", model: "apksim", product: "droidsim") }
    }

    // MARK: Commands

    func spec(_ args: [String], timeout: TimeInterval? = 60) -> CommandSpec {
        CommandSpec("android", ["apksim", "--"] + args, environment: ["ANDROID_CLI_APKSIM": "1"], timeout: timeout)
    }

    @discardableResult
    func run(_ args: [String], timeout: TimeInterval? = 60) async throws -> CommandResult {
        let r = try await runner.run(spec(args, timeout: timeout))
        if r.timedOut { throw AppDevError.timedOut(command: "android apksim -- " + args.joined(separator: " ")) }
        if r.exitCode == 3 {
            throw AppDevError.invalid("The apksim app is not running any more. Start it again with emu_run_apk.")
        }
        if r.exitCode != 0 {
            throw AppDevError.commandFailed(command: "android apksim -- " + (args.first ?? ""), exitCode: r.exitCode,
                                            stderr: r.err.isEmpty ? r.out : r.err)
        }
        return r
    }

    func instanceArgs(_ serial: String) throws -> [String] {
        let name = Self.instance(of: serial)
        guard Self.isValidInstance(name) else { throw AppDevError.invalid("'\(serial.prefix(80))' is not an apksim device name") }
        return ["--instance", name]
    }

    public func screenshot(_ serial: String) async throws -> Data {
        let r = try await run(["screenshot"] + (try instanceArgs(serial)) + ["-"], timeout: 30)
        guard r.stdout.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { throw AppDevError.parse("apksim screenshot output is not a PNG") }
        return r.stdout
    }

    public func tap(_ serial: String, x: Int, y: Int) async throws {
        try await run(["input"] + (try instanceArgs(serial)) + ["tap", "\(x)", "\(y)"], timeout: 30)
    }

    public func swipe(_ serial: String, fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Int) async throws {
        try await run(["input"] + (try instanceArgs(serial)) + ["swipe", "\(fromX)", "\(fromY)", "\(toX)", "\(toY)", "\(max(1, durationMs))"],
                      timeout: 30 + Double(durationMs) / 1000)
    }

    /// Text through droidsim's host IME (any Unicode). It goes to the focused field; with none it becomes key events.
    public func text(_ serial: String, _ text: String) async throws {
        try await run(["input"] + (try instanceArgs(serial)) + ["text", text], timeout: 30)
    }

    /// `KEYCODE_BACK` and `BACK` both work; droidsim takes the short name or a number.
    public func key(_ serial: String, _ key: String) async throws {
        try await run(["input"] + (try instanceArgs(serial)) + ["key", Self.keyName(key)], timeout: 20)
    }

    public static func keyName(_ key: String) -> String {
        let k = key.uppercased()
        return k.hasPrefix("KEYCODE_") ? String(k.dropFirst(8)) : k
    }

    /// Views and Compose semantics of every window, top window last, as uiautomator would give them.
    public func dumpUI(_ serial: String) async throws -> [AndroidNode] {
        let r = try await run(["ctl", Self.instance(of: serial), "dump-views"], timeout: 30)
        return try ApkSimViews.parse(r.stdout)
    }

    public func startActivity(_ serial: String, _ intentArgs: [String]) async throws {
        try await run(["am"] + (try instanceArgs(serial)) + ["start"] + intentArgs, timeout: 30)
    }

    public func forceStop(_ serial: String, package: String) async throws {
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        try await run(["am"] + (try instanceArgs(serial)) + ["force-stop", package], timeout: 30)
    }

    public func install(_ serial: String, apkPath: String) async throws {
        try await run(["install"] + (try instanceArgs(serial)) + [apkPath], timeout: 300)
    }

    public func setNight(_ serial: String, _ on: Bool) async throws {
        try await run(["ctl", Self.instance(of: serial), "night", on ? "yes" : "no"], timeout: 20)
    }

    public func logcat(_ serial: String, lines: Int, filter: [String]) async throws -> String {
        try await run(["logcat"] + (try instanceArgs(serial)) + ["-t", "\(max(1, lines))"] + filter, timeout: 40).out
    }

    public func quit(_ serial: String) async throws {
        try await run(["ctl", Self.instance(of: serial), "quit"], timeout: 20)
    }

    // MARK: Start

    public struct Start: Sendable {
        public var instance: String?
        public var window = false
        public var fresh = false
        public var profile: String?
        public var timeout: TimeInterval = 90
        public init(instance: String? = nil, window: Bool = false, fresh: Bool = false, profile: String? = nil) {
            self.instance = instance; self.window = window; self.fresh = fresh; self.profile = profile
        }
    }

    /// The APK's package name, which is also the instance apksim gives it. Read with the SDK's aapt2; nil
    /// without build-tools.
    public func packageName(apkPath: String, sdkPath: String) async -> String? {
        let tools = sdkPath + "/build-tools"
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: tools)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        guard let aapt = versions.map({ "\(tools)/\($0)/aapt2" }).first(where: FileManager.default.isExecutableFile),
              let r = try? await runner.run(CommandSpec(aapt, ["dump", "packagename", apkPath], timeout: 20)), r.exitCode == 0 else { return nil }
        let name = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isValidInstance(name) && SafeInput.isValidPackage(name) ? name : nil
    }

    /// Waits for an instance that was told to quit to close its control socket.
    public static func waitUntilGone(_ instance: String, within seconds: TimeInterval = 10, root: String = runRoot) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while runningInstances(root: root).contains(instance) {
            guard Date() < deadline, (try? await Task.sleep(for: .milliseconds(200))) != nil else { return false }
        }
        return true
    }

    public static let profiles: Set<String> = ["phone", "phone-small", "foldable", "tablet", "tv", "wear", "auto"]

    /// Installs (if new or changed) and starts the APK, and waits for its control socket. Returns the
    /// `apksim:` serial and the process, which runs until the app quits. The first run downloads apksim.
    /// `package` is the instance to expect when the options name none, so two apps starting at once can't
    /// be mistaken for each other; without it the first new instance is taken.
    public func start(apkPath: String, options o: Start = Start(), package: String? = nil, root: String = runRoot) async throws -> (serial: String, process: any RunningCommand) {
        guard FileManager.default.fileExists(atPath: apkPath) else { throw AppDevError.invalid("No file at \(apkPath)") }
        var args = [apkPath, o.window ? "--window" : "--headless"]
        if let i = o.instance {
            guard Self.isValidInstance(i) else { throw AppDevError.invalid("instance must be letters, digits, dots, dashes and underscores") }
            args += ["--instance", i]
        }
        if o.fresh { args.append("--fresh") }
        if let p = o.profile {
            guard Self.profiles.contains(p) else { throw AppDevError.invalid("profile must be one of " + Self.profiles.sorted().joined(separator: ", ")) }
            args += ["--profile", p]
        }
        let before = Set(Self.runningInstances(root: root))
        let expected = o.instance ?? package
        if let i = expected, before.contains(i) { throw AppDevError.invalid("apksim instance \(i) is already running (\(Self.serial(instance: i))).") }
        let process = try await runner.start(spec(args, timeout: nil))
        let ended = EndFlag()
        let watcher = Task { let r = await process.wait(); await ended.set(r) }
        let deadline = Date().addingTimeInterval(o.timeout)
        while Date() < deadline {
            if let r = await ended.result {
                throw AppDevError.commandFailed(command: "android apksim -- \((apkPath as NSString).lastPathComponent)", exitCode: r.exitCode,
                                                stderr: Self.startFailure(r))
            }
            let now = Self.runningInstances(root: root)
            let found = expected.map { now.contains($0) ? $0 : nil } ?? now.first { !before.contains($0) }
            // The socket opens before the app has a main looper ("not an app process"); it is ready once
            // its views can be read.
            if let found, (try? await dumpUI(Self.serial(instance: found)))?.isEmpty == false {
                return (Self.serial(instance: found), process)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        process.terminate()
        watcher.cancel()
        throw AppDevError.timedOut(command: "android apksim -- \((apkPath as NSString).lastPathComponent) (no running app after \(Int(o.timeout)) s)")
    }

    /// The lines that explain a failed start, without the engine's startup chatter.
    static func startFailure(_ r: CommandResult) -> String {
        let all = (r.err + "\n" + r.out).split(whereSeparator: \.isNewline).map(String.init)
        let useful = all.filter { l in
            !l.contains(" I ") && !l.contains(" D ") && !l.contains(" V ") && !l.contains("Aconfig") && !l.contains("boot class path")
        }
        let reason = ["2": "it couldn't start (not an APK, unsupported ABI, minSdk too high, no launcher activity, or install failure)",
                      "1": "the app crashed", "3": "the app stopped responding (ANR)"][String(r.exitCode)] ?? "exit \(r.exitCode)"
        return reason + ". " + useful.suffix(12).joined(separator: "\n")
    }

    private actor EndFlag {
        var result: CommandResult?
        func set(_ r: CommandResult) { result = r }
    }
}

/// droidsim's `ctl <instance> dump-views` JSON as uiautomator nodes.
public enum ApkSimViews {
    public static func parse(_ data: Data) throws -> [AndroidNode] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let windows = obj["windows"] as? [[String: Any]] else {
            throw AppDevError.parse("apksim dump-views output is not the expected JSON")
        }
        return windows.compactMap { w in
            let pkg = (w["title"] as? String).flatMap { $0.split(separator: "/").first.map(String.init) } ?? ""
            return (w["root"] as? [String: Any]).flatMap { node($0, package: pkg) }
        }
    }

    static func node(_ n: [String: Any], package: String) -> AndroidNode? {
        if (n["visibility"] as? String).map({ $0 != "VISIBLE" }) == true { return nil }
        if n["shown"] as? Bool == false { return nil }
        var frame: UIFrame?
        if let b = n["bounds"] as? [Double], b.count == 4 { frame = UIFrame(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]) }
        else if let b = n["bounds"] as? [Int], b.count == 4 {
            frame = UIFrame(x: Double(b[0]), y: Double(b[1]), width: Double(b[2] - b[0]), height: Double(b[3] - b[1]))
        }
        let kids = (n["children"] as? [[String: Any]] ?? []).compactMap { node($0, package: package) }
        return AndroidNode(
            text: n["text"] as? String ?? "",
            resourceID: n["resourceId"] as? String ?? "",
            contentDescription: (n["contentDescription"] ?? n["contentDesc"]) as? String ?? "",
            className: n["class"] as? String ?? "",
            package: package,
            clickable: n["clickable"] as? Bool ?? false,
            enabled: n["enabled"] as? Bool ?? true,
            bounds: frame,
            children: kids)
    }
}

/// The apksim processes this daemon started, so emu_shutdown, idle shutdown and session cleanup can stop
/// one whose app ignores `ctl quit`, and so an agent's resolveSerial finds its own instance first.
public actor ApkSimRuns {
    public static let shared = ApkSimRuns()
    struct Run {
        let process: any RunningCommand
        let owner: String?
        var lastUsed: Date
    }
    private var runs: [String: Run] = [:]

    public init() {}

    public func add(_ serial: String, process: any RunningCommand, owner: String?, at now: Date = .now) {
        runs[serial] = Run(process: process, owner: owner, lastUsed: now)
    }
    public func owner(_ serial: String) -> String? { runs[serial]?.owner }
    public func lastUsed(_ serial: String) -> Date? { runs[serial]?.lastUsed }
    public func touch(_ serial: String, at now: Date = .now) { runs[serial]?.lastUsed = now }
    public var isEmpty: Bool { runs.isEmpty }

    /// Serials idle for at least `idleFor`, plus how long until the next one would expire (nil when none is waiting).
    public func idle(for idleFor: Duration, now: Date = .now) -> (expired: [String], next: Duration?) {
        let c = idleFor.components
        let limit = Double(c.seconds) + Double(c.attoseconds) / 1e18
        var expired: [String] = []
        var next: TimeInterval?
        for (serial, run) in runs {
            let left = limit - now.timeIntervalSince(run.lastUsed)
            if left <= 0 { expired.append(serial) } else { next = min(next ?? left, left) }
        }
        return (expired.sorted(), next.map { .seconds($0) })
    }

    /// Removes and returns every run owned by `owner`, sorted by serial.
    public func takeOwned(by owner: String) -> [(serial: String, process: any RunningCommand)] {
        let keys = runs.filter { $0.value.owner == owner }.map(\.key).sorted()
        return keys.compactMap { k in runs.removeValue(forKey: k).map { (k, $0.process) } }
    }

    /// The app quit or crashed on its own: forgets its run, unless the serial was started again since.
    public func ended(_ serial: String, pid: Int32) {
        if runs[serial]?.process.pid == pid { runs[serial] = nil }
    }

    /// Serials running now, with the session that started each.
    public var owned: [String] { runs.filter { $0.value.owner != nil }.keys.sorted() }
    public func serials(ownedBy owner: String) -> [String] { runs.filter { $0.value.owner == owner }.keys.sorted() }

    /// Removes the record and returns the process, for a last-resort terminate.
    public func remove(_ serial: String) -> (any RunningCommand)? { runs.removeValue(forKey: serial)?.process }
}
