import Foundation
import JoinerAppDev
import JoinerProtocol
import JoinerSystem

extension JoinerToolRouter {
    // MARK: Shared helpers

    /// The platform a mobile tool acts on. `platform` wins; then `device` (a simulator udid is a UUID,
    /// anything else is an emulator serial); then the booted devices, preferring a simulator this
    /// session booted. Fails with the running devices listed when the choice is ambiguous.
    func appDevPlatform(_ a: ToolArgs, _ session: SessionID? = nil) async throws -> JoinerAppDev.DevicePlatform {
        if let raw = try a.optString("platform"), !raw.isEmpty {
            switch raw.lowercased() {
            case "ios": return .ios
            case "android": return .android
            default: throw ToolError("Argument 'platform' must be ios or android.")
            }
        }
        if let d = try a.optString("device"), !d.isEmpty { return Self.platform(forDevice: d) }
        let sims = (try? await plainSim.list().devices(booted: true).map(\.udid)) ?? []
        var emus = (try? await adb.devices().filter { $0.isEmulator && $0.state == "device" }.map(\.serial)) ?? []
        // apksim apps hold no lease: this session's own count as its devices, other agents' don't count.
        var ownApkSim = false
        if let session {
            let mine = await apkSims.serials(ownedBy: session), owned = await apkSims.owned
            emus.removeAll { owned.contains($0) && !mine.contains($0) }
            ownApkSim = emus.contains(where: mine.contains)
        }
        if !sims.isEmpty && !emus.isEmpty {
            // The platform of the devices this session holds, when that is one platform.
            if session != nil {
                let held = Set(await admission.leases(heldBy: session).map(\.platform.rawValue))
                if held == ["ios"] { return .ios }
                if held == ["android"] { return .android }
            }
            if await !state.bootedSims(session: session).filter(sims.contains).isEmpty { return .ios }
            if ownApkSim { return .android }
            throw ToolError("Simulators and emulators are both running; pass device (a simulator udid or emulator serial) or platform. "
                            + "Running: " + (sims + emus).joined(separator: ", ") + ".")
        }
        if !emus.isEmpty { return .android }
        if !sims.isEmpty { return .ios }
        throw ToolError("No simulator or emulator is running. Boot one with sim_boot or emu_boot, or pass device.")
    }

    /// A simulator udid is a UUID; emulator serials look like emulator-5554, host:port or apksim:<instance>.
    static func platform(forDevice d: String) -> JoinerAppDev.DevicePlatform { UUID(uuidString: d) != nil ? .ios : .android }

    /// The `device` argument (refused when another agent holds it, unless force), else the device the
    /// calling session holds, else the only booted simulator / running emulator nobody else holds.
    func appDevDevice(_ p: JoinerAppDev.DevicePlatform, _ a: ToolArgs, _ session: SessionID? = nil) async throws -> String {
        if let d = try a.optString("device"), !d.isEmpty { try await checkHolder(d, a); return p == .android ? try await adbSerial(d) : d }
        return p == .ios ? try await resolveUDID(ToolArgs([:]), arg: "device") : try await resolveSerial(ToolArgs([:]), arg: "device")
    }

    /// Platform and device in one step.
    func appDevTarget(_ a: ToolArgs, _ session: SessionID?) async throws -> (JoinerAppDev.DevicePlatform, String) {
        let p = try await appDevPlatform(a, session)
        return (p, try await appDevDevice(p, a, session))
    }

    var uiDriver: UIDriver { UIDriver(runner: runner) }

    func appDevRoot(_ a: ToolArgs, _ session: SessionID?) throws -> String {
        if let p = try a.optString("project"), !p.isEmpty { return (p as NSString).expandingTildeInPath }
        return projectRoot(session) ?? FileManager.default.currentDirectoryPath
    }

    static let toolSlotSlice: Duration = .seconds(95)

    enum HeavySlot {
        case held(HeavyJobTicket)
        /// Not granted in this call: still_queued with a waitId, or the wait failed.
        case notYet(ToolOutput)
    }

