import Foundation
import JoinerAppDev
import JoinerProtocol

extension JoinerToolRouter {
    // MARK: Emulator extras

    func emuSnapshot(_ a: ToolArgs) async throws -> ToolOutput {
        let raw = try a.string("action")
        guard let action = Adb.SnapshotAction(rawValue: raw) else { throw ToolError("Argument 'action' must be save, load, list or delete.") }
        let serial = try await resolveSerial(a)
        try requireAVD(serial, "emu_snapshot")
        let out: String
        do { out = try await adb.snapshot(serial, action, name: try a.optString("name")) }
        catch AppDevError.invalid(let m) { throw ToolError(m) }
        switch action {
        case .list: return .text(out.isEmpty ? "No snapshots." : out)
        case .load: return .text("Loaded snapshot \(try a.string("name")) on \(serial). Apps and screen state are restored; take a fresh ui_tree.")
        default: return .text("\(action.rawValue.capitalized) snapshot \(try a.string("name")) done on \(serial).")
        }
    }

    func emuAnimations(_ a: ToolArgs) async throws -> ToolOutput {
        let mode = try a.string("mode")
        guard mode == "on" || mode == "off" else { throw ToolError("Argument 'mode' must be on or off.") }
        let serial = try await resolveSerial(a)
        try requireAVD(serial, "emu_animations")
        try await adb.setAnimations(serial, enabled: mode == "on")
        return .text("Animations \(mode) on \(serial) (window, transition and animator scales).")
    }

    // MARK: Simulator extras

    func simClone(_ a: ToolArgs) async throws -> ToolOutput {
        let src = try a.string("source_udid"), name = try a.string("name")
        do {
            let udid = try await plainSim.clone(src, name: name)
            return .text("Cloned \(src) to \"\(name)\" (udid \(udid)). It is shut down; boot it with sim_boot.")
        } catch AppDevError.invalid(let m) { throw ToolError(m) }
    }

    func simErase(_ a: ToolArgs) async throws -> ToolOutput {
        let udid = try a.string("udid")
        do { try await plainSim.eraseChecked(udid) } catch AppDevError.invalid(let m) { throw ToolError(m) }
        return .text("Erased \(udid): apps, data and settings are back to factory state.")
    }

    func simGolden(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let action = try a.string("action")
        let base = try a.optString("name") ?? "default"
        let golden = GoldenDevice.goldenName(base)
        let list = try await plainSim.list()
        let existing = list.devices.first { $0.name == golden && $0.isAvailable }
        switch action {
        case "save":
            let src = try a.string("udid")
            if let e = existing {
                guard try a.bool("replace", default: false) else {
                    throw ToolError("Golden device \"\(golden)\" already exists (\(e.udid)). Pass replace true to overwrite it.")
                }
                if e.isBooted { throw ToolError("The existing golden device is booted; shut it down first.") }
                try await plainSim.delete(e.udid)
            }
            do {
                let udid = try await plainSim.clone(src, name: golden)
                return .text("Saved golden device \"\(golden)\" (udid \(udid)). Never boot it directly; use sim_golden boot to get a disposable clone.")
            } catch AppDevError.invalid(let m) { throw ToolError(m) }
        case "boot":
            guard let g = existing else { throw ToolError("No golden device \"\(golden)\". Prepare a simulator (install the app, grant permissions, sign in), shut it down, then call sim_golden save with its udid.") }
            let tag = String(UUID().uuidString.prefix(4)).lowercased()
            let cloneUDID = try await plainSim.clone(g.udid, name: GoldenDevice.runName(base, tag: tag))
            do {
                _ = try await bootSimulator(cloneUDID, name: nil, session: session, purpose: .agent, request: try simModeRequest(a),
                                            root: simProjectRoot(a, session))
            } catch AppDevError.leaseDenied(let id) {
                try? await plainSim.delete(cloneUDID)
                return .fail(await leaseDeniedMessage(id: id))
            }
            await state.noteBooted(sim: cloneUDID, session: session)
            return .text("Booted a fresh clone of \"\(golden)\": udid \(cloneUDID). Use it like any simulator. When finished, sim_shutdown it, then sim_golden cleanup removes spent clones.")
        case "list":
            let rows = list.devices.filter { GoldenDevice.isGolden($0.name) || GoldenDevice.isRunClone($0.name) }
                .map { "\($0.udid) | \($0.name) | \($0.state)" }
            return .text(rows.isEmpty ? "No golden devices or run clones." : "udid | name | state\n" + rows.joined(separator: "\n"))
        case "cleanup":
            let spent = list.devices.filter { GoldenDevice.isRunClone($0.name) && !$0.isBooted }
            for d in spent { try? await plainSim.delete(d.udid) }
            return .text(spent.isEmpty ? "No shut-down run clones to remove." : "Deleted \(spent.count) run clone(s).")
        default: throw ToolError("Argument 'action' must be save, boot, list or cleanup.")
        }
    }

