import Foundation
import JoinerProcess

/// The Android command-line tools the panel uses, found without a shell.
enum AndroidTooling {
    /// The SDK folder: ANDROID_HOME, ANDROID_SDK_ROOT, else ~/Library/Android/sdk.
    static func sdkRoot(environment env: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        for k in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] { if let v = env[k], !v.isEmpty { return v } }
        return home + "/Library/Android/sdk"
    }

    /// adb, the SDK's first: the daemon's tools and the preview use the same server version that way.
    /// (Two adb versions take turns killing each other's server.)
    static func adbCandidates(environment env: [String: String], home: String) -> [String] {
        var c: [String] = []
        for k in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] { if let v = env[k], !v.isEmpty { c.append(v + "/platform-tools/adb") } }
        return c + [home + "/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
    }

    static func emulatorPath(environment env: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        sdkRoot(environment: env, home: home) + "/emulator/emulator"
    }

    /// The scrcpy binary (to ask its version) and the server it ships. SCRCPY_SERVER_PATH names the server
    /// as scrcpy itself honours it; otherwise it sits in share/scrcpy beside the binary's prefix.
    static func scrcpyCandidates(environment env: [String: String]) -> (binaries: [String], servers: [String]) {
        var servers: [String] = []
        if let s = env["SCRCPY_SERVER_PATH"], !s.isEmpty { servers.append(s) }
        let prefixes = ["/opt/homebrew", "/usr/local"]
        return (prefixes.map { $0 + "/bin/scrcpy" }, servers + prefixes.map { $0 + "/share/scrcpy/scrcpy-server" })
    }

    static func first(_ paths: [String], executable: Bool) -> String? {
        let fm = FileManager.default
        return paths.first { executable ? fm.isExecutableFile(atPath: $0) : fm.isReadableFile(atPath: $0) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var adbCache: (path: String?, at: ContinuousClock.Instant)?

    /// adb, looked up once (a miss is retried after a minute).
    static func adb() -> String? {
        if let c = lock.withLock({ adbCache }), c.path != nil || ContinuousClock.now - c.at < .seconds(60) { return c.path }
        let found = first(adbCandidates(environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory()), executable: true)
        lock.withLock { adbCache = (found, .now) }
        return found
    }

    /// Runs adb with `args`; stdout on success, nil otherwise.
    static func adb(_ args: [String], timeout: Duration = .seconds(20)) async -> Data? {
        guard let adb = adb() else { return nil }
        let r = await ChildProcess.run(ChildProcessSpec(executable: adb, arguments: args, timeout: timeout))
        return r.succeeded ? r.stdout : nil
    }

    // MARK: scrcpy

    enum ScrcpyStatus: Equatable, Sendable {
        case ready(server: String, version: Scrcpy.Version)
        case missing
        case unsupported(Scrcpy.Version)
        case unknownVersion
    }

    nonisolated(unsafe) private static var scrcpyCache: ScrcpyStatus?

    /// Whether a scrcpy whose protocol this client speaks is installed. Asked once per run.
    static func scrcpy() async -> ScrcpyStatus {
        if let c = lock.withLock({ scrcpyCache }) { return c }
        let s = await detectScrcpy()
        lock.withLock { scrcpyCache = s }
        return s
    }

    private static func detectScrcpy() async -> ScrcpyStatus {
        let env = ProcessInfo.processInfo.environment
        let c = scrcpyCandidates(environment: env)
        guard let server = first(c.servers, executable: false) else { return .missing }
        // The server must be told the exact version it is; the client binary beside it reports that.
        var version: Scrcpy.Version?
        if let bin = first(c.binaries, executable: true) {
            let r = await ChildProcess.run(ChildProcessSpec(executable: bin, arguments: ["--version"], timeout: .seconds(5)))
            version = Scrcpy.parseVersionOutput(r.stdoutText + "\n" + r.stderrText)
        }
        if version == nil { version = versionFromServerPath(server) }
        guard let version else { return .unknownVersion }
        return Scrcpy.isSupported(version) ? .ready(server: server, version: version) : .unsupported(version)
    }

    /// Homebrew keeps the server under Cellar/scrcpy/<version>/, which the share symlink points into.
    static func versionFromServerPath(_ path: String) -> Scrcpy.Version? {
        let real = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? path
        let resolved = URL(fileURLWithPath: real, relativeTo: URL(fileURLWithPath: (path as NSString).deletingLastPathComponent)).standardizedFileURL.path
        return versionInCellarPath(resolved) ?? versionInCellarPath(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
    }

    static func versionInCellarPath(_ path: String) -> Scrcpy.Version? {
        let parts = path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: "scrcpy"), i > 0, parts[i - 1] == "Cellar", i + 1 < parts.count else { return nil }
        return Scrcpy.Version(parts[i + 1])
    }

    // MARK: Serials

    nonisolated(unsafe) private static var avdSerials: [String: (serial: String, checked: ContinuousClock.Instant)] = [:]

    /// The adb serial for a device id from the lease list. Emulators booted through a lease are listed as
    /// `avd:<name>`; that is looked up among the running emulators by asking each its AVD name.
    static func serial(for id: String) async -> String? {
        guard id.hasPrefix("avd:") else { return id }
        let avd = String(id.dropFirst(4))
        if let c = lock.withLock({ avdSerials[avd] }) {
            // Trusted for half a minute, then checked again (a serial is reused when an emulator restarts).
            if ContinuousClock.now - c.checked < .seconds(30) { return c.serial }
            if await isOnline(c.serial) {
                lock.withLock { avdSerials[avd] = (c.serial, .now) }
                return c.serial
            }
        }
        guard let out = await adb(["devices"]) else { return nil }
        for serial in parseOnlineSerials(String(decoding: out, as: UTF8.self)) where serial.hasPrefix("emulator-") {
            if await avdName(serial: serial) == avd {
                lock.withLock { avdSerials[avd] = (serial, .now) }
                return serial
            }
        }
        return nil
    }

    /// The AVD a running emulator was started from (`adb emu avd name`).
    static func avdName(serial: String) async -> String? {
        guard serial.hasPrefix("emulator-"), let out = await adb(["-s", serial, "emu", "avd", "name"], timeout: .seconds(10)) else { return nil }
        return parseAVDName(String(decoding: out, as: UTF8.self))
    }

    static func parseAVDName(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && $0 != "OK" && !$0.hasPrefix("KO") }
    }

    private static func isOnline(_ serial: String) async -> Bool {
        guard let out = await adb(["-s", serial, "get-state"], timeout: .seconds(5)) else { return false }
        return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "device"
    }

    /// Serials in state "device" from `adb devices`.
    static func parseOnlineSerials(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, parts[1] == "device", !line.hasPrefix("List of") else { return nil }
            return String(parts[0])
        }
    }

    /// AVD names from `emulator -list-avds`, falling back to the .ini files when the emulator is missing.
    static func listAVDs() async -> [AndroidAVD] {
        let home = AndroidAVDCatalog.avdHome()
        let emulator = emulatorPath()
        if FileManager.default.isExecutableFile(atPath: emulator) {
            let r = await ChildProcess.run(ChildProcessSpec(executable: emulator, arguments: ["-list-avds"], timeout: .seconds(20)))
            if r.succeeded {
                let names = AndroidAVDCatalog.parseListAVDs(r.stdoutText)
                return names.map { AndroidAVDCatalog.load($0, home: home) ?? AndroidAVD(name: $0) }
            }
        }
        return AndroidAVDCatalog.all(home: home)
    }

    // MARK: Folding

    /// The AVD behind a device id from the lease list (`avd:<name>`, an emulator serial, or a lease
    /// named for its AVD). Nil for real devices and AVDs without files.
    static func avd(forDevice id: String, name: String? = nil) async -> AndroidAVD? {
        var found = await Task.detached { () -> AndroidAVD? in
            if id.hasPrefix("avd:") { return AndroidAVDCatalog.load(String(id.dropFirst(4))) }
            return name.flatMap { AndroidAVDCatalog.load($0) }
        }.value
        if found == nil, let serial = await serial(for: id), serial.hasPrefix("emulator-"), let avdName = await avdName(serial: serial) {
            found = await Task.detached { AndroidAVDCatalog.load(avdName) }.value
        }
        return found
    }

    /// Sets a foldable emulator's posture through its console and waits (up to `settle`) until the
    /// device reports the matching device state: the hinge moves at once, the state follows a second or
    /// two later. Nil on success, else what went wrong.
    static func setPosture(_ p: AndroidPosture, device id: String, settle: Duration = .seconds(6)) async -> String? {
        guard let serial = await serial(for: id) else { return "The emulator is not reachable over adb." }
        let out = await adb(["-s", serial] + p.consoleArguments, timeout: .seconds(15))
        let text = out.map { String(decoding: $0, as: UTF8.self) } ?? "KO: adb emu failed"
        if text.contains("KO") { return "Could not change the fold: \(AndroidScreenSession.lastLine(text))" }
        // An image without device states (older ones) can't be checked: the console's OK stands.
        guard await devicePosture(serial: serial) != nil else { return nil }
        let deadline = ContinuousClock.now + settle
        var now: AndroidPosture?
        repeat {
            try? await Task.sleep(for: .milliseconds(250))
            now = await devicePosture(serial: serial)
            if now == p { return nil }
        } while ContinuousClock.now < deadline
        return "The device did not reach \(p.title.lowercased()) (it reports \(now?.title.lowercased() ?? "an unknown state"))."
    }

    nonisolated(unsafe) private static var stateNames: [String: [Int: String]] = [:]

    /// The fold posture the device itself reports (`cmd device_state print-state`, named through
    /// `print-states`). Nil when it has no device states or the state is not a fold posture.
    static func devicePosture(device id: String) async -> AndroidPosture? {
        guard let serial = await serial(for: id) else { return nil }
        return await devicePosture(serial: serial)
    }

    static func devicePosture(serial: String) async -> AndroidPosture? {
        var names = lock.withLock { stateNames[serial] }
        if names == nil {
            guard let out = await adb(["-s", serial, "shell", "cmd", "device_state", "print-states"], timeout: .seconds(10)) else { return nil }
            names = parseDeviceStates(String(decoding: out, as: UTF8.self))
            if names?.isEmpty == false { lock.withLock { stateNames[serial] = names } }
        }
        guard let names, !names.isEmpty,
              let out = await adb(["-s", serial, "shell", "cmd", "device_state", "print-state"], timeout: .seconds(10)),
              let id = Int(String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              let name = names[id] else { return nil }
        return posture(stateName: name)
    }

    /// `DeviceState{identifier=1, name='CLOSED', ...}` lines to identifier and name.
    static func parseDeviceStates(_ text: String) -> [Int: String] {
        var out: [Int: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let i = line.range(of: "identifier="), let n = line.range(of: "name='") else { continue }
            let id = Int(line[i.upperBound...].prefix { $0.isNumber })
            let name = line[n.upperBound...].prefix { $0 != "'" }
            if let id { out[id] = String(name) }
        }
        return out
    }

    static func posture(stateName: String) -> AndroidPosture? {
        switch stateName.uppercased() {
        case "CLOSED", "FOLDED": .closed
        case "HALF_OPENED", "HALF_OPEN", "HALF_FOLDED": .halfOpen
        case "OPENED", "OPEN", "UNFOLDED": .open
        case "FLIPPED": .flipped
        case "TENT": .tent
        default: nil
        }
    }
}