    /// Takes the heavy-job lock for a long tool the way heavy_job_begin does, but one call waits at most
    /// `toolSlotSlice`: the tool's own time budget (its catalog timeout, under Codex's tool_timeout_sec)
    /// must still cover the build or run after the wait. If the lock is not free by then the call returns
    /// still_queued with a waitId, the place in line is kept, and calling `tool` again with that waitId
    /// continues the wait. `heavyWaitTimeout` counts from the first call.
    func takeHeavySlot(kind: HeavyJobKind, command: String, session: SessionID?, args a: ToolArgs, tool: String) async throws -> HeavySlot {
        let resume = try Self.waitID(a)
        switch await admission.acquireHeavyJobSliced(kind: kind, command: command, sessionID: session,
                                                     timeout: heavyWaitTimeout, slice: min(waitSlice, Self.toolSlotSlice), resume: resume) {
        case .granted(let t):
            if Task.isCancelled { await admission.release(t); throw CancellationError() }
            return .held(t)
        case .stillQueued(let id, let ahead):
            try Task.checkCancellation()
            return .notYet(.text(Self.stillQueued(tool: tool, id: id, ahead: ahead, what: "the build slot",
                                                  context: await Self.queueContext(admission, waitID: id))))
        case .superseded:
            return .notYet(.text(Self.superseded))
        case .gone:
            try Task.checkCancellation()
            let v = await admission.verdict(forHeavyWork: kind)
            return .notYet(.fail("Not granted within \(Self.seconds(heavyWaitTimeout)) s. Call \(tool) again to rejoin the line. "
                                 + v.reasons.joined(separator: "; ")))
        }
    }

    /// Runs `body` under the heavy-job lock (see `takeHeavySlot`), or returns still_queued.
    func withAppDevHeavyJob(kind: HeavyJobKind, command: String, session: SessionID?, args a: ToolArgs, tool: String,
                            _ body: () async throws -> ToolOutput) async throws -> ToolOutput {
        let ticket: HeavyJobTicket
        switch try await takeHeavySlot(kind: kind, command: command, session: session, args: a, tool: tool) {
        case .held(let t): ticket = t
        case .notYet(let out): return out
        }
        do {
            let r = try await body()
            await admission.release(ticket)
            return r
        } catch {
            await admission.release(ticket)
            throw error
        }
    }

    /// `detail` full asks for more of a large result than the concise default.
    func isFull(_ a: ToolArgs) throws -> Bool { (try a.optString("detail"))?.lowercased() == "full" }

    func uiQuery(_ a: ToolArgs) throws -> UIQuery {
        let q = UIQuery(ref: try a.optString("ref"), id: try a.optString("id"), label: try a.optString("label"))
        if q.isEmpty { throw ToolError("Pass one of ref, id or label.") }
        return q
    }

    static func nearbyLabels(_ s: UISnapshot, limit: Int = 15) -> String {
        let labels = s.elements.map(\.label).filter { !$0.isEmpty }
        if labels.isEmpty { return "The screen shows no labeled elements." }
        return "Labels on screen: " + labels.prefix(limit).map { "\"\($0)\"" }.joined(separator: ", ") + (labels.count > limit ? ", ..." : "")
    }

    // MARK: UI tree

    func uiTree(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let (p, device) = try await appDevTarget(a, session)
        let full = try isFull(a)
        let interactive = try a.bool("interactive_only", default: !full)
        let maxNodes = max(1, try a.int("max_nodes", default: full ? 400 : 150))
        let all = try await uiDriver.snapshot(p, device: device, interactiveOnly: false)
        let snap = interactive ? all.interactive : all
        await state.put(snapshot: snap)
        await state.noteSeen(all, by: session)
        return .text(snap.render(maxNodes: maxNodes))
    }

