import Foundation
import JoinerAppDev
import JoinerProtocol

extension JoinerToolRouter {
    var adb: Adb { Adb(runner: runner) }

    func emulator(_ session: SessionID?) async -> AndroidEmulator {
        let gate = deviceGate(session), runner = self.runner, sdk = sdkPath, ports = emulatorPorts
        return await state.emulator(session: session) {
            AndroidEmulator(runner: runner, gate: gate, sdkPath: sdk, ports: ports)
        }
    }

    /// Without a serial: the emulator the calling session holds, else the only running one nobody else holds.
    func resolveSerial(_ a: ToolArgs, arg: String = "serial") async throws -> String {
        if let s = try a.optString("serial"), !s.isEmpty { try await checkHolder(s, a); return try await adbSerial(s) }
        var up = try await adb.devices().filter { $0.isEmulator && $0.state == "device" }
        // apksim apps hold no device lease: the session that started one owns it, and other agents
        // pass its serial to use it.
        let runs = apkSims
        var mineSim: [String] = []
        for d in up where d.isApkSim {
            let owner = await runs.owner(d.serial)
            if owner != nil, owner == ToolCaller.session { mineSim.append(d.serial) }
            else if owner != nil { up.removeAll { $0.serial == d.serial } }
        }
        if mineSim.count == 1, await admission.leases(heldBy: ToolCaller.session).allSatisfy({ $0.platform != .android }) {
            await runs.touch(mineSim[0])
            try await checkTakeover(mineSim[0])
            return mineSim[0]
        }
        let picked = try await pickOwnDevice(up.map { ($0.serial, $0.serial) }, what: "emulator", arg: arg, boot: "emu_boot",
                                             none: "No emulator is running. Start one with emu_boot (names from emu_list) or pass \(arg).")
        if ApkSim.isApkSim(picked) { await runs.touch(picked) }
        return picked
    }

    /// The adb serial for a device reference. The device list shows an emulator booted through a lease as
    /// `avd:<name>` (the Mac panel passes that back), which adb doesn't know: it is looked up among the
    /// running emulators. Anything else is already a serial.
    func adbSerial(_ ref: String) async throws -> String {
        if ApkSim.isApkSim(ref) { await apkSims.touch(ref); return ref }
        guard ref.hasPrefix("avd:") else { return ref }
        let avd = String(ref.dropFirst(4))
        for em in await state.allEmulators() {
            if let r = await em.running(avd) { return r.serial }
        }
        if let s = await emulatorSerial(avd: avd) { return s }
        throw ToolError("No running emulator was started from the AVD \(avd).")
    }

    /// A package name that reaches an `adb shell` command line.
    static func requirePackage(_ p: String) throws {
        guard SafeInput.isValidPackage(p) else {
            throw ToolError("'\(p.prefix(80))' is not a valid Android package name (letters, digits, dots and underscores).")
        }
    }

