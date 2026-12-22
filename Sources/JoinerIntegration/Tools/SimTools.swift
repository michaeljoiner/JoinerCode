import Foundation
import JoinerAppDev
import JoinerProtocol

enum UITextFormat {
    static let interactiveWords = ["button", "textfield", "securetextfield", "searchfield", "switch", "toggle", "link", "cell",
                                   "slider", "stepper", "picker", "segmented", "tab", "checkbox", "radio", "menuitem", "textview"]
    static let maxLines = 400

    static func isInteractive(_ n: UINode) -> Bool {
        guard let t = n.type?.lowercased() else { return false }
        return interactiveWords.contains { t.contains($0) }
    }

    static func line(_ n: UINode) -> String {
        var s = n.type ?? "?"
        if let l = n.label { s += " \"\(l)\"" }
        if let i = n.identifier { s += " #\(i)" }
        if let v = n.value { s += " =\"\(v)\"" }
        if n.enabled == false { s += " (disabled)" }
        if let f = n.frame { s += " @\(Int(f.x)),\(Int(f.y)) \(Int(f.width))x\(Int(f.height))" }
        return s
    }

    static func describe(_ roots: [UINode], interactiveOnly: Bool) -> String {
        var lines: [String] = []
        func walk(_ n: UINode, _ depth: Int) {
            let keep = !interactiveOnly || isInteractive(n)
            if keep { lines.append((interactiveOnly ? "" : String(repeating: " ", count: depth)) + line(n)) }
            for c in n.children { walk(c, keep && !interactiveOnly ? depth + 1 : depth) }
        }
        roots.forEach { walk($0, 0) }
        if lines.isEmpty { return "(no elements)" }
        if lines.count > maxLines { return lines.prefix(maxLines).joined(separator: "\n") + "\n... \(lines.count - maxLines) more elements omitted" }
        return lines.joined(separator: "\n")
    }
}

extension JoinerToolRouter {
    var plainSim: Simctl { Simctl(runner: runner, gate: OpenGate()) }
    var simUI: SimulatorUI { SimulatorUI(runner: runner) }

    /// `arg` names the argument the error tells the agent to pass (`device` for the cross-platform tools).
    /// Without a udid: the simulator the calling session holds, else the only booted one nobody else holds.
    /// `ownOnly` refuses the second (xcode_test runs only on the caller's own simulator).
    func resolveUDID(_ a: ToolArgs, arg: String = "udid", ownOnly: Bool = false) async throws -> String {
        if let u = try a.optString("udid"), !u.isEmpty { try await checkHolder(u, a); return u }
        let booted = try await plainSim.list().devices(booted: true)
        return try await pickOwnDevice(booted.map { ($0.udid, "\($0.name) \($0.udid)") }, what: "simulator", arg: arg,
                                       boot: "sim_boot", ownOnly: ownOnly,
                                       none: "No simulator is booted. Boot one with sim_boot (udids from sim_list) or pass \(arg).")
    }

    /// Picks the device a call acts on when it names none. The Mac app (no session) gets the only booted
    /// one. An agent gets the one it holds; with none, the only one nobody else holds. It never gets a
    /// device another agent holds.
    func pickOwnDevice(_ devices: [(id: String, label: String)], what: String, arg: String, boot: String,
                       ownOnly: Bool = false, none: String) async throws -> String {
        func several(_ ds: [(id: String, label: String)]) -> ToolError {
            ToolError("Several \(what)s are booted; pass \(arg). Booted: " + ds.map(\.label).joined(separator: ", "))
        }
        if devices.isEmpty { throw ToolError(none) }
        guard let me = ToolCaller.session else {
            if devices.count == 1 { return devices[0].id }
            throw several(devices)
        }
        var mine: [(id: String, label: String)] = [], free: [(id: String, label: String)] = []
        for d in devices {
            let holder = await admission.lease(forDevice: d.id)?.holderSessionID
            if holder == me { mine.append(d) } else if holder == nil { free.append(d) }   // else another agent's
        }
        if mine.count == 1 { try await checkTakeover(mine[0].id); return mine[0].id }
        if mine.count > 1 { throw several(mine) }
        if ownOnly {
            throw ToolError("No booted \(what) is yours. Boot one with \(boot) (it is then yours) or pass \(arg)."
                            + (free.isEmpty ? "" : " Booted and free: " + free.map(\.label).joined(separator: ", ") + "."))
        }
        if free.count == 1 { try await checkTakeover(free[0].id); return free[0].id }
        if free.count > 1 { throw several(free) }
        throw ToolError("Every booted \(what) is held by another agent. Boot your own with \(boot), or pass \(arg) "
                        + "with force true if the user asked you to use one of theirs.")
    }