    func uiTap(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let (p, device) = try await appDevTarget(a, session)
        let hold = try a.optDouble("duration_s").map { min(10, max(0, $0)) }
        if let x = try a.optDouble("x"), let y = try a.optDouble("y") {
            let before = try await beforeAction(a, p, device)
            try await tapPoint(x: x, y: y, hold: hold, platform: p, device: device)
            await record(.tap(nil, x: x, y: y, hold: hold), device: device, screen: before.screen)
            return await afterAction("\(hold == nil ? "Tapped" : "Long-pressed") (\(Self.coord(x)), \(Self.coord(y))) \(p == .ios ? "points" : "pixels").", p, device, before)
        }
        let q: UIQuery
        do { q = try uiQuery(a) } catch { throw ToolError("Pass one of ref, id or label, or both x and y.") }
        let element: UIElement
        var fresh: UISnapshot?
        var extra = ""
        if let ref = q.ref, !ref.isEmpty {
            guard let snap = await state.snapshot(device: device) else {
                throw ToolError("No ui_tree snapshot exists for \(device). Call ui_tree first, or tap by id or label.")
            }
            guard let e = snap.element(ref: ref) else { throw ToolError("Ref \(ref) is not in the latest snapshot (\(snap.version)). Call ui_tree again.") }
            element = e
        } else {
            let snap = await state.adopt(snapshot: try await uiDriver.snapshot(p, device: device, interactiveOnly: false))
            fresh = snap
            guard let hit = snap.best(q) else {
                throw ToolError("No element matches \(q.description). " + Self.nearbyLabels(snap))
            }
            element = hit.element
            if hit.candidates > 1 { extra = " (\(hit.candidates) elements matched; tapped the best visible one. Use ui_tree refs to choose another.)" }
        }
        guard element.isVisible else { throw ToolError("\(UISnapshot.line(element)) has no on-screen area, so it cannot be tapped. Scroll it into view.") }
        let before = try await beforeAction(a, p, device, screen: fresh)
        if let hold {
            try await tapPoint(x: element.center.x, y: element.center.y, hold: hold, platform: p, device: device)
        } else {
            try await uiDriver.tap(element, platform: p, device: device)
        }
        await record(.tap(element, x: element.center.x, y: element.center.y, hold: hold), device: device, screen: before.screen)
        return await afterAction("\(hold == nil ? "Tapped" : "Long-pressed") \(UISnapshot.line(element)).\(extra)", p, device, before)
    }

    /// A tap at a point; with `hold` a press of that many seconds (a swipe that does not move).
    func tapPoint(x: Double, y: Double, hold: Double?, platform p: JoinerAppDev.DevicePlatform, device: String) async throws {
        switch (p, hold) {
        case (.ios, nil): try await simUI.tap(device, x: x, y: y)
        case (.ios, let h?): try await simUI.longPress(device, x: x, y: y, duration: max(0.5, h))
        case (.android, nil): try await adb.tap(device, x: Int(x.rounded()), y: Int(y.rounded()))
        case (.android, let h?):
            let px = Int(x.rounded()), py = Int(y.rounded())
            try await adb.swipe(device, fromX: px, fromY: py, toX: px, toY: py, durationMs: Int(max(0.5, h) * 1000))
        }
    }

    static func coord(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }

    // MARK: Appearance

    func deviceAppearance(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let raw = try a.string("appearance").lowercased()
        guard raw == "light" || raw == "dark" else { throw ToolError("Argument 'appearance' must be light or dark.") }
        let (p, device) = try await appDevTarget(a, session)
        switch p {
        case .ios:
            guard let ap = Appearance(rawValue: raw) else { throw ToolError("Argument 'appearance' must be light or dark.") }
            try await plainSim.setAppearance(device, ap)
        case .android:
            try await adb.setDarkMode(device, raw == "dark")
        }
        return .text("\(p == .ios ? "Simulator" : "Emulator") \(device) is now \(raw).")
    }

    func uiType(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let (p, device) = try await appDevTarget(a, session)
        let text = try a.string("text")
        var field: UIElement?
        let before: ActionBaseline
        if let ref = try a.optString("ref"), !ref.isEmpty {
            guard let e = await state.snapshot(device: device)?.element(ref: ref) else {
                throw ToolError("Ref \(ref) is not in the latest snapshot for \(device). Call ui_tree first.")
            }
            field = e
            before = try await beforeAction(a, p, device)
            try await uiDriver.tap(e, platform: p, device: device)
            await record(.tap(e, x: e.center.x, y: e.center.y, hold: nil), device: device, screen: before.screen)
            try await Task.sleep(nanoseconds: 300_000_000)  // let the keyboard and focus settle
        } else { before = try await beforeAction(a, p, device) }
        try await uiDriver.type(text, platform: p, device: device)
        await record(.type(text, field: field, pressReturn: false), device: device, screen: before.screen)
        return await afterAction("Typed \(text.count) characters.", p, device, before)
    }