    /// The serial of the running emulator started from `avd`, asked of each emulator over adb.
    func emulatorSerial(avd: String) async -> String? {
        let up = (try? await adb.devices().filter { $0.isAVD && $0.state == "device" }) ?? []
        for d in up {
            let name = (try? await adbRun(d.serial, ["emu", "avd", "name"], timeout: 10))?.out
                .split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) }
            if name == avd { return d.serial }
        }
        return nil
    }

    /// For tools that talk to a real emulator over adb, which apksim apps don't answer.
    func requireAVD(_ serial: String, _ what: String) throws {
        guard ApkSim.isApkSim(serial) else { return }
        throw ToolError("\(what) doesn't work on an apksim app (\(serial)). Start an emulator with emu_boot and need other, "
                        + "or pass a running emulator.")
    }

    func adbRun(_ serial: String, _ args: [String], timeout: TimeInterval = 30) async throws -> CommandResult {
        try await runner.runChecked(CommandSpec("adb", ["-s", serial] + args, timeout: timeout))
    }

    func emuList() async throws -> ToolOutput {
        let em = AndroidEmulator(runner: runner, gate: OpenGate(), sdkPath: sdkPath)
        var lines: [String] = []
        var avdNames: [String] = []
        do {
            avdNames = try await em.avds()
            lines.append("AVDs: " + (avdNames.isEmpty ? "none" : avdNames.joined(separator: ", ")))
        } catch let e as AppDevError {
            lines.append("AVDs: unavailable (\(e.description))")
        }
        let devices = try await adb.devices()
        if !apkSimAvailable() {
            lines.append("apksim: not installed (emu_run_apk needs the Android CLI)")
        } else {
            lines.append("apksim: available. Use emu_run_apk first to check screens and flows: no emulator, about 0.3 GB, opens in seconds")
        }
        if devices.isEmpty { lines.append("Running: none") }
        else {
            lines.append("Running (serial | state | model):")
            lines += devices.map { "\($0.serial) | \($0.state) | \($0.model ?? "?")" }
        }
        let running: [[String: Any]] = devices.map {
            var d: [String: Any] = ["serial": $0.serial, "state": $0.state, "emulator": $0.isEmulator]
            if let m = $0.model { d["model"] = m }
            return d
        }
        return .structured(lines.joined(separator: "\n"), ["avds": avdNames, "running": running])
    }

    /// What an emulator is for that apksim can't do. Any value starts it without a word about apksim.
    static let emulatorNeeds = ["play_services", "camera", "store_screenshots", "instrumented_tests", "adb_scripts", "android_version", "other"]
    /// An AVD older than this was picked to test that Android version, which apksim (Android 17 only) can't.
    static let deliberateAPIBelow = 34

    /// The answer to an agent's first emu_boot that gives no reason for an emulator: run the APK with apksim
    /// instead. Nil when it should just boot: the Mac app, a reason given, apksim missing, the AVD already
    /// up, an old Android version, or an agent that was told before or has used apksim.
    func apkSimAdvice(avd: String, need: String?, session: SessionID?) async -> String? {
        guard let session, need == nil, apkSimAvailable() else { return nil }
        if let api = AndroidEmulator.apiLevel(avd: avd), api < Self.deliberateAPIBelow { return nil }
        if await emulatorSerial(avd: avd) != nil { return nil }
        guard await state.adviseApkSimOnce(session) else { return nil }
        return "Not started. To check a screen or flow, use emu_run_apk with the APK's path: it opens in seconds and takes about "
            + "0.3 GB, where an emulator takes 1.5 or more, and the ui_* and emu_* tools drive it. If this needs an emulator, call "
            + "emu_boot again with need set to one of " + Self.emulatorNeeds.joined(separator: ", ") + ". You won't be asked again."
    }

    func emuBoot(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let avd = try a.string("avd")
        let need = try a.optString("need").flatMap { $0.isEmpty ? nil : $0 }
        if let advice = await apkSimAdvice(avd: avd, need: need, session: session) { return .fail(advice) }
        let em = await emulator(session)
        // saveSnapshot false (the Mac panel's start): load the quickboot snapshot if there is one but never
        // write over it, so a headless run leaves the AVD as its owner saved it and stops quickly.
        let opts = AVDStart(noSnapshotSave: !(try a.bool("saveSnapshot", default: true)),
                            coldBoot: try a.bool("coldBoot", default: false), headless: try a.bool("headless", default: true),
                            memoryMB: try a.optInt("memoryMB") ?? 2048, cores: try a.optInt("cores") ?? 2)
        do {
            let r = try await em.start(avd: avd, options: opts)
            // adb knows it by serial; the lease is `avd:<name>`. Tie the two so it is counted once.
            await admission.noteDeviceSerial(r.serial, for: "avd:" + avd)
            await armIdleSweep()
            return .text("Booted \(avd) as \(r.serial) and holds its device lease. Call emu_shutdown when finished.")
        } catch AppDevError.leaseDenied {
            return .fail(await leaseDeniedMessage(id: "avd:" + avd))
        }
    }

    func emuShutdown(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        if ApkSim.isApkSim(serial) {
            let stopped = await shutDownApkSim(serial)
            return .text(stopped ? "Stopped the apksim app \(serial)." : "\(serial) was not running.")
        }
        for em in await state.allEmulators() {
            if let r = await em.allRunning().first(where: { $0.serial == serial }) {
                try await em.kill(avd: r.avd)
                return .text("Shut down \(r.avd) (\(serial)) and released its device lease.")
            }
        }
        // Started outside this router: ask the emulator for its name so the lease can be released.
        let name = (try? await adbRun(serial, ["emu", "avd", "name"], timeout: 10))?.out
            .split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) }
        _ = try? await adbRun(serial, ["emu", "kill"], timeout: 15)
        if let name, !name.isEmpty { await admission.releaseDevice(id: "avd:" + name) }
        return .text("Sent kill to \(serial).")
    }

    /// Runs an APK under apksim: no emulator, no lease, the app alone in its own process.
    func emuRunApk(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let apk = (try a.string("apkPath") as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: apk) else { throw ToolError("No file at \(apk).") }
        let opts = ApkSim.Start(instance: try a.optString("instance"), window: try a.bool("window", default: false),
                                fresh: try a.bool("fresh", default: false), profile: try a.optString("profile"))
        if let session { _ = await state.adviseApkSimOnce(session) }   // knows about apksim: emu_boot needn't say
        let sim = ApkSim(runner: runner)
        let package = opts.instance == nil ? await sim.packageName(apkPath: apk, sdkPath: sdkPath ?? AndroidEmulator(runner: runner, gate: OpenGate()).sdkPath) : nil
        if let name = opts.instance ?? package { try await replaceApkSim(name, session) }
        let (serial, process) = try await sim.start(apkPath: apk, options: opts, package: package)
        await apkSims.add(serial, process: process, owner: session)
        let runs = apkSims
        Task { _ = await process.wait(); await runs.ended(serial, pid: process.pid) }
        await armIdleSweep()
        return .structured("Running \((apk as NSString).lastPathComponent) under apksim as \(serial). The emu_* and ui_* tools take it as "
                           + "serial or device (it is yours, so they pick it by default). It has no Play Services, camera or "
                           + "window blur; if the app needs those, or for store screenshots, use emu_boot. Stop it with emu_shutdown.",
                           ["serial": serial])
    }

    /// Running an app again after a rebuild: quits the copy that is up, so the new APK can take its place.
    /// Another agent's copy is left alone.
    func replaceApkSim(_ instance: String, _ session: SessionID?, root: String = ApkSim.runRoot) async throws {
        guard ApkSim.isValidInstance(instance), ApkSim.runningInstances(root: root).contains(instance) else { return }
        let serial = ApkSim.serial(instance: instance)
        try await checkTakeover(serial)
        if let owner = await apkSims.owner(serial), let session, owner != session {
            throw ToolError("\(SessionNames.name(owner) ?? owner) is running this app under apksim (\(serial)). "
                            + "Pass instance with another name, such as \(instance).2, to run your own copy.")
        }
        await shutDownApkSim(serial)
        guard await ApkSim.waitUntilGone(instance, root: root) else {
            throw ToolError("The copy of this app already running (\(serial)) didn't quit. Pass instance with another name to run a second one.")
        }
    }

    func emuInstall(_ a: ToolArgs) async throws -> ToolOutput {
        let apk = try a.string("apkPath")
        guard FileManager.default.fileExists(atPath: apk) else { throw ToolError("No file at \(apk).") }
        let serial = try await resolveSerial(a)
        try await adb.install(serial, apkPath: apk, grantPermissions: try a.bool("grantPermissions", default: false))
        return .text("Installed \((apk as NSString).lastPathComponent) on \(serial).")
    }

    func emuLaunch(_ a: ToolArgs) async throws -> ToolOutput {
        let pkg = try a.string("package")
        let serial = try await resolveSerial(a)
        try await adb.launch(serial, package: pkg, activity: try a.optString("activity"))
        await record(.launch(pkg, arguments: false), device: serial)
        return .text("Launched \(pkg).")
    }

    func emuScreenshot(_ a: ToolArgs) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        let png = try await adb.screenshot(serial)
        return try screenshotOutput(png, fullSize: try a.bool("fullSize", default: false), savePath: try a.optString("savePath"))
    }

    func emuTap(_ a: ToolArgs) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        if let x = try a.optInt("x"), let y = try a.optInt("y") {
            try await adb.tap(serial, x: x, y: y)
            return .text("Tapped (\(x), \(y)).")
        }
        let text = try a.optString("text"), rid = try a.optString("resourceId"), desc = try a.optString("contentDesc")
        guard text != nil || rid != nil || desc != nil else {
            throw ToolError("ui_tap needs x and y, or one of label or id.")
        }
        let nodes = try await adb.dumpUI(serial).flatMap(\.flattened)
        let hit = nodes.first { n in
            (text.map { n.text == $0 } ?? true) && (rid.map { n.resourceID == $0 || n.resourceID.hasSuffix("/" + $0) } ?? true)
                && (desc.map { n.contentDescription == $0 } ?? true)
        }
        guard let c = hit?.bounds?.center else {
            throw ToolError("No element matches. Use emu_describe_ui to see what is on screen.")
        }
        try await adb.tap(serial, x: Int(c.x), y: Int(c.y))
        return .text("Tapped element at (\(Int(c.x)), \(Int(c.y))).")
    }

    func emuType(_ a: ToolArgs) async throws -> ToolOutput {
        let text = try a.string("text")
        let serial = try await resolveSerial(a)
        let before = try await beforeAction(a, .android, serial)
        try await adb.text(serial, text)
        await record(.type(text, field: nil, pressReturn: false), device: serial, screen: before.screen)
        return await afterAction("Typed \(text.count) characters.", .android, serial, before)
    }

    func emuScreenSize(_ serial: String) async throws -> (w: Int, h: Int) {
        if ApkSim.isApkSim(serial), let b = try await adb.dumpUI(serial).first?.bounds {
            return (Int(b.width), Int(b.height))
        }
        try requireAVD(serial, "Swiping by direction with nothing on screen")
        let out = try await adbRun(serial, ["shell", "wm", "size"]).out
        // "Physical size: 1080x2400" (an "Override size" line wins when present)
        let line = out.split(whereSeparator: \.isNewline).map(String.init).last { $0.contains("size:") } ?? ""
        let dims = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap { Int($0) } ?? []
        guard dims.count == 2 else { throw ToolError("Could not read the screen size; pass fromX, fromY, toX and toY.") }
        return (dims[0], dims[1])
    }

    func emuSwipe(_ a: ToolArgs) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        let dur = try a.int("durationMs", default: 300)
        let before = try await beforeAction(a, .android, serial)
        if let fx = try a.optInt("fromX"), let fy = try a.optInt("fromY"), let tx = try a.optInt("toX"), let ty = try a.optInt("toY") {
            try await adb.swipe(serial, fromX: fx, fromY: fy, toX: tx, toY: ty, durationMs: dur)
            await record(.drag(fromX: Double(fx), fromY: Double(fy), toX: Double(tx), toY: Double(ty)), device: serial)
            return await afterAction("Swiped.", .android, serial, before)
        }
        guard let dir = try a.optString("direction") else {
            throw ToolError("emu_swipe needs direction, or all of fromX, fromY, toX, toY.")
        }
        let (w, h) = try await emuScreenSize(serial)
        let cx = w / 2, cy = h / 2
        let (dx, dy): (Int, Int)
        switch dir {
        case "up": (dx, dy) = (0, -h * 3 / 10)
        case "down": (dx, dy) = (0, h * 3 / 10)
        case "left": (dx, dy) = (-w * 3 / 10, 0)
        case "right": (dx, dy) = (w * 3 / 10, 0)
        default: throw ToolError("Argument 'direction' must be up, down, left or right.")
        }
        try await adb.swipe(serial, fromX: cx - dx, fromY: cy - dy, toX: cx + dx, toY: cy + dy, durationMs: dur)
        await record(.swipe(direction: dir), device: serial)
        return await afterAction("Swiped \(dir).", .android, serial, before)
    }

    static let keyAliases: [String: String] = [
        "back": "KEYCODE_BACK", "home": "KEYCODE_HOME", "enter": "KEYCODE_ENTER", "recents": "KEYCODE_APP_SWITCH",
        "menu": "KEYCODE_MENU", "power": "KEYCODE_POWER", "volume_up": "KEYCODE_VOLUME_UP",
        "volume_down": "KEYCODE_VOLUME_DOWN", "tab": "KEYCODE_TAB", "delete": "KEYCODE_DEL",
    ]

    func emuKey(_ a: ToolArgs) async throws -> ToolOutput {
        let key = try a.string("key")
        let code = Self.keyAliases[key.lowercased()] ?? key
        guard code.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw ToolError("Invalid key '\(key)'.") }
        let serial = try await resolveSerial(a)
        let before = try await beforeAction(a, .android, serial)
        try await adb.keyEvent(serial, code)
        await record(.key(code), device: serial)
        return await afterAction("Sent \(code).", .android, serial, before)
    }

    func emuDescribeUI(_ a: ToolArgs) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        let interactive = try a.bool("interactiveOnly", default: false)
        let nodes = try await adb.dumpUI(serial).flatMap(\.flattened).filter { n in
            if interactive { return n.clickable || n.className.hasSuffix("EditText") || n.className.hasSuffix("Button") }
            return !n.text.isEmpty || !n.contentDescription.isEmpty || !n.resourceID.isEmpty || n.clickable
        }
        let lines = nodes.map { n -> String in
            var s = n.className.split(separator: ".").last.map(String.init) ?? n.className
            if !n.text.isEmpty { s += " \"\(n.text)\"" }
            if !n.resourceID.isEmpty { s += " id=\(n.resourceID)" }
            if !n.contentDescription.isEmpty { s += " desc=\"\(n.contentDescription)\"" }
            if n.clickable { s += " clickable" }
            if !n.enabled { s += " (disabled)" }
            if let b = n.bounds { s += " [\(Int(b.x)),\(Int(b.y)),\(Int(b.x + b.width)),\(Int(b.y + b.height))]" }
            return s
        }
        if lines.isEmpty { return .text("(no elements)") }
        let cap = UITextFormat.maxLines
        return .text(lines.count > cap ? lines.prefix(cap).joined(separator: "\n") + "\n... \(lines.count - cap) more elements omitted" : lines.joined(separator: "\n"))
    }

    func emuDarkMode(_ a: ToolArgs) async throws -> ToolOutput {
        let on = try a.requiredBool("enabled")
        try await adb.setDarkMode(try await resolveSerial(a), on)
        return .text("Dark mode \(on ? "on" : "off").")
    }

    func emuOpenURL(_ a: ToolArgs) async throws -> ToolOutput {
        let url = try a.string("url")
        let serial = try await resolveSerial(a)
        let before = try await beforeAction(a, .android, serial)
        try await adb.openDeepLink(serial, url: url)
        await record(.open(url), device: serial)
        return await afterAction("Opened \(url).", .android, serial, before)
    }

    func androidLogLines(_ a: ToolArgs) async throws -> ToolOutput {
        let serial = try await resolveSerial(a)
        let maxLines = max(1, try a.int("maxLines", default: 200))
        if ApkSim.isApkSim(serial) {
            // The app's own in-process buffer: no pid to filter on and nothing else in it.
            let prio = try a.optString("minPriority") ?? "V"
            guard ["V", "D", "I", "W", "E", "F", "S"].contains(prio) else { throw ToolError("Argument 'minPriority' must be one of V, D, I, W, E, F, S.") }
            var filter = ["*:" + prio]
            if let tag = try a.optString("tag") {
                guard tag.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else {
                    throw ToolError("Argument 'tag' may hold only letters, digits, dots, dashes and underscores.")
                }
                filter = ["\(tag):\(prio)", "*:S"]
            }
            let text = try await ApkSim(runner: runner).logcat(serial, lines: min(maxLines, 1_000_000), filter: filter)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .text(text.isEmpty ? "(no matching log lines)" : TextTools.lastLines(text, maxLines))
        }
        var args = ["logcat", "-d", "-v", "threadtime"]
        // adb joins these into a command line for the device's shell.
        if let pkg = try a.optString("package") { try Self.requirePackage(pkg) }
        if let tag = try a.optString("tag"), !tag.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) {
            throw ToolError("Argument 'tag' may hold only letters, digits, dots, dashes and underscores.")
        }
        if let p = try a.optString("minPriority"), !["V", "D", "I", "W", "E", "F", "S"].contains(p) {
            throw ToolError("Argument 'minPriority' must be one of V, D, I, W, E, F, S.")
        }
        if let pkg = try a.optString("package") {
            let pid = (try? await adbRun(serial, ["shell", "pidof", "-s", pkg], timeout: 10))?.out.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard Int(pid) != nil else { return .text("\(pkg) is not running, so there is no process to filter on.") }
            args += ["--pid", pid]
        }
        let prio = try a.optString("minPriority") ?? "V"
        if let tag = try a.optString("tag") { args += ["\(tag):\(prio)", "*:S"] }
        else if prio != "V" { args.append("*:\(prio)") }
        let r = try await adbRun(serial, args, timeout: 40)
        if try a.bool("clear", default: false) { _ = try? await adbRun(serial, ["logcat", "-c"], timeout: 10) }
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return .text(text.isEmpty ? "(no matching log lines)" : TextTools.lastLines(text, maxLines))
    }
}