    /// Refuses a device another agent holds, unless the call passes force true. The Mac app may act on any.
    func checkHolder(_ ref: String, _ a: ToolArgs) async throws {
        try await checkTakeover(ref)
        if ApkSim.isApkSim(ref) {
            guard let me = ToolCaller.session, let owner = await apkSims.owner(ref), owner != me,
                  (try? a.bool("force", default: false)) != true else { return }
            throw ToolError("\(ref) belongs to another agent, \(SessionNames.name(owner) ?? owner). Start your own with emu_run_apk "
                            + "(pass instance for a second copy), or pass force true if the user asked you to act on that one.")
        }
        guard let me = ToolCaller.session, let lease = await admission.lease(forDevice: ref),
              let holder = lease.holderSessionID, holder != me else { return }
        if (try? a.bool("force", default: false)) == true { return }
        let who = SessionNames.name(holder) ?? holder
        throw ToolError("\(lease.name) (\(ref)) is held by another agent, \(who). Use a device of your own (sim_boot or emu_boot), "
                        + "or pass force true if the user asked you to act on that one.")
    }

    func simList(_ a: ToolArgs) async throws -> ToolOutput {
        let bootedOnly = try a.bool("bootedOnly", default: false)
        let list = try await plainSim.list()
        let devices = list.devices.filter { $0.isAvailable && (!bootedOnly || $0.isBooted) }
        func runtime(_ d: SimDevice) -> String {
            list.runtime(for: d).map { $0.name } ?? d.runtimeIdentifier.split(separator: ".").last.map(String.init) ?? "?"
        }
        // Booted ones say slim or stock and their memory (one cached simslim call measures them all).
        let feet = devices.contains(where: \.isBooted) ? await simslim.footprints() : [:]
        func mode(_ d: SimDevice) -> String? {
            guard d.isBooted, let f = feet[d.udid], let m = f.mode else { return nil }
            return m + Self.keptText(f.kept ?? []) + String(format: " %.1f GB", Double(f.bytes) / 1_073_741_824)
        }
        let rows: [[String: Any]] = devices.map { d in
            var r: [String: Any] = ["udid": d.udid, "name": d.name, "runtime": runtime(d), "state": d.state]
            if let m = feet[d.udid]?.mode, d.isBooted { r["mode"] = m }
            return r
        }
        if devices.isEmpty { return .structured(bootedOnly ? "No simulators are booted." : "No simulators found.", ["simulators": rows]) }
        let lines = devices.map { d in "\(d.udid) | \(d.name) | \(runtime(d)) | \(d.state)" + (mode(d).map { " | " + $0 } ?? "") }
        let foot = simslim.cli == nil ? "" : "\nsim_boot boots slim by default; pass mode stock when the app needs push, StoreKit, iCloud, widgets or Siri."
        return .structured("udid | name | runtime | state\n" + lines.joined(separator: "\n") + foot, ["simulators": rows])
    }