    func uiWaitFor(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let (p, device) = try await appDevTarget(a, session)
        let q = UIQuery(id: try a.optString("id"), label: try a.optString("label"))
        if q.isEmpty { throw ToolError("Pass id or label.") }
        let gone = try a.bool("gone", default: false)
        let timeout = min(120, max(0.5, try a.optDouble("timeout_s") ?? 10))
        let out = try await uiDriver.waitFor(q, gone: gone, timeout: timeout, platform: p, device: device)
        let last = await state.adopt(snapshot: out.last)
        let secs = String(format: "%.1f", out.elapsed)
        if out.satisfied {
            await record(.wait(q, found: last.best(q)?.element, gone: gone, timeout: timeout), device: device, screen: last)
            if gone { return .text("\(q.description) is gone after \(secs) s (\(out.polls) polls).") }
            let line = last.best(q).map { UISnapshot.line($0.element) } ?? ""
            return .text("Found \(q.description) after \(secs) s (\(out.polls) polls): \(line)")
        }
        let why = gone ? "is still visible" : "did not appear"
        return .fail("\(q.description) \(why) after \(secs) s (\(out.polls) polls). " + Self.nearbyLabels(out.last))
    }

    func uiAssert(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let (p, device) = try await appDevTarget(a, session)
        let q = UIQuery(id: try a.optString("id"), label: try a.optString("label"))
        if q.isEmpty { throw ToolError("Pass id or label.") }
        let wantVisible = try a.bool("visible", default: true)
        let snap = await state.adopt(snapshot: try await uiDriver.snapshot(p, device: device, interactiveOnly: false))
        let visible = snap.isVisible(q)
        if visible == wantVisible { await record(.check(q, found: snap.best(q)?.element, visible: visible), device: device, screen: snap); return .text("PASS: \(q.description) is \(visible ? "visible" : "not visible").") }
        return .fail("FAIL: expected \(q.description) to be \(wantVisible ? "visible" : "not visible"), but it is \(visible ? "visible" : "not visible"). " + Self.nearbyLabels(snap))
    }

    // MARK: Logs and crashes