    // MARK: Maestro

    func flowList(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let root = try appDevRoot(a, session)
        let dir = (try a.optString("dir") ?? ".maestro")
        let path = dir.hasPrefix("/") ? dir : root + "/" + dir
        let flows = MaestroFlows.list(directory: path)
        var head = ""
        if !(await MaestroTool.isAvailable(runner: runner)) { head = "Note: maestro is not installed, so flow_run will not work. " + MaestroTool.installHint + "\n" }
        if flows.isEmpty { return .text(head + "No flows found in \(path). Create one with flow_write.") }
        let rows = flows.map { "\($0.relativePath) | appId \($0.appID ?? "?") | \($0.commandCount) commands" + ($0.name.map { " | \($0)" } ?? "") }
        return .text(head + "Flows in \(path):\n" + rows.joined(separator: "\n"))
    }

    func flowWrite(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let raw = try a.string("name")
        guard let name = MaestroFlows.safeName(raw) else { throw ToolError("name must be letters, digits, dash or underscore (no path).") }
        let yaml = try a.string("yaml")
        let problems = MaestroFlows.validate(yaml)
        if !problems.isEmpty { return .fail("Flow not saved. Fix these first:\n- " + problems.joined(separator: "\n- ")) }
        let dir = try appDevRoot(a, session) + "/.maestro"
        let path = dir + "/" + name + ".yaml"
        if FileManager.default.fileExists(atPath: path), !(try a.bool("overwrite", default: false)) {
            throw ToolError("\(path) exists. Pass overwrite true to replace it.")
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try yaml.write(toFile: path, atomically: true, encoding: .utf8)
        return .text("Saved \(path). Run it with flow_run.")
    }

    func flowRun(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard await MaestroTool.isAvailable(runner: runner) else { return .fail(MaestroTool.installHint) }
        let p = try await appDevPlatform(a, session)
        let root = try appDevRoot(a, session)
        let file = try a.string("file")
        let path = file.hasPrefix("/") ? file : root + "/" + file
        guard FileManager.default.fileExists(atPath: path) else { throw ToolError("No flow file at \(path). List flows with flow_list.") }
        let device = try await appDevDevice(p, a, session)
        try requireAVD(device, "flow_run")
        let env = try a.stringArray("env")
        if let bad = env.first(where: { $0.prefixMatch(of: /[A-Za-z_][A-Za-z0-9_]*=/) == nil }) {
            throw ToolError("env takes NAME=value entries; '\(bad.prefix(20))' isn't one.")
        }
        return try await withAppDevHeavyJob(kind: .other, command: "maestro test \((file as NSString).lastPathComponent)", session: session, args: a, tool: "flow_run") {
            let out = TraceStore.defaultDirectory() + "/maestro-\(Int(Date().timeIntervalSince1970))"
            try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
            let junit = out + "/report.xml", debug = out + "/debug"
            var spec = CommandSpec("maestro", MaestroTool.testArguments(file: path, platform: p, device: device, junitPath: junit, debugDir: debug, env: env), timeout: 900)
            spec.currentDirectory = root
            let r = try await runner.run(spec)
            if r.timedOut { return .fail("maestro timed out after 900 s on \(file).") }
            let report = MaestroParser.report(junit: try? String(contentsOfFile: junit, encoding: .utf8), console: r.out + "\n" + r.err,
                                              screenshot: MaestroParser.failureScreenshot(in: debug), exitCode: r.exitCode)
            return .result(report.passed, MaestroParser.format(report, flowFile: file))
        }
    }

    // MARK: Screenshot studio

    func storeCapture(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let plan: StoreCapturePlan
        do { plan = try StoreCapturePlan.parse(try a.string("plan_json")) } catch AppDevError.invalid(let m) { throw ToolError(m) }
        let root = try appDevRoot(a, session)
        let storeDir = root + "/.joiner/store"
        try StoreProjectFiles.writePlan(plan, root: root)   // the Store screen reads this
        let shots = plan.expand()
        let needsFlows = plan.screens.contains { $0.flow != nil }
        let maestroOK = needsFlows ? await MaestroTool.isAvailable(runner: runner) : false
        func run() async throws -> ToolOutput {
            var written: [String] = [], problems: [String] = [], notes: [String] = []
            if needsFlows && !maestroOK { problems.append("Some screens name a flow but maestro is not installed; they use deepLink or the launch screen instead. " + MaestroTool.installHint) }
            for device in plan.devices {
                try Task.checkCancellation()
                let all = try await plainSim.list().devices
                guard let sim = all.first(where: { $0.name == device && $0.isAvailable }) ?? all.first(where: { $0.udid == device }) else {
                    problems.append("No simulator named \"\(device)\". Create it or fix the name (sim_list).")
                    continue
                }
                do { try await checkHolder(sim.udid, a) } catch { problems.append("\(error)"); continue }
                var booted = false
                // Store media runs stock: wallpaper, widgets and posters must render.
                if !sim.isBooted {
                    do {
                        if let note = try await bootSimulator(sim.udid, name: sim.name, session: session, purpose: .storeMedia, root: root) {
                            notes.append("\(device): \(note)")
                        }
                    }
                    catch AppDevError.leaseDenied(let id) { problems.append(await leaseDeniedMessage(id: id)); continue }
                    await state.noteBooted(sim: sim.udid, session: session)
                    booted = true
                } else if let plan = await simPlan(purpose: .storeMedia, request: SimModeRequest(mode: nil, keep: []), root: root) {
                    do {
                        let note = try await claimingSimulator(sim.udid) { await applySimPlan(plan, udid: sim.udid, booted: true, explicit: true) }
                        if let note { notes.append("\(device): \(note)") }
                    } catch let e as ToolError { problems.append("\(device): \(e.message)"); continue }
                }
                do {
                    try await plainSim.overrideStatusBar(sim.udid, StoreCapturePlan.statusBar)
                    for shot in shots where shot.device == device {
                        try Task.checkCancellation()
                        do {
                            let file = try await captureShot(shot, udid: sim.udid, bundleID: plan.bundleID, project: root, maestro: maestroOK)
                            written.append(file.path)
                            if let w = file.warning { problems.append(w) }
                        } catch {
                            problems.append("\(shot.relativePath): \(error)")
                        }
                    }
                } catch { problems.append("\(device): \(error)") }
                try? await plainSim.clearStatusBar(sim.udid)
                if booted {
                    try? await Simctl(runner: runner, gate: deviceGate(session)).shutdown(sim.udid)
                    await state.noteShutdown(sim: sim.udid)
                }
            }
            var lines = ["Captured \(written.count) of \(shots.count) screenshots under \(storeDir)."]
            lines += written.prefix(60).map { "  " + $0.replacingOccurrences(of: storeDir + "/", with: "") }
            lines += notes
            if !problems.isEmpty { lines.append("Problems:"); lines += problems.prefix(20).map { "- " + $0 } }
            lines.append("Next: store_frame adds captions and device framing; screenshot_plan checks sizes.")
            return .result(written.count == shots.count, lines.joined(separator: "\n"))
        }
        return needsFlows && maestroOK
            ? try await withAppDevHeavyJob(kind: .other, command: "store_capture (maestro flows)", session: session, args: a, tool: "store_capture", run)
            : try await run()
    }

    /// Runs a flow that ends on the screen to capture.
    func runCaptureFlow(_ flow: String, _ p: JoinerAppDev.DevicePlatform, device: String, project: String) async throws {
        var spec = CommandSpec("maestro", ["--platform", p.rawValue, "--device", device, "test", flow], timeout: 600)
        spec.currentDirectory = project
        let r = try await runner.run(spec)
        if r.exitCode != 0 { throw ToolError("flow \(flow) failed: " + String((r.err.isEmpty ? r.out : r.err).suffix(300))) }
    }

    private func captureShot(_ s: StoreShot, udid: String, bundleID: String, project: String, maestro: Bool) async throws -> (path: String, warning: String?) {
        _ = try? await plainSim.terminate(udid, bundleID: bundleID)
        try await plainSim.setAppearance(udid, s.appearance)
        _ = try await plainSim.launch(udid, bundleID: bundleID, args: s.launchArguments)
        if let flow = s.screen.flow, maestro {
            try await runCaptureFlow(flow, .ios, device: udid, project: project)
        } else if let link = s.screen.deepLink {
            try await plainSim.openURL(udid, url: link)
        }
        try await Task.sleep(nanoseconds: UInt64(max(0, s.screen.settle) * 1e9))
        let png = try await plainSim.screenshot(udid)
        let dest = project + "/.joiner/store/" + s.relativePath
        try FileManager.default.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try png.write(to: URL(fileURLWithPath: dest))
        var warning: String?
        if let expected = ScreenshotSpec.simulatorNativeSize[s.device], let info = ScreenshotSpec.pngInfo(png), info.size != expected {
            warning = "\(s.relativePath) is \(info.size.label), expected \(expected.label) for \(s.device)."
        }
        return (dest, warning)
    }

    func storeFrame(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let input = (try a.string("input") as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: input) else { throw ToolError("Cannot read \(input).") }
        let device: StoreDevice
        do { device = try StoreDevice.resolve(try a.string("device")) } catch AppDevError.invalid(let m) { throw ToolError(m) }
        let output = try a.optString("output").map { ($0 as NSString).expandingTildeInPath }
            ?? ((input as NSString).deletingLastPathComponent + "/framed/" + (input as NSString).lastPathComponent)
        do {
            let r = try StoreFrame.render(screenshot: data, caption: try a.string("caption"), backgroundHex: try a.string("background_hex"),
                                          device: device, output: output)
            var lines = ["Framed \(r.size.label) PNG (no alpha): \(r.outputPath)", "Caption font \(Int(r.fontSize)) px."]
            lines += r.notes
            return .result(!r.captionOverflow, lines.joined(separator: "\n") + (r.captionOverflow ? "\nThe file was written, but the caption overflows. Shorten it and run again." : ""))
        } catch AppDevError.invalid(let m) { throw ToolError(m) }
    }

    func appPreviewMake(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let rec = (try a.string("recording") as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: rec) else { throw ToolError("No recording at \(rec).") }
        let device: StoreDevice
        do { device = try StoreDevice.resolve(try a.string("device")) } catch AppDevError.invalid(let m) { throw ToolError(m) }
        let dur: Double
        do { dur = try AppPreviewSpec.duration(start: try a.double("start_s"), end: try a.double("end_s")) } catch AppDevError.invalid(let m) { throw ToolError(m) }
        guard let size = AppPreviewSpec.size(for: device, landscape: try a.bool("landscape", default: false)) else {
            throw ToolError("No App Preview size known for \(device.name).")
        }
        let out = try a.optString("output").map { ($0 as NSString).expandingTildeInPath }
            ?? (try appDevRoot(a, session) + "/.joiner/store/previews/" + ((rec as NSString).lastPathComponent as NSString).deletingPathExtension + "-" + GoldenDevice.sanitize(device.name) + ".mp4")
        guard (try? await runner.run(CommandSpec("ffmpeg", ["-version"], timeout: 15)))?.exitCode == 0 else {
            return .fail("ffmpeg is not installed. Install it with: brew install ffmpeg")
        }
        try FileManager.default.createDirectory(atPath: (out as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let args = AppPreviewSpec.ffmpegArguments(input: rec, output: out, start: try a.double("start_s"), duration: dur, size: size)
        return try await withAppDevHeavyJob(kind: .ffmpeg, command: "ffmpeg app preview", session: session, args: a, tool: "app_preview_make") {
            let r = try await runner.run(CommandSpec("ffmpeg", ["-nostdin", "-loglevel", "error"] + args, timeout: 900))
            guard r.exitCode == 0, FileManager.default.fileExists(atPath: out) else {
                return .fail("ffmpeg failed (exit \(r.exitCode)): " + String((r.err.isEmpty ? r.out : r.err).suffix(500)))
            }
            let mb = TraceStore.sizeOnDisk(out) / 1_048_576
            let slim = await state.isSlimRecording(rec)
                ? "\nThe recording came from a slim simulator, where wallpaper and widgets may be missing. For the App Store, record again on a stock one (sim_mode with mode stock)." : ""
            return .text("App Preview written: \(out)\n\(size.label), 30 fps, H.264, silent stereo AAC, \(String(format: "%.1f", dur)) s, \(mb) MB.\n\(AppPreviewSpec.unverifiedNote)" + slim)
        }
    }
}