    func simBoot(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let udid = try a.string("udid")
        let request = try simModeRequest(a)
        let note: String?
        do {
            note = try await bootSimulator(udid, name: nil, session: session, purpose: .agent, request: request,
                                           root: simProjectRoot(a, session))
        } catch AppDevError.leaseDenied(let id) {
            return .fail(await leaseDeniedMessage(id: id))
        }
        await state.noteBooted(sim: udid, session: session)
        await armIdleSweep()
        let folds = (try? await plainSim.isFoldable(udid)) == true
        return .text("Booted \(udid) (boot status confirmed) and holds its device lease. Call sim_shutdown when finished; it is also shut down when your session ends."
                     + (note.map { "\n" + $0 } ?? "") + (folds ? "\n" + SimFoldSupport.bootNote(udid: udid) : ""))
    }

    func simShutdown(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let udid = try a.string("udid")
        let sim = Simctl(runner: runner, gate: deviceGate(session))
        if udid == "all" {
            // An agent's "all" is every simulator it holds; only the Mac app shuts down every booted one.
            var targets: [SimDevice] = []
            for d in try await plainSim.list().devices(booted: true) {
                if session == nil { targets.append(d); continue }
                if await admission.lease(forDevice: d.udid)?.holderSessionID == session { targets.append(d) }
            }
            var done: [String] = []
            for d in targets {
                try Task.checkCancellation()
                try await checkTakeover(d.udid)
                try await sim.shutdown(d.udid)
                await state.noteShutdown(sim: d.udid)
                done.append(d.name)
            }
            if done.isEmpty { return .text(session == nil ? "No simulators were booted." : "You hold no booted simulators; nothing was shut down.") }
            return .text("Shut down: " + done.joined(separator: ", "))
        }
        try await checkHolder(udid, a)
        try await sim.shutdown(udid)
        await state.noteShutdown(sim: udid)
        return .text("Shut down \(udid) and released its device lease.")
    }

    func simInstall(_ a: ToolArgs) async throws -> ToolOutput {
        let path = try a.string("appPath")
        guard FileManager.default.fileExists(atPath: path) else { throw ToolError("No file at \(path). Build first with xcode_build.") }
        let udid = try await resolveUDID(a)
        let note = await ensureSimNeeds(udid, root: simProjectRoot(a, ToolCaller.session))
        try await plainSim.install(udid, appPath: path)
        return .text("Installed \((path as NSString).lastPathComponent) on \(udid)." + (note.map { "\n" + $0 } ?? ""))
    }

    func simLaunch(_ a: ToolArgs) async throws -> ToolOutput {
        let bundle = try a.string("bundleId")
        let udid = try await resolveUDID(a)
        let note = await ensureSimNeeds(udid, root: simProjectRoot(a, ToolCaller.session))
        let launchArgs = try a.stringArray("args")
        let r = try await plainSim.launch(udid, bundleID: bundle, args: launchArgs,
                                          terminateRunning: try a.bool("terminateRunning", default: false))
        await record(.launch(bundle, arguments: !launchArgs.isEmpty), device: udid)
        return .text("Launched \(bundle)" + (r.pid.map { " (pid \($0))" } ?? "") + " on \(udid)." + (note.map { "\n" + $0 } ?? ""))
    }

    func simTerminate(_ a: ToolArgs) async throws -> ToolOutput {
        let bundle = try a.string("bundleId")
        let udid = try await resolveUDID(a)
        do {
            try await plainSim.terminate(udid, bundleID: bundle)
            await record(.stop(bundle), device: udid)
            return .text("Terminated \(bundle).")
        } catch AppDevError.commandFailed(_, _, let err) where err.contains("found nothing to terminate") || err.contains("not running") {
            return .text("\(bundle) is not running.")
        }
    }

    func simOpenURL(_ a: ToolArgs) async throws -> ToolOutput {
        let url = try a.string("url")
        let udid = try await resolveUDID(a)
        let before = try await beforeAction(a, .ios, udid)
        try await plainSim.openURL(udid, url: url)
        await record(.open(url), device: udid)
        // iOS 27 asks "Open in “App”?" before a custom scheme opens its app. Accept it so the link lands.
        if !Self.isWebURL(url), await acceptOpenPrompt(udid) {
            return await afterAction("Opened \(url) (accepted the system \"Open in\" prompt).", .ios, udid, before)
        }
        return await afterAction("Opened \(url).", .ios, udid, before)
    }