    /// CFBundleExecutable of an installed simulator app, read from its Info.plist. Nil when it cannot be found.
    func iosExecutableName(udid: String, bundleID: String) async -> String? {
        guard let path = try? await plainSim.appContainer(udid, bundleID: bundleID, kind: .app) else { return nil }
        let url = URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines) + "/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["CFBundleExecutable"] as? String
    }

    func appLogs(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        if try a.bool("raw", default: false) { return try await rawDeviceLogs(a, session) }
        guard let target = try a.optString("bundle_or_package"), !target.isEmpty else {
            throw ToolError("Pass bundle_or_package (the app's bundle id or package name), or raw true for the whole device log.")
        }
        let levelRaw = try a.optString("level") ?? "error"
        guard let level = AppLogLevel(rawValue: levelRaw) else { throw ToolError("Argument 'level' must be error, warning, info or debug.") }
        let since = min(86_400, max(1, try a.int("since_s", default: 120)))
        let grep = try a.optString("grep")
        let maxLines = min(1000, max(1, try a.int("max_lines", default: try isFull(a) ? 400 : 120)))
        let (p, device) = try await appDevTarget(a, session)
        var header = ""
        let raw: String
        switch p {
        case .ios:
            let proc = await iosExecutableName(udid: device, bundleID: target)
            raw = try await runner.runChecked(AppLogs.iosCommand(udid: device, subsystem: target, process: proc, level: level, sinceSeconds: since)).out
            header = "iOS \(target)" + (proc.map { " (process \($0))" } ?? "")
        case .android where ApkSim.isApkSim(device):
            // apksim's log buffer is the app's own process, so it needs no pid filter.
            try Self.requirePackage(target)
            let prio = ["error": "E", "warning": "W", "info": "I", "debug": "D"][levelRaw] ?? "E"
            raw = try await ApkSim(runner: runner).logcat(device, lines: 5000, filter: ["*:" + prio])
            header = "Android \(target) (apksim)"
        case .android:
            try Self.requirePackage(target)
            let pid = (try? await adbRun(device, ["shell", "pidof", "-s", target], timeout: 10))?.out.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasPid = Int(pid) != nil
            raw = try await runner.runChecked(AppLogs.androidCommand(serial: device, pid: hasPid ? pid : nil, level: level)).out
            header = "Android \(target)" + (hasPid ? " (pid \(pid))" : " (not running; showing lines that mention the package)")
            if !hasPid {
                let text = AppLogs.compact(raw, grep: target, maxLines: maxLines)
                return .text(text.isEmpty ? "\(header): no matching lines. The app is not running; try crash_list." : "\(header)\n\(text)")
            }
        }
        let text = AppLogs.compact(raw, grep: grep, maxLines: maxLines)
        // `log show` and logcat -d cover the past only; since_s limits the iOS window. Android returns the buffer.
        return .text(text.isEmpty ? "\(header): no \(levelRaw) lines" + (p == .ios ? " in the last \(since) s." : ".") : "\(header), level \(levelRaw), repeats collapsed to (xN):\n\(text)")
    }

    /// `app_logs` with raw true: the simulator's `log show` or logcat, optionally narrowed to the app's
    /// process, a minimum level and a grep, newest last.
    func rawDeviceLogs(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let (p, device) = try await appDevTarget(a, session)
        let target = try a.optString("bundle_or_package").flatMap { $0.isEmpty ? nil : $0 }
        let level = try a.optString("level")
        let since = min(86_400, max(1, try a.int("since_s", default: 120)))
        let maxLines = min(2000, max(1, try a.int("max_lines", default: try isFull(a) ? 1000 : 200)))
        var args: [String: Any] = ["maxLines": 1_000_000]
        let out: ToolOutput
        switch p {
        case .ios:
            args["udid"] = device; args["sinceSeconds"] = since
            if let target, let proc = await iosExecutableName(udid: device, bundleID: target) { args["process"] = proc }
            if let level, level != "debug" {
                let types = ["error": "'error', 'fault'", "warning": "'error', 'fault', 'default'", "info": "'error', 'fault', 'default', 'info'"][level] ?? ""
                var pred = "messageType IN {\(types)}"
                if let proc = args["process"] as? String { pred = "process == \"\(proc)\" AND " + pred }
                args["predicate"] = pred
            }
            out = try await iosLogLines(ToolArgs(args))
        case .android:
            args["serial"] = device
            if let target { args["package"] = target }
            if let level { args["minPriority"] = ["error": "E", "warning": "W", "info": "I", "debug": "D"][level] ?? "V" }
            out = try await androidLogLines(ToolArgs(args))
        }
        guard out.ok, let text = out.text else { return out }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let g = try a.optString("grep"), !g.isEmpty { lines = lines.filter { $0.localizedCaseInsensitiveContains(g) } }
        if lines.isEmpty { return .text("(no matching log lines)") }
        return .text(lines.suffix(maxLines).joined(separator: "\n"))
    }

    func crashList(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let p = try await appDevPlatform(a, session)
        let target = try a.string("bundle_or_package")
        switch p {
        case .ios:
            let udid = try? await appDevDevice(.ios, a)
            let proc = await udid.asyncFlatMap { await self.iosExecutableName(udid: $0, bundleID: target) }
            let list = CrashReports.listIOS(directories: CrashReports.iosDirectories(udid: udid), bundleID: target, process: proc)
            if list.isEmpty { return .text("No crash reports for \(target) in ~/Library/Logs/DiagnosticReports" + (udid != nil ? " or the simulator's CrashReporter folder" : "") + ".") }
            let f = ISO8601DateFormatter()
            let rows = list.map { "\($0.id) | \($0.date.map(f.string) ?? "?") | \($0.summary)" }
            return .text("Newest first. Read one with crash_read (platform ios, id).\nid | modified | summary\n" + rows.joined(separator: "\n"))
        case .android:
            let serial = try await appDevDevice(.android, a)
            try requireAVD(serial, "Crash reading (use app_logs there)")
            let out = try await adbRun(serial, ["logcat", "-b", "crash", "-d", "-v", "threadtime"], timeout: 40).out
            let crashes = CrashReports.parseAndroidCrashes(out, package: target)
            if crashes.isEmpty { return .text("No crashes for \(target) in the device crash buffer.") }
            let rows = crashes.prefix(15).map { "android:\($0.index) | \($0.time) | \($0.process) | \($0.headline)" }
            return .text("Newest first (the crash buffer clears on reboot). Read one with crash_read (platform android, id, same bundle_or_package).\nid | time | process | headline\n" + rows.joined(separator: "\n"))
        }
    }

    func crashRead(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let p = try await appDevPlatform(a, session)
        let id = try a.string("id")
        let frames = min(40, max(3, try a.int("max_frames", default: try isFull(a) ? 40 : 12)))
        switch p {
        case .ios:
            let udid = try? await appDevDevice(.ios, a)
            guard let path = CrashReports.resolveIOS(id: id, directories: CrashReports.iosDirectories(udid: udid)) else {
                throw ToolError("No crash report with id \"\(id)\". Use an id from crash_list.")
            }
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { throw ToolError("Could not read \(path).") }
            let d = CrashReports.detailIOS(text: text, maxFrames: frames)
            return .text("Crash report \(id) (\(path))\n" + d.lines.joined(separator: "\n"))
        case .android:
            guard id.hasPrefix("android:"), let n = Int(id.dropFirst(8)) else { throw ToolError("Android ids look like android:1 (from crash_list).") }
            let serial = try await appDevDevice(.android, a)
            try requireAVD(serial, "Crash reading (use app_logs there)")
            let out = try await adbRun(serial, ["logcat", "-b", "crash", "-d", "-v", "threadtime"], timeout: 40).out
            let crashes = CrashReports.parseAndroidCrashes(out, package: try a.optString("bundle_or_package"))
            guard let c = crashes.first(where: { $0.index == n }) else { throw ToolError("No crash \(id) in the buffer now. Run crash_list again.") }
            return .text(CrashReports.androidDetail(c, maxFrames: frames).lines.joined(separator: "\n"))
        }
    }

    // MARK: Performance

    func perfTrace(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let p = try await appDevPlatform(a, session)
        let target = try a.string("bundle_or_package")
        let raw = try a.optString("template") ?? "time"
        guard let template = PerfTemplate(rawValue: raw) else { throw ToolError("Argument 'template' must be time, alloc or launch.") }
        let seconds = min(60, max(3, try a.int("seconds", default: 10)))
        let device = try await appDevDevice(p, a, session)
        let dir = TraceStore.defaultDirectory()
        let removed = TraceStore.cleanup(directory: dir)
        let cleanup = removed.isEmpty ? "" : "\nRemoved \(removed.count) trace file(s) older than 3 days."
        if p == .android { try Self.requirePackage(target) }
        return try await withAppDevHeavyJob(kind: .other, command: "perf_trace \(raw) \(target)", session: session, args: a, tool: "perf_trace") {
            switch p {
            case .ios: return try await perfIOS(template: template, udid: device, bundleID: target, seconds: seconds, dir: dir, cleanup: cleanup)
            case .android: return try await perfAndroid(template: template, serial: device, package: target, seconds: seconds, dir: dir, cleanup: cleanup)
            }
        }
    }

    private func perfIOS(template: PerfTemplate, udid: String, bundleID: String, seconds: Int, dir: String, cleanup: String) async throws -> ToolOutput {
        var proc = await iosExecutableName(udid: udid, bundleID: bundleID)
        // xctrace cannot find a simulator app by executable name; a pid works.
        if template != .launch, let list = try? await runner.run(CommandSpec("xcrun", ["simctl", "spawn", udid, "launchctl", "list"], timeout: 20)),
           let pid = Perf.simAppPID(launchctlList: list.out, bundleID: bundleID) { proc = String(pid) }
        let out = TraceStore.newPath(directory: dir, label: bundleID, template: template, ext: "trace")
        var launchPath: String?
        if template == .launch {
            launchPath = try? await plainSim.appContainer(udid, bundleID: bundleID, kind: .app).trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try? await plainSim.terminate(udid, bundleID: bundleID)
        } else if proc == nil {
            throw ToolError("Could not find the executable of \(bundleID) on \(udid). Install it with sim_install and launch it with sim_launch first.")
        }
        let r = try await runner.run(Perf.xctraceRecord(template: template, udid: udid, seconds: seconds, output: out, attach: proc, launchPath: launchPath))
        guard r.exitCode == 0 || FileManager.default.fileExists(atPath: out) else {
            return .fail("xctrace record failed (exit \(r.exitCode)): " + String((r.err.isEmpty ? r.out : r.err).suffix(600)))
        }
        let toc = try? await runner.run(Perf.xctraceTOC(trace: out))
        let summary = Perf.parseTOC(toc?.out ?? "")
        return .text(Perf.formatTraceSummary(summary, path: out, sizeBytes: TraceStore.sizeOnDisk(out), requestedSeconds: seconds) + cleanup)
    }

    private func perfAndroid(template: PerfTemplate, serial: String, package: String, seconds: Int, dir: String, cleanup: String) async throws -> ToolOutput {
        try requireAVD(serial, "perf_trace")
        let local = TraceStore.newPath(directory: dir, label: package, template: template, ext: "pftrace")
        _ = try? await adbRun(serial, ["shell", "dumpsys", "gfxinfo", package, "reset"], timeout: 20)
        var launchLine = ""
        let runnerCopy = runner
        let spec = Perf.perfettoCommand(serial: serial, seconds: seconds, template: template)
        async let rec = runnerCopy.run(spec)
        if template == .launch {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            _ = try? await adbRun(serial, ["shell", "am", "force-stop", package], timeout: 15)
            let resolved = (try? await adbRun(serial, ["shell", "cmd", "package", "resolve-activity", "--brief", package], timeout: 15))?.out
            if let comp = resolved.flatMap(Perf.parseResolvedActivity), SafeInput.isValidActivity(comp) {
                let w = try? await adbRun(serial, ["shell", "am", "start", "-W", "-n", comp], timeout: 60)
                let t = Perf.parseStartW(w?.out ?? "")
                launchLine = "\nLaunch: TotalTime \(t.totalMs.map(String.init) ?? "?") ms, WaitTime \(t.waitMs.map(String.init) ?? "?") ms (status \(t.status ?? "?"))"
            } else { launchLine = "\nLaunch timing skipped: could not resolve the launcher activity." }
        }
        let result = try await rec
        guard result.exitCode == 0 else { return .fail("perfetto failed (exit \(result.exitCode)): " + String((result.err.isEmpty ? result.out : result.err).suffix(600))) }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        _ = try await adbRun(serial, ["pull", Perf.perfettoDevicePath, local], timeout: 120)
        _ = try? await adbRun(serial, ["shell", "rm", Perf.perfettoDevicePath], timeout: 15)
        var lines = ["Trace saved: \(local) (\(TraceStore.sizeOnDisk(local) / 1_048_576) MB). Open it at ui.perfetto.dev; it is not returned here."]
        if let g = (try? await adbRun(serial, ["shell", "dumpsys", "gfxinfo", package], timeout: 20))?.out {
            let s = Perf.parseGfxInfo(g)
            if let n = s.totalFrames {
                lines.append("Frames: \(n) rendered, \(s.jankyFrames ?? 0) janky" + (s.jankyPercent.map { String(format: " (%.1f%%)", $0) } ?? "")
                             + ", p50 \(s.p50ms ?? 0) ms, p90 \(s.p90ms ?? 0) ms, p99 \(s.p99ms ?? 0) ms")
            }
        }
        if let m = (try? await adbRun(serial, ["shell", "dumpsys", "meminfo", package], timeout: 20))?.out, let kb = Perf.parseMeminfoTotalKB(m) {
            lines.append("Memory: total PSS \(kb / 1024) MB")
        }
        return .text(lines.joined(separator: "\n") + launchLine + cleanup)
    }
}

extension Optional where Wrapped: Sendable {
    func asyncFlatMap<T>(_ f: (Wrapped) async -> T?) async -> T? {
        guard let v = self else { return nil }
        return await f(v)
    }
}
