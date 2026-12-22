import Foundation

public struct AdbDevice: Sendable, Equatable, Hashable, Identifiable {
    public var serial: String
    public var state: String           // device, offline, unauthorized
    public var model: String?
    public var product: String?
    public var transportID: String?
    public var id: String { serial }
    /// An emulator, or an app running under apksim (`apksim:<instance>`), which the emulator tools also drive.
    public var isEmulator: Bool { serial.hasPrefix("emulator-") || isApkSim }
    public var isApkSim: Bool { ApkSim.isApkSim(serial) }
    /// A real emulator started from an AVD.
    public var isAVD: Bool { serial.hasPrefix("emulator-") }
}

public struct AndroidNode: Sendable, Equatable, Codable {
    public var text: String
    public var resourceID: String
    public var contentDescription: String
    public var className: String
    public var package: String
    public var clickable: Bool
    public var enabled: Bool
    public var bounds: UIFrame?
    public var children: [AndroidNode]
    public var password: Bool?
    public var flattened: [AndroidNode] { [self] + children.flatMap(\.flattened) }
}

public struct Adb: Sendable {
    public let runner: any CommandRunner

    public init(runner: any CommandRunner = ProcessRunner()) { self.runner = runner }

    /// `apksim:` serials are apps run by apksim, driven with droidsim's own commands (see ApkSim).
    func apksim(_ serial: String) async -> ApkSim {
        await ApkSimRuns.shared.touch(serial)
        return ApkSim(runner: runner)
    }
    func sim(_ serial: String?) -> Bool { serial.map(ApkSim.isApkSim) ?? false }

    func spec(_ serial: String?, _ args: [String], timeout: TimeInterval? = 60) -> CommandSpec {
        CommandSpec("adb", (serial.map { ["-s", $0] } ?? []) + args, timeout: timeout)
    }
    @discardableResult
    func run(_ serial: String?, _ args: [String], timeout: TimeInterval? = 60) async throws -> CommandResult {
        try await runner.runChecked(spec(serial, args, timeout: timeout))
    }

    public func devices() async throws -> [AdbDevice] {
        Self.parseDevices(try await run(nil, ["devices", "-l"]).out) + ApkSim.devices()
    }