    static func isWebURL(_ url: String) -> Bool {
        let l = url.lowercased()
        return l.hasPrefix("http://") || l.hasPrefix("https://")
    }

    /// Taps Open on the system "Open in “App”?" alert when it shows within about two seconds.
    /// Needs AXe; without it (or with no prompt) this does nothing and returns false.
    func acceptOpenPrompt(_ udid: String) async -> Bool {
        for wait in [0.5, 0.8, 1.0] {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            guard let snap = try? await uiDriver.snapshot(.ios, device: udid, interactiveOnly: false) else { return false }
            guard let open = Self.openPromptButton(snap) else { continue }
            return (try? await uiDriver.tap(open, platform: .ios, device: udid)) != nil
        }
        return false
    }

    /// The Open button of the system's open-in-app confirmation, when that alert is on screen.
    static func openPromptButton(_ snap: UISnapshot) -> UIElement? {
        guard snap.elements.contains(where: { $0.label.hasPrefix("Open in “") || $0.label.hasPrefix("Open in \"") }) else { return nil }
        return snap.elements.last { $0.label == "Open" && $0.role.lowercased().contains("button") && $0.isVisible }
    }

    func simScreenshot(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        let raw = try a.optString("screen") ?? SimScreen.auto.rawValue
        guard let screen = SimScreen(rawValue: raw) else { throw ToolError("screen is auto, inner or outer.") }
        let png: Data
        do { png = try await plainSim.litScreenshot(udid, screen: screen) }
        catch AppDevError.invalid(let m) { throw ToolError(m) }
        return try screenshotOutput(png, fullSize: try a.bool("fullSize", default: false), savePath: try a.optString("savePath"))
    }

    func simRecordStart(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        if await state.recording(udid: udid) != nil { throw ToolError("\(udid) is already recording. Call sim_record_stop first.") }
        let path = try a.optString("path") ?? NSTemporaryDirectory() + "joiner-\(udid.prefix(8))-\(Int(Date().timeIntervalSince1970)).mp4"
        let rec = try await plainSim.startRecording(udid, path: path)
        await state.put(recording: .init(recording: rec, sessionID: session, startedAt: .now), udid: udid)
        var note = ""
        if simslim.cli != nil, await simslim.setup(udid)?.mode == .slim {
            await state.noteSlimRecording(path)
            note = "\nThis simulator is slim, so wallpaper and widgets may not render. For an App Store preview, switch it to stock first (sim_mode with mode stock)."
        }
        return .text("Recording \(udid) to \(path). Call sim_record_stop to finish." + note)
    }

    func simRecordStop(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        guard let r = await state.takeRecording(udid: udid) else { return .text("No recording is running on \(udid).") }
        let path = try await plainSim.stopRecording(r.recording)
        let secs = Date().timeIntervalSince(r.startedAt)
        return .text("Saved \(path) (\(String(format: "%.1f", secs)) s).")
    }

    func simTap(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        if let label = try a.optString("label") {
            try await simUI.tap(udid, label: label)
            return .text("Tapped label \"\(label)\".")
        }
        if let id = try a.optString("id") {
            try await simUI.tap(udid, id: id)
            return .text("Tapped id \(id).")
        }
        guard let x = try a.optDouble("x"), let y = try a.optDouble("y") else {
            throw ToolError("ui_tap needs label, id, or both x and y.")
        }
        try await simUI.tap(udid, x: x, y: y)
        return .text("Tapped (\(x), \(y)).")
    }

    func simType(_ a: ToolArgs) async throws -> ToolOutput {
        // The Mac app's typing on a simulator on another Mac: one key that isn't text, as a HID usage.
        if ToolCaller.session == nil, let key = try a.optInt("keycode") {
            try await simUI.key(try await resolveUDID(a), keycode: key)
            return .text("Pressed a key.")
        }
        let text = try a.string("text")
        let udid = try await resolveUDID(a)
        let enter = try a.bool("pressReturn", default: false)
        let before = try await beforeAction(a, .ios, udid)
        try await simUI.type(udid, text: text)
        if enter { try await simUI.key(udid, keycode: 40) }
        await record(.type(text, field: nil, pressReturn: enter), device: udid, screen: before.screen)
        return await afterAction("Typed \(text.count) characters.", .ios, udid, before)
    }

