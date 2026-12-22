import Foundation
import JoinerAppDev
import JoinerProtocol
import Synchronization

/// Saves a tool's pictures to the owner's Showcase as a page of the calling agent. The daemon installs it.
public enum ProofPages {
    public typealias Save = @Sendable (SessionID, _ title: String, _ summary: String?, _ pictures: [(path: String, caption: String)]) async -> (ok: Bool, text: String)?
    private static let sink = Mutex<Save?>(nil)
    public static func install(_ f: @escaping Save) { sink.withLock { $0 = f } }
    static func save(_ id: SessionID, title: String, summary: String?, pictures: [(path: String, caption: String)]) async -> (ok: Bool, text: String)? {
        await sink.withLock { $0 }?(id, title, summary, pictures)
    }
}

/// One device of a proof sheet and how to get it running.
private struct ProofDevice {
    enum Start { case running, simulator, golden(String), avd(String) }
    var platform: JoinerAppDev.DevicePlatform
    /// The udid or serial; for an AVD that isn't up yet, its name.
    var id: String
    var name: String
    var start: Start
}

/// Appearance and text size of one column; nil leaves the device as it is.
private struct ProofLook {
    var appearance: Appearance?
    var size: ProofTextSize?
    var label: String { [appearance?.rawValue, size.map { $0.rawValue + " text" }].compactMap { $0 }.joined(separator: ", ") }
}

enum ProofTextSize: String, CaseIterable {
    case `default`, large, largest
    var ios: ContentSize { switch self { case .default: .large; case .large: .extraExtraExtraLarge; case .largest: .accessibilityExtraExtraExtraLarge } }
    var android: Double { switch self { case .default: 1; case .large: 1.3; case .largest: 2 } }
}

extension JoinerToolRouter {
    static let proofMaxShots = 48

    /// `proof_sheet`: every screen on every device and look, in one picture for the agent and a Showcase page
    /// for the owner. Devices that aren't running are booted one at a time under a lease, and shut down again.
    func proofSheet(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let root = try appDevRoot(a, session)
        let plan = StoreProjectFiles.readPlan(root: root)
        let flows = MaestroFlows.list(directory: root + "/.maestro").sorted { $0.relativePath < $1.relativePath }
        let flowApps = Set(flows.compactMap(\.appID))
        let oneApp = flowApps.count == 1 ? flowApps.first : nil
        let apps: [JoinerAppDev.DevicePlatform: String] = [
            .ios: try a.optString("ios_app") ?? plan?.bundleID ?? oneApp,
            .android: try a.optString("android_app") ?? oneApp,
        ].compactMapValues { $0.flatMap { $0.isEmpty ? nil : $0 } }
        if apps.isEmpty { throw ToolError("Pass ios_app and/or android_app: the project has no store plan or flows to read them from.") }
        if let p = apps[.android] { try Self.requirePackage(p) }

        var notes: [String] = []
        var screens = try Self.proofScreens(json: try a.optString("screens_json")) ?? plan?.screens
            ?? flows.map { StoreScreen(name: $0.name ?? ($0.relativePath as NSString).deletingPathExtension, flow: ".maestro/" + $0.relativePath,
                                       deepLink: nil, launchArguments: [], settle: 1) }
        if screens.isEmpty { screens = [StoreScreen(name: "Launch", flow: nil, deepLink: nil, launchArguments: [], settle: 2)] }
        let looks = try proofLooks(a)
        var failures: [String] = []
        let devices = try await proofDevices(a, session, apps: apps, failures: &failures)
        guard !devices.isEmpty else {
            throw ToolError(failures.isEmpty ? "No simulator or emulator you may use is running. Boot one (sim_boot, emu_boot) or pass devices." : failures.joined(separator: "\n"))
        }
        let total = screens.count * looks.count * devices.count
        guard total <= Self.proofMaxShots else {
            throw ToolError("That is \(total) screenshots; the most is \(Self.proofMaxShots). Use fewer screens, devices, appearances or text sizes.")
        }

        let usesFlows = screens.contains { $0.flow != nil }
        let maestro = usesFlows ? await MaestroTool.isAvailable(runner: runner) : false
        let title = (try a.optString("title")).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? "Proof sheet"
        let run: () async throws -> ToolOutput = { [failures, notes, screens] in
            try await self.captureProof(title: title, screens: screens, looks: looks, devices: devices, apps: apps, root: root, maestro: maestro,
                                        session: session, failures: failures, notes: notes)
        }
        if usesFlows && !maestro { notes.append(MaestroTool.installHint) }
        return usesFlows && maestro
            ? try await withAppDevHeavyJob(kind: .other, command: "proof_sheet (maestro flows)", session: session, args: a, tool: "proof_sheet", run)
            : try await run()
    }