    public static func parseDevices(_ text: String) -> [AdbDevice] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let l = String(line)
            if l.hasPrefix("List of") || l.hasPrefix("*") || l.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            let parts = l.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { return nil }
            func kv(_ k: String) -> String? { parts.dropFirst(2).first { $0.hasPrefix(k + ":") }.map { String($0.dropFirst(k.count + 1)) } }
            return AdbDevice(serial: parts[0], state: parts[1], model: kv("model"), product: kv("product"),
                             transportID: kv("transport_id"))
        }
    }

    public func install(_ serial: String, apkPath: String, replace: Bool = true, grantPermissions: Bool = false) async throws {
        if sim(serial) { return try await apksim(serial).install(serial, apkPath: apkPath) }
        var a = ["install"]
        if replace { a.append("-r") }
        if grantPermissions { a.append("-g") }
        try await run(serial, a + [apkPath], timeout: 300)
    }
    public func uninstall(_ serial: String, package: String) async throws {
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        try await run(serial, ["uninstall", package])
    }
    public func clearData(_ serial: String, package: String) async throws {
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        try await run(serial, ["shell", "pm", "clear", package])
    }
    public func forceStop(_ serial: String, package: String) async throws {
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        if sim(serial) { return try await apksim(serial).forceStop(serial, package: package) }
        try await run(serial, ["shell", "am", "force-stop", package])
    }
    public func grant(_ serial: String, package: String, permission: String) async throws {
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        try SafeInput.require(SafeInput.isValidPermission(permission), "permission", permission)
        try await run(serial, ["shell", "pm", "grant", package, permission])
    }

    /// With `activity` uses `am start -n`; otherwise monkey launches the default LAUNCHER activity.
    public func launch(_ serial: String, package: String, activity: String? = nil) async throws {
        // `adb shell` re-parses its arguments on the device, so only plain identifiers get through.
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        if let activity { try SafeInput.require(SafeInput.isValidActivity(activity), "activity", activity) }
        if sim(serial) {
            // apksim runs one app per instance; am start brings its activity (or another exported one) up.
            let component = activity.map { "\(package)/\($0)" } ?? package
            return try await apksim(serial).startActivity(serial, activity == nil ? ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", component]
                                                                        : ["-n", component])
        }
        if let activity {
            try await run(serial, ["shell", "am", "start", "-n", "\(package)/\(activity)"])
        } else if let component = try await launcherActivity(serial, package: package) {
            try await run(serial, ["shell", "am", "start", "-n", component])
        } else {
            // Older images without `cmd package resolve-activity`. monkey fails on Android 16 images, so it is the last resort.
            try await run(serial, ["shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"])
        }
    }

    /// `package/.Activity` of the app's launcher activity, nil when it cannot be resolved.
    public func launcherActivity(_ serial: String, package: String) async throws -> String? {
        try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
        let r = try? await runner.run(spec(serial, ["shell", "cmd", "package", "resolve-activity", "--brief",
                                                    "-c", "android.intent.category.LAUNCHER", package], timeout: 30))
        return r.flatMap { Self.parseResolvedActivity($0.out, package: package) }
    }

    /// The last line of `resolve-activity --brief` is the component when one matched.
    public static func parseResolvedActivity(_ text: String, package: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix(package + "/") && !$0.contains(" ") }
    }

    public func openDeepLink(_ serial: String, url: String, package: String? = nil) async throws {
        if sim(serial) {
            if let package { try SafeInput.require(SafeInput.isValidPackage(package), "package", package) }
            return try await apksim(serial).startActivity(serial, ["-a", "android.intent.action.VIEW", "-d", url] + (package.map { [$0] } ?? []))
        }
        var a = ["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", Self.shellQuote(url)]
        if let package {
            try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
            a.append(package)
        }
        try await run(serial, a)
    }

    // Input

    public func tap(_ serial: String, x: Int, y: Int) async throws {
        if sim(serial) { return try await apksim(serial).tap(serial, x: x, y: y) }
        try await run(serial, ["shell", "input", "tap", "\(x)", "\(y)"])
    }
    public func text(_ serial: String, _ text: String) async throws {
        if sim(serial) { return try await apksim(serial).text(serial, text) }
        try await run(serial, ["shell", "input", "text", Self.shellQuote(Self.escapeInputText(text))])
    }
    public func swipe(_ serial: String, fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Int = 300) async throws {
        if sim(serial) { return try await apksim(serial).swipe(serial, fromX: fromX, fromY: fromY, toX: toX, toY: toY, durationMs: durationMs) }
        try await run(serial, ["shell", "input", "swipe", "\(fromX)", "\(fromY)", "\(toX)", "\(toY)", "\(durationMs)"])
    }
    public func keyEvent(_ serial: String, _ key: String) async throws {
        try SafeInput.require(SafeInput.isValidKey(key), "key", key)
        if sim(serial) { return try await apksim(serial).key(serial, key) }
        try await run(serial, ["shell", "input", "keyevent", key])
    }

    public static func escapeInputText(_ s: String) -> String { s.replacingOccurrences(of: " ", with: "%s") }
    /// adb shell joins args and re-parses them on the device, so quote for the remote sh.
    public static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // Capture

    public func screenshot(_ serial: String) async throws -> Data {
        if sim(serial) { return try await apksim(serial).screenshot(serial) }
        let r = try await run(serial, ["exec-out", "screencap", "-p"], timeout: 30)
        guard r.stdout.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { throw AppDevError.parse("screencap output is not a PNG") }
        return r.stdout
    }

    public struct ScreenRecording: Sendable {
        let handle: any RunningCommand
        public let serial: String
        public let devicePath: String
    }

    public func startRecording(_ serial: String, devicePath: String = "/sdcard/joiner-record.mp4", timeLimit: Int = 180) async throws -> ScreenRecording {
        let h = try await runner.start(spec(serial, ["shell", "screenrecord", "--time-limit", "\(timeLimit)", devicePath], timeout: nil))
        return ScreenRecording(handle: h, serial: serial, devicePath: devicePath)
    }

    /// Interrupts screenrecord on the device (so the mp4 is finalized), then pulls the file.
    public func stopRecording(_ rec: ScreenRecording, pullTo localPath: String) async throws {
        _ = try? await runner.run(spec(rec.serial, ["shell", "pkill", "-SIGINT", "screenrecord"], timeout: 10))
        _ = await rec.handle.wait()
        try await run(rec.serial, ["pull", rec.devicePath, localPath], timeout: 120)
        _ = try? await runner.run(spec(rec.serial, ["shell", "rm", rec.devicePath], timeout: 10))
    }

    /// With `package`, only that app's process: the pid is resolved once (`pidof -s`) and passed as `--pid`.
    /// An app that isn't running yields an empty stream rather than the whole device log.
    public func logcat(_ serial: String, package: String? = nil, filter: [String] = ["*:V"]) -> AsyncThrowingStream<String, Error> {
        guard let package else { return runner.stream(spec(serial, ["logcat", "-v", "threadtime"] + filter, timeout: nil)) }
        let adb = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try SafeInput.require(SafeInput.isValidPackage(package), "package", package)
                    let r = try? await adb.runner.run(adb.spec(serial, ["shell", "pidof", "-s", package], timeout: 10))
                    let pid = r?.out.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !pid.isEmpty, pid.allSatisfy(\.isNumber) else { continuation.finish(); return }
                    for try await line in adb.runner.stream(adb.spec(serial, ["logcat", "-v", "threadtime", "--pid", pid] + filter, timeout: nil)) {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    public func clearLogcat(_ serial: String) async throws { try await run(serial, ["logcat", "-c"]) }

    // Settings

    public func setDarkMode(_ serial: String, _ on: Bool) async throws {
        if sim(serial) { return try await apksim(serial).setNight(serial, on) }
        try await run(serial, ["shell", "cmd", "uimode", "night", on ? "yes" : "no"])
    }
    public func setFontScale(_ serial: String, _ scale: Double) async throws {
        try await run(serial, ["shell", "settings", "put", "system", "font_scale", String(scale)])
    }
    /// The font scale as `settings` prints it ("null" when never set).
    public func fontScale(_ serial: String) async throws -> String {
        try await run(serial, ["shell", "settings", "get", "system", "font_scale"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public func isDarkMode(_ serial: String) async throws -> Bool {
        try await run(serial, ["shell", "cmd", "uimode", "night"]).out.lowercased().contains("night mode: yes")
    }
    public func isBootCompleted(_ serial: String) async throws -> Bool {
        try await run(serial, ["shell", "getprop", "sys.boot_completed"]).out.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }
    /// Waits for the device to come online with `adb wait-for-device` (one blocking call, no host
    /// polling), then for `sys.boot_completed` with a device-side loop that gives up after `timeout` seconds.
    /// An emulator that stays unauthorized usually means a stale adb server (often another adb version,
    /// such as Homebrew's, started it), so the server is restarted once after `restartAfter` seconds. That
    /// is the only case that looks at `adb devices` again, and it spaces the checks by `poll`.
    public func waitForBoot(_ serial: String, timeout: TimeInterval = 300, poll: Duration = .seconds(1),
                            restartAfter: TimeInterval = 15) async throws {
        let start = Date()
        var unauthorizedSince: Date?
        var restarted = false
        while true {
            let state = (try? await devices())?.first { $0.serial == serial }?.state
            if state == "device" { break }
            if state == "unauthorized" {
                let since = unauthorizedSince ?? Date()
                unauthorizedSince = since
                if !restarted, Date().timeIntervalSince(since) >= restartAfter {
                    restarted = true
                    _ = try? await runner.run(spec(nil, ["kill-server"], timeout: 15))
                    _ = try? await runner.run(spec(nil, ["start-server"], timeout: 30))
                }
            } else {
                unauthorizedSince = nil
            }
            let remaining = timeout - Date().timeIntervalSince(start)
            if remaining <= 0 {
                if state == "unauthorized" {
                    throw AppDevError.invalid("\(serial) stayed unauthorized: adb's key is not trusted by the device, even after restarting the adb server. Wipe the AVD's data or accept the prompt on a real device.")
                }
                throw AppDevError.timedOut(command: "adb -s \(serial) wait for device (\(Int(timeout)) s, last state \(state ?? "absent"))")
            }
            // One blocking call. Until a restart has happened it is cut short at `restartAfter`, so a device
            // that turns out to be unauthorized still gets the restart; after that it may use the whole budget.
            let slice = restarted ? remaining : min(remaining, max(1, restartAfter))
            _ = try? await runner.run(spec(serial, ["wait-for-device"], timeout: slice))
            if (try? await devices())?.first(where: { $0.serial == serial })?.state == "device" { break }
            try await Task.sleep(for: poll)
        }
        let limit = max(1, Int((timeout - Date().timeIntervalSince(start)).rounded()))
        let script = "i=0; while [ \"$(getprop sys.boot_completed | tr -d '\\r')\" != 1 ]; do i=$((i+1)); [ $i -ge \(limit) ] && exit 1; sleep 1; done"
        let r = try await runner.run(spec(serial, ["shell", script], timeout: timeout + 10))
        if r.timedOut || r.exitCode != 0 { throw AppDevError.timedOut(command: "adb -s \(serial) wait for sys.boot_completed (\(limit) s)") }
    }

    // Emulator snapshots and animation scales

    public enum SnapshotAction: String, Sendable, CaseIterable { case save, load, list, delete }

    /// `adb emu avd snapshot <action> [name]`. Returns the console output with the trailing OK removed.
    public func snapshot(_ serial: String, _ action: SnapshotAction, name: String? = nil) async throws -> String {
        var args = ["emu", "avd", "snapshot", action.rawValue]
        if action != .list {
            guard let name, Self.isValidSnapshotName(name) else {
                throw AppDevError.invalid("snapshot name must be 1 to 64 characters of letters, digits, dot, dash or underscore")
            }
            args.append(name)
        }
        let r = try await run(serial, args, timeout: 120)
        let text = (r.out + r.err).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("KO:") { throw AppDevError.commandFailed(command: "adb emu avd snapshot \(action.rawValue)", exitCode: 1, stderr: text) }
        return text.split(whereSeparator: \.isNewline).filter { $0.trimmingCharacters(in: .whitespaces) != "OK" }.joined(separator: "\n")
    }

    public static func isValidSnapshotName(_ n: String) -> Bool {
        !n.isEmpty && n.count <= 64 && n.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    public static let animationSettings = ["window_animation_scale", "transition_animation_scale", "animator_duration_scale"]

    /// Sets the three global animation scales: 0 turns animations off (steadier flows and screenshots), 1 is the default.
    public func setAnimations(_ serial: String, enabled: Bool) async throws {
        for key in Self.animationSettings {
            try await run(serial, ["shell", "settings", "put", "global", key, enabled ? "1.0" : "0"])
        }
    }

    // Accessibility tree

    public func dumpUI(_ serial: String) async throws -> [AndroidNode] {
        if sim(serial) { return try await apksim(serial).dumpUI(serial) }
        let r = try await run(serial, ["exec-out", "uiautomator", "dump", "/dev/tty"], timeout: 30)
        return try UIAutomatorParser.parse(r.out)
    }

    /// Taps the center of the first node whose text, content-desc or resource-id matches.
    public func tapNode(_ serial: String, matching query: String) async throws {
        let nodes = try await dumpUI(serial).flatMap(\.flattened)
        guard let n = nodes.first(where: { $0.text == query || $0.contentDescription == query || $0.resourceID == query }),
              let c = n.bounds?.center else { throw AppDevError.invalid("no node matching '\(query)'") }
        try await tap(serial, x: Int(c.x), y: Int(c.y))
    }
}

// MARK: uiautomator XML

public enum UIAutomatorParser {
    public static func parse(_ xml: String) throws -> [AndroidNode] {
        // `dump /dev/tty` appends "UI hierarchy dumped to: /dev/tty" after the XML.
        guard let start = xml.range(of: "<?xml") ?? xml.range(of: "<hierarchy"),
              let end = xml.range(of: "</hierarchy>") else { throw AppDevError.parse("no uiautomator hierarchy in output") }
        let body = String(xml[start.lowerBound..<end.upperBound])
        let delegate = Delegate()
        let parser = XMLParser(data: Data(body.utf8))
        parser.delegate = delegate
        guard parser.parse() else { throw AppDevError.parse("uiautomator XML: \(parser.parserError?.localizedDescription ?? "invalid")") }
        return delegate.roots
    }

    static func parseBounds(_ s: String) -> UIFrame? {
        let nums = s.split(whereSeparator: { !"0123456789-".contains($0) }).compactMap { Double($0) }
        guard nums.count == 4 else { return nil }
        return UIFrame(x: nums[0], y: nums[1], width: nums[2] - nums[0], height: nums[3] - nums[1])
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var roots: [AndroidNode] = []
        var stack: [AndroidNode] = []
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            guard name == "node" else { return }
            stack.append(AndroidNode(
                text: a["text"] ?? "", resourceID: a["resource-id"] ?? "", contentDescription: a["content-desc"] ?? "",
                className: a["class"] ?? "", package: a["package"] ?? "", clickable: a["clickable"] == "true",
                enabled: a["enabled"] != "false", bounds: a["bounds"].flatMap(UIAutomatorParser.parseBounds), children: [],
                password: a["password"] == "true" ? true : nil))
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard name == "node", let node = stack.popLast() else { return }
            if stack.isEmpty { roots.append(node) } else { stack[stack.count - 1].children.append(node) }
        }
    }
}