    func simScreenSize(_ udid: String) async throws -> (w: Double, h: Double) {
        let nodes = try await simUI.describeUI(udid)
        guard let f = nodes.compactMap(\.frame).first(where: { $0.width > 0 && $0.height > 0 }) else {
            throw ToolError("Could not read the screen size; pass fromX, fromY, toX and toY.")
        }
        return (f.width, f.height)
    }

    func simSwipe(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        let dur = try a.optDouble("durationSeconds") ?? 0.3
        let before = try await beforeAction(a, .ios, udid)
        if let fx = try a.optDouble("fromX"), let fy = try a.optDouble("fromY"),
           let tx = try a.optDouble("toX"), let ty = try a.optDouble("toY") {
            try await simUI.swipe(udid, fromX: fx, fromY: fy, toX: tx, toY: ty, duration: dur)
            await record(.drag(fromX: fx, fromY: fy, toX: tx, toY: ty), device: udid)
            return await afterAction("Swiped.", .ios, udid, before)
        }
        guard let dir = try a.optString("direction") else {
            throw ToolError("sim_swipe needs direction, or all of fromX, fromY, toX, toY.")
        }
        let (w, h) = try await simScreenSize(udid)
        let cx = w / 2, cy = h / 2
        let (dx, dy): (Double, Double)
        switch dir {
        case "up": (dx, dy) = (0, -h * 0.3)
        case "down": (dx, dy) = (0, h * 0.3)
        case "left": (dx, dy) = (-w * 0.3, 0)
        case "right": (dx, dy) = (w * 0.3, 0)
        default: throw ToolError("Argument 'direction' must be up, down, left or right.")
        }
        try await simUI.swipe(udid, fromX: cx - dx, fromY: cy - dy, toX: cx + dx, toY: cy + dy, duration: dur)
        await record(.swipe(direction: dir), device: udid)
        return await afterAction("Swiped \(dir).", .ios, udid, before)
    }

    func simDescribeUI(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        let nodes = try await simUI.describeUI(udid)
        return .text(UITextFormat.describe(nodes, interactiveOnly: try a.bool("interactiveOnly", default: false)))
    }

    func simSetAppearance(_ a: ToolArgs) async throws -> ToolOutput {
        let raw = try a.string("appearance")
        guard let ap = Appearance(rawValue: raw) else { throw ToolError("Argument 'appearance' must be light or dark.") }
        try await plainSim.setAppearance(try await resolveUDID(a), ap)
        return .text("Appearance set to \(raw).")
    }

    func simStatusBar(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        if try a.bool("clear", default: false) {
            try await plainSim.clearStatusBar(udid)
            return .text("Status bar override cleared.")
        }
        try await plainSim.overrideStatusBar(udid)
        return .text("Status bar overridden: 9:41, full battery and signal.")
    }

    func simRotate(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        let target: DeviceOrientation
        if let raw = try a.optString("orientation") {
            guard let o = DeviceOrientation(rawValue: raw) else { throw ToolError("Unknown orientation '\(raw)'. See the tool schema for allowed values.") }
            target = o
        } else if let dir = try a.optString("direction") {
            guard dir == "left" || dir == "right" else { throw ToolError("direction is left or right.") }
            let now = await admission.leases.first { $0.id == udid }?.orientation ?? .portrait
            target = now.rotated(clockwise: dir == "right")
        } else {
            throw ToolError("Pass orientation or direction.")
        }
        try await plainSim.setOrientation(udid, target)
        await admission.setDeviceOrientation(id: udid, target)
        await record(.other("rotation"), device: udid)
        return .text("Turned to \(target.rawValue).")
    }