    // MARK: Inputs

    static func proofScreens(json: String?) throws -> [StoreScreen]? {
        guard let json, !json.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let raw = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]], !raw.isEmpty else {
            throw ToolError("screens_json must be a JSON array of objects, each with a name.")
        }
        return try raw.map { s in
            guard let name = s["name"] as? String, !name.isEmpty else { throw ToolError("Every screen in screens_json needs a name.") }
            return StoreScreen(name: name, flow: s["flow"] as? String, deepLink: s["deepLink"] as? String,
                               launchArguments: (s["launchArguments"] as? [String]) ?? [], settle: min(30, max(0, (s["settle"] as? Double) ?? 1.5)))
        }
    }

    private func proofLooks(_ a: ToolArgs) throws -> [ProofLook] {
        let appearances = try a.stringArray("appearances").map { raw in
            guard let v = Appearance(rawValue: raw.lowercased()) else { throw ToolError("appearances takes light and dark, not '\(raw)'.") }
            return v
        }
        let sizes = try a.stringArray("text_sizes").map { raw in
            guard let v = ProofTextSize(rawValue: raw.lowercased()) else { throw ToolError("text_sizes takes default, large and largest, not '\(raw)'.") }
            return v
        }
        let looks: [Appearance?] = appearances.isEmpty ? [nil] : appearances
        return looks.flatMap { ap in (sizes.isEmpty ? [nil] : sizes.map(Optional.some)).map { ProofLook(appearance: ap, size: $0) } }
    }

    private func proofDevices(_ a: ToolArgs, _ session: SessionID?, apps: [JoinerAppDev.DevicePlatform: String],
                              failures: inout [String]) async throws -> [ProofDevice] {
        let wanted = try a.stringArray("devices").filter { !$0.isEmpty }
        let sims = apps[.ios] != nil || !wanted.isEmpty ? ((try? await plainSim.list().devices) ?? []).filter(\.isAvailable) : []
        let up = apps[.android] != nil || !wanted.isEmpty ? ((try? await adb.devices()) ?? []).filter { $0.isEmulator && $0.state == "device" } : []
        var out: [ProofDevice] = []
        if wanted.isEmpty {
            var mine: [ProofDevice] = [], free: [ProofDevice] = []
            func sort(_ d: ProofDevice, holder: SessionID?) { if holder == nil { free.append(d) } else if holder == session { mine.append(d) } }
            for s in sims where s.isBooted && apps[.ios] != nil {
                sort(ProofDevice(platform: .ios, id: s.udid, name: s.name, start: .running), holder: await admission.lease(forDevice: s.udid)?.holderSessionID)
            }
            for e in up where apps[.android] != nil {
                let holder = ApkSim.isApkSim(e.serial) ? await apkSims.owner(e.serial) : await admission.lease(forDevice: e.serial)?.holderSessionID
                sort(ProofDevice(platform: .android, id: e.serial, name: await deviceName(e.serial), start: .running), holder: holder)
            }
            for p in [JoinerAppDev.DevicePlatform.ios, .android] {
                let own = mine.filter { $0.platform == p }
                out += own.isEmpty ? Array(free.filter { $0.platform == p }.prefix(1)) : own
            }
        } else {
            let avds = Set((try? await emulator(session).avds()) ?? [])
            for w in wanted {
                if w.hasPrefix("golden:") {
                    out.append(ProofDevice(platform: .ios, id: String(w.dropFirst(7)), name: String(w.dropFirst(7)), start: .golden(String(w.dropFirst(7)))))
                } else if let s = sims.first(where: { $0.udid == w }) ?? sims.first(where: { $0.name == w && $0.isBooted }) ?? sims.first(where: { $0.name == w }) {
                    out.append(ProofDevice(platform: .ios, id: s.udid, name: s.name, start: s.isBooted ? .running : .simulator))
                } else if let e = up.first(where: { $0.serial == w }) {
                    out.append(ProofDevice(platform: .android, id: e.serial, name: await deviceName(e.serial), start: .running))
                } else {
                    let avd = w.hasPrefix("avd:") ? String(w.dropFirst(4)) : w
                    guard avds.contains(avd) else { failures.append("\(w): no simulator, emulator or AVD with that name (sim_list, emu_list)."); continue }
                    if let serial = await emulatorSerial(avd: avd) { out.append(ProofDevice(platform: .android, id: serial, name: avd, start: .running)) }
                    else { out.append(ProofDevice(platform: .android, id: avd, name: avd, start: .avd(avd))) }
                }
            }
        }
        var usable: [ProofDevice] = []
        for d in out {
            guard apps[d.platform] != nil else { failures.append("\(d.name): pass \(d.platform == .ios ? "ios_app" : "android_app") to capture it."); continue }
            guard case .golden = d.start else {
                do { try await checkHolder(d.id, a) } catch let e as ToolError { failures.append("\(d.name): \(e.message)"); continue }
                usable.append(d); continue
            }
            usable.append(d)
        }
        return usable
    }

    private func deviceName(_ serial: String) async -> String {
        if ApkSim.isApkSim(serial) { return "Android (apksim)" }
        return await emulatorLeaseID(serial).map { String($0.dropFirst(4)) } ?? serial
    }

    // MARK: Capture

    /// Runs `body` to the end even when the call was cancelled, for putting devices back.
    private func always(_ body: @escaping @Sendable () async -> Void) async { await Task { await body() }.value }

    private func captureProof(title: String, screens: [StoreScreen], looks: [ProofLook], devices: [ProofDevice],
                              apps: [JoinerAppDev.DevicePlatform: String], root: String, maestro: Bool, session: SessionID?,
                              failures given: [String], notes: [String]) async throws -> ToolOutput {
        var failures = given, notes = notes
        let parent = NSTemporaryDirectory() + "joiner-proof"
        TraceStore.cleanup(directory: parent)
        let dir = parent + "/" + UUID().uuidString.prefix(8).lowercased()
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var columns: [String] = []
        var cells = screens.map { _ in [ContactSheet.Cell]() }
        var pictures: [(path: String, caption: String)] = []

        for device in devices {
            try Task.checkCancellation()
            guard let app = apps[device.platform] else { continue }
            let running: (id: String, stop: (@Sendable () async -> Void)?)
            do { running = try await startForProof(device, session: session, root: root) }
            catch is CancellationError { throw CancellationError() }
            catch {
                failures.append("\(device.name): \(Self.shortReason(error))")
                for l in looks {
                    columns.append(device.name + (l.label.isEmpty ? "" : "\n" + l.label))
                    for r in screens.indices { cells[r].append(.failed("The device didn't start.")) }
                }
                continue
            }
            let id = running.id
            let restore = await proofRestore(device.platform, id, looks: looks)
            do {
                if device.platform == .ios { try? await plainSim.overrideStatusBar(id, StoreCapturePlan.statusBar) }
                for l in looks {
                    let column = device.name + (l.label.isEmpty ? "" : ", " + l.label)
                    columns.append(device.name + (l.label.isEmpty ? "" : "\n" + l.label))
                    var lookProblem: String?
                    do { try await applyLook(l, device.platform, id) } catch is CancellationError { throw CancellationError() }
                    catch { lookProblem = "Couldn't set \(l.label): \(Self.shortReason(error))" }
                    var seen: [Data: String] = [:]
                    for (r, s) in screens.enumerated() {
                        try Task.checkCancellation()
                        if let lookProblem { cells[r].append(.failed(lookProblem)); failures.append("\(s.name) on \(column): \(lookProblem)"); continue }
                        do {
                            guard let png = try await proofShot(s, device.platform, id, app: app, apps: apps, root: root, maestro: maestro) else {
                                cells[r].append(.none); continue
                            }
                            if let twin = seen[png] { notes.append("\(s.name) and \(twin) look exactly the same on \(column).") } else { seen[png] = s.name }
                            // Plain numbers: a screen called "password reset" in a file name would keep the picture out of the page.
                            let path = dir + String(format: "/shot-%02d.png", pictures.count + 1)
                            try png.write(to: URL(fileURLWithPath: path))
                            pictures.append((path, "\(s.name), \(column)"))
                            cells[r].append(.picture(png))
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            let why = Self.shortReason(error)
                            cells[r].append(.failed(why)); failures.append("\(s.name) on \(column): \(why)")
                        }
                    }
                }
            } catch {
                await always { await restore(); await running.stop?() }
                throw error
            }
            await always { await restore(); await running.stop?() }
        }

        var lines = ["\(title): \(pictures.count) of \(cells.joined().filter { $0 != .none }.count) screenshots on \(devices.count) device\(devices.count == 1 ? "" : "s")."]
        var blocks: [ToolOutput.Block] = []
        if !pictures.isEmpty, let sheet = ContactSheet(title: title, rows: screens.map(\.name), columns: columns, cells: cells).render() {
            let path = dir + "/sheet.png"
            try sheet.write(to: URL(fileURLWithPath: path))
            let small = ImageTools.downscalePNG(sheet, maxLongSide: 1568, jpegQuality: 0.8)
            blocks.append(.image(small?.data ?? sheet, mimeType: small == nil ? "image/png" : "image/jpeg"))
            lines.append("Full size: \(path) and shot-NN.png beside it.")
            if let session, let saved = await ProofPages.save(session, title: title, summary: failures.isEmpty ? nil : "\(failures.count) failed.",
                                                             pictures: [(path, "All screens")] + pictures) {
                lines.append(saved.ok ? saved.text : "Not saved to the Showcase: \(saved.text)")
            }
        }
        if !failures.isEmpty { lines.append("Failed:"); lines += failures.prefix(20).map { "- " + $0 } }
        lines += notes.prefix(8)
        blocks.append(.text(lines.joined(separator: "\n")))
        return ToolOutput(ok: failures.isEmpty, blocks: blocks)
    }

    static func shortReason(_ e: any Error) -> String {
        let t = (e as? ToolError)?.message ?? (e as? AppDevError)?.description ?? "\(e)"
        return String(t.replacingOccurrences(of: "\n", with: " ").prefix(300))
    }

    /// Boots what isn't running, never past what admission grants. `stop` undoes it.
    private func startForProof(_ d: ProofDevice, session: SessionID?, root: String) async throws -> (id: String, stop: (@Sendable () async -> Void)?) {
        func bootSim(_ udid: String) async throws {
            do { _ = try await bootSimulator(udid, name: nil, session: session, purpose: .agent, root: root) }
            catch AppDevError.leaseDenied(let id) { throw ToolError(await leaseDeniedMessage(id: id)) }
            await state.noteBooted(sim: udid, session: session)
        }
        let shutDown: @Sendable (String) async -> Void = { udid in
            try? await Simctl(runner: self.runner, gate: self.deviceGate(session)).shutdown(udid)
            await self.state.noteShutdown(sim: udid)
        }
        switch d.start {
        case .running: return (d.id, nil)
        case .simulator:
            try await bootSim(d.id)
            let udid = d.id
            return (udid, { await shutDown(udid) })
        case .golden(let name):
            guard let g = try await plainSim.list().devices.first(where: { $0.name == GoldenDevice.goldenName(name) && $0.isAvailable }) else {
                throw ToolError("No golden simulator \"\(name)\" (sim_golden list).")
            }
            let clone = try await plainSim.clone(g.udid, name: GoldenDevice.runName(name, tag: String(UUID().uuidString.prefix(4)).lowercased()))
            do { try await bootSim(clone) } catch {
                await always { try? await self.plainSim.delete(clone) }
                throw error
            }
            return (clone, { await shutDown(clone); try? await self.plainSim.delete(clone) })
        case .avd(let avd):
            let em = await emulator(session)
            do {
                let r = try await em.start(avd: avd, options: AVDStart(noSnapshotSave: true, headless: true, memoryMB: 2048, cores: 2))
                await admission.noteDeviceSerial(r.serial, for: "avd:" + avd)
                return (r.serial, { try? await em.kill(avd: avd) })
            } catch AppDevError.leaseDenied { throw ToolError(await leaseDeniedMessage(id: "avd:" + avd)) }
        }
    }

    private func applyLook(_ l: ProofLook, _ p: JoinerAppDev.DevicePlatform, _ id: String) async throws {
        switch p {
        case .ios:
            if let v = l.appearance { try await plainSim.setAppearance(id, v) }
            if let v = l.size { try await plainSim.setContentSize(id, v.ios) }
        case .android:
            if let v = l.appearance { try await adb.setDarkMode(id, v == .dark) }
            if let v = l.size { try requireAVD(id, "Text size"); try await adb.setFontScale(id, v.android) }
        }
    }

    /// Reads the settings the looks will change, and returns what puts them back.
    private func proofRestore(_ p: JoinerAppDev.DevicePlatform, _ id: String, looks: [ProofLook]) async -> @Sendable () async -> Void {
        let sim = plainSim, adb = self.adb
        let look = looks.contains { $0.appearance != nil }, size = looks.contains { $0.size != nil }
        switch p {
        case .ios:
            let wasLook = look ? (try? await sim.appearance(id)).flatMap(Appearance.init(rawValue:)) : nil
            let wasSize = size ? (try? await sim.contentSize(id)).flatMap(ContentSize.init(rawValue:)) : nil
            return {
                try? await sim.clearStatusBar(id)
                if let wasLook { try? await sim.setAppearance(id, wasLook) }
                if let wasSize { try? await sim.setContentSize(id, wasSize) }
            }
        case .android:
            let wasDark = look && !ApkSim.isApkSim(id) ? try? await adb.isDarkMode(id) : nil
            let wasScale = size && !ApkSim.isApkSim(id) ? try? await adb.fontScale(id) : nil
            return {
                if let wasDark { try? await adb.setDarkMode(id, wasDark) }
                if let wasScale { try? await adb.setFontScale(id, Double(wasScale) ?? 1) }
            }
        }
    }

    /// One screenshot; nil when the screen's flow is for the other platform's app.
    private func proofShot(_ s: StoreScreen, _ p: JoinerAppDev.DevicePlatform, _ id: String, app: String,
                           apps: [JoinerAppDev.DevicePlatform: String], root: String, maestro: Bool) async throws -> Data? {
        if let flow = s.flow {
            let path = flow.hasPrefix("/") ? flow : root + "/" + flow
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { throw ToolError("No flow file at \(flow).") }
            if let forApp = MaestroFlows.summarize(text: text, path: path, relativePath: flow).appID, forApp != app {
                if apps.values.contains(forApp) { return nil }
                throw ToolError("The flow \(flow) is for \(forApp), not \(app).")
            }
            guard maestro else { throw ToolError("Its flow needs Maestro, which isn't installed.") }
            if ApkSim.isApkSim(id) { throw ToolError("Flows need an emulator; Maestro can't drive apksim.") }
        }
        switch p {
        case .ios:
            _ = try? await plainSim.terminate(id, bundleID: app)
            _ = try await plainSim.launch(id, bundleID: app, args: s.launchArguments)
        case .android:
            try? await adb.forceStop(id, package: app)
            try await adb.launch(id, package: app)
        }
        if let flow = s.flow {
            try await runCaptureFlow(flow, p, device: id, project: root)
        } else if let link = s.deepLink {
            switch p {
            case .ios:
                try await plainSim.openURL(id, url: link)
                if !Self.isWebURL(link) { _ = await acceptOpenPrompt(id) }
            case .android: try await adb.openDeepLink(id, url: link)
            }
        }
        try await Task.sleep(for: .seconds(max(0, s.settle)))
        // A crashed app leaves the home screen, which would pass for a picture of the app.
        if s.flow == nil, await appHasQuit(p, id, app: app) { throw ToolError("The app isn't running after launch; see crash_list.") }
        return p == .ios ? try await plainSim.litScreenshot(id) : try await adb.screenshot(id)
    }

    /// True only when the device says so; a check that fails proves nothing.
    private func appHasQuit(_ p: JoinerAppDev.DevicePlatform, _ id: String, app: String) async -> Bool {
        switch p {
        case .ios:
            guard let r = try? await runner.run(CommandSpec("xcrun", ["simctl", "spawn", id, "launchctl", "list"], timeout: 20)),
                  r.exitCode == 0, r.out.contains("\t") else { return false }
            return Perf.simAppPID(launchctlList: r.out, bundleID: app) == nil
        case .android:
            guard !ApkSim.isApkSim(id),
                  let r = try? await runner.run(CommandSpec("adb", ["-s", id, "shell", "pidof", "-s", app], timeout: 10)) else { return false }
            return r.exitCode == 1 && r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && r.err.isEmpty
        }
    }
}