    func simFold(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        // `state` and `angle` are the older names (the Mac app's fold button still sends state).
        var pose = try a.optString("pose") ?? a.optString("state")
        var degrees = try a.optDouble("hinge_degrees")
        if degrees == nil, let angle = try a.optDouble("angle") {
            // The older angle took 0 to 180; its ends are the closed and open poses.
            if pose == nil, angle <= 0 || angle >= 180 { pose = angle <= 0 ? "closed" : "open" } else { degrees = angle }
        }
        let request: FoldRequest?
        do { request = try FoldRequest.parse(pose: pose, hingeDegrees: degrees) }
        catch AppDevError.invalid(let m) { throw ToolError(m) }
        guard let request else {
            let state = try await plainSim.foldState(udid)
            let screen = state == .folded ? "outer" : "inner"
            let now = state == .folded ? "Closed" : "Open or half open"
            return .structured("\(now): the \(screen) screen is on.", ["udid": udid, "state": state.rawValue])
        }
        let outcome = try await plainSim.setFold(udid, request)
        await admission.setDeviceHinge(id: udid, degrees: outcome.hingeDegrees)
        var fields: [String: Any] = ["udid": udid, "pose": outcome.pose.name, "hingeDegrees": outcome.hingeDegrees]
        if let seen = outcome.seen { fields["state"] = seen.rawValue }
        return .structured(outcome.summary, fields)
    }

    func simDynamicType(_ a: ToolArgs) async throws -> ToolOutput {
        let raw = try a.string("size")
        guard let size = ContentSize(rawValue: raw) else { throw ToolError("Unknown size '\(raw)'. See the tool schema for allowed values.") }
        try await plainSim.setContentSize(try await resolveUDID(a), size)
        return .text("Dynamic Type set to \(raw).")
    }

    func simPush(_ a: ToolArgs) async throws -> ToolOutput {
        let bundle = try a.string("bundleId")
        let payload = try a.string("payloadJSON")
        try await plainSim.push(try await resolveUDID(a), bundleID: bundle, payloadJSON: Data(payload.utf8))
        return .text("Push delivered to \(bundle).")
    }

    func simLocation(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        if try a.bool("clear", default: false) {
            try await plainSim.clearLocation(udid)
            return .text("Simulated location cleared.")
        }
        guard let lat = try a.optDouble("latitude"), let lon = try a.optDouble("longitude") else {
            throw ToolError("sim_location needs latitude and longitude, or clear true.")
        }
        try await plainSim.setLocation(udid, latitude: lat, longitude: lon)
        return .text("Location set to \(lat), \(lon).")
    }

    func simPrivacy(_ a: ToolArgs) async throws -> ToolOutput {
        let actionRaw = try a.string("action")
        guard let action = PrivacyAction(rawValue: actionRaw) else { throw ToolError("Argument 'action' must be grant, revoke or reset.") }
        let serviceRaw = try a.string("service")
        guard let service = PrivacyService(rawValue: serviceRaw) else {
            throw ToolError("Unknown service '\(serviceRaw)'. Use one of: " + PrivacyService.allCases.map(\.rawValue).joined(separator: ", ") + ".")
        }
        try await plainSim.privacy(try await resolveUDID(a), action, service, bundleID: try a.optString("bundleId"))
        return .text("\(actionRaw) \(serviceRaw) done.")
    }

    func iosLogLines(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try await resolveUDID(a)
        let since = max(1, try a.int("sinceSeconds", default: 60))
        let maxLines = max(1, try a.int("maxLines", default: 200))
        var predicate = try a.optString("predicate")
        if predicate == nil, let p = try a.optString("process") {
            predicate = "process == \"\(p.replacingOccurrences(of: "\"", with: ""))\""
        }
        var args = ["simctl", "spawn", udid, "log", "show", "--last", "\(since)s", "--style", "compact"]
        if let predicate { args += ["--predicate", predicate] }
        let r = try await runner.runChecked(CommandSpec("xcrun", args, timeout: 40))
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return .text(text.isEmpty ? "(no log lines in the last \(since) s)" : TextTools.lastLines(text, maxLines))
    }
}
