import Foundation
import JoinerAppDev
import JoinerBrowser
import JoinerDaemonKit
import JoinerProtocol
import JoinerSystem
import Synchronization

public enum ToolRouterFactory {
    /// Router for every non-browser tool. `browser_*` and `listing_preview` are app tools.
    /// `projectRoot` maps a session to its working directory, the default for tools that take a project.
    /// `devicesStateURL` is where device leases are saved, so a restarted daemon still knows which agent
    /// booted which simulator or emulator (see `JoinerToolRouter.restoreDevices(from:)`).
    public static func make(admission: AdmissionController, monitor: ResourceMonitor, devicesStateURL: URL? = nil,
                            projectRoot: @escaping @Sendable (SessionID?) -> String? = { _ in nil }) -> any ToolRouter {
        let runner = ProcessRunner()
        // simslim, when installed: slim simulators and the memory-aware device cap. Without it, stock and two.
        let simslim = SimSlim.locate().map { SimSlim(runner: runner, executable: $0) }
        let router = JoinerToolRouter(admission: admission, runner: runner, credentials: KeychainASCCredentialStore(),
                                      http: URLSessionHTTPClient(), projectRoot: projectRoot, simslim: simslim)
        Task { await router.startSimSlim() }
        if let devicesStateURL {
            Task { await router.restoreDevices(from: devicesStateURL) }
            // Build Macs: `build-hosts.json` sits next to devices.json in the support folder.
            let support = devicesStateURL.deletingLastPathComponent()
            BuildHosts.install(BuildHostService(supportRoot: support, transport: SSHTransport(supportRoot: support)))
        }
        return router
    }
}

/// The session the tool call running in this task speaks for. Device defaults and holder checks read it,
/// so helpers deep in a tool don't need it passed down. Nil for the Mac app and tests.
enum ToolCaller {
    @TaskLocal static var session: SessionID?
    /// The tool being called, for the owner's take over (`checkTakeover`).
    @TaskLocal static var tool = ""
    /// Collects lines to add to the call's result (what the owner changed while they had the device).
    @TaskLocal static var notes: CallNotes?
}

/// Lines a helper wants on the end of the running call's result.
final class CallNotes: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ s: String) { lines.withLock { $0.append(s) } }
    var all: [String] { lines.withLock { $0 } }
}

/// Mutable per-session bookkeeping: heavy-job tickets, recordings and emulator controllers.
actor ToolState {
    struct SimRecording {
        var recording: VideoRecording
        var sessionID: SessionID?
        var startedAt: Date
    }

    private var tickets: [String: (ticket: HeavyJobTicket, sessionID: SessionID?)] = [:]
    private var simRecordings: [String: SimRecording] = [:]
    private var emulators: [String: AndroidEmulator] = [:]
    private var uiSnapshots: [String: UISnapshot] = [:]
    private var bootedSims: [String: SessionID?] = [:]
    private var emuRecordings: [String: (recording: Adb.ScreenRecording, local: String, sessionID: SessionID?, startedAt: Date)] = [:]
    /// Recordings made on a slim simulator (app_preview_make warns about them).
    private var slimRecordings: Set<String> = []
    func noteSlimRecording(_ path: String) { slimRecordings.insert(path) }
    func isSlimRecording(_ path: String) -> Bool { slimRecordings.contains(path) }

    func put(emuRecording r: Adb.ScreenRecording, local: String, session: SessionID?) {
        emuRecordings[r.serial] = (r, local, session, .now)
    }
    func takeEmuRecording(serial: String) -> (recording: Adb.ScreenRecording, local: String, startedAt: Date)? {
        emuRecordings.removeValue(forKey: serial).map { ($0.recording, $0.local, $0.startedAt) }
    }
    func hasEmuRecording(serial: String) -> Bool { emuRecordings[serial] != nil }
    func takeEmuRecordings(serial: String) -> [(recording: Adb.ScreenRecording, local: String)] {
        guard let r = emuRecordings.removeValue(forKey: serial) else { return [] }
        return [(r.recording, r.local)]
    }
    func takeEmuRecordings(session: SessionID?) -> [(recording: Adb.ScreenRecording, local: String)] {
        let keys = emuRecordings.filter { $0.value.sessionID == session }.map(\.key)
        return keys.compactMap { emuRecordings.removeValue(forKey: $0) }.map { ($0.recording, $0.local) }
    }

    // v2 app dev: latest UI snapshot per device (for ref lookup) and simulators a session booted.
    func put(snapshot: UISnapshot) { uiSnapshots[snapshot.device] = snapshot }
    func snapshot(device: String) -> UISnapshot? { uiSnapshots[device] }
    /// Stores a screen read behind the agent's back (after a tap, by ui_wait_for), keeping the refs it has.
    @discardableResult
    func adopt(snapshot s: UISnapshot) -> UISnapshot {
        let out = uiSnapshots[s.device].map(s.carryingRefs) ?? s
        uiSnapshots[s.device] = out
        return out
    }
    /// The screen each agent was last told about, per device: what a diff compares with.
    private var lastSeen: [String: (session: SessionID?, snapshot: UISnapshot)] = [:]
    func noteSeen(_ s: UISnapshot, by session: SessionID?) { lastSeen[s.device] = (session, s) }
    func seen(device: String, by session: SessionID?) -> UISnapshot? {
        lastSeen[device].flatMap { $0.session == session ? $0.snapshot : nil }
    }

    // Take over (`device_hold`) and flow recordings, see UIActionTools.swift.
    var holds: [String: DeviceHold] = [:]
    var handbacks: [String: (note: String, told: Set<SessionID>)] = [:]
    var flowRecordings: [String: (session: SessionID?, recorder: FlowRecorder)] = [:]
    func edit<T: Sendable>(_ f: @Sendable (isolated ToolState) -> T) -> T { f(self) }
    func noteBooted(sim udid: String, session: SessionID?) { bootedSims[udid] = .some(session) }
    func bootedSims(session: SessionID?) -> [String] { bootedSims.filter { $0.value == session }.map(\.key) }
    func noteShutdown(sim udid: String) { bootedSims.removeValue(forKey: udid); forgetScreen(udid) }
    func forgetScreen(_ device: String) { uiSnapshots[device] = nil; lastSeen[device] = nil; flowRecordings[device] = nil }
    func takeBootedSims(session: SessionID?) -> [String] {
        let ids = bootedSims.filter { $0.value == session }.map(\.key)
        for i in ids { bootedSims.removeValue(forKey: i) }
        return ids
    }
    private var idleTask: Task<Void, Never>?
    private var idleSleep: (until: ContinuousClock.Instant, task: Task<Void, Never>)?
    /// Counts arms, so the sweep notices one that came while it was deciding to sleep or end.
    private(set) var idleArms = 0
    /// Starts the idle sweep unless one is already running. The sweep ends itself when nothing is left to
    /// watch. One sleeping past `within` (what a device used just now gets; a viewer or an adopted device
    /// can put the next deadline hours away) is woken to look again.
    func armIdle(within: Duration, _ make: @escaping @Sendable () -> Task<Void, Never>) {
        idleArms += 1
        if idleTask == nil { idleTask = make(); return }
        if let s = idleSleep, s.until > .now + within + .seconds(2) { s.task.cancel() }
    }
    /// Sleeps until the next deadline or a wake. Returns at once when the sweep was armed since `arms`.
    func idleSleep(for wait: Duration, since arms: Int) async {
        guard arms == idleArms else { return }
        let task = Task<Void, Never> { try? await Task.sleep(for: wait) }
        idleSleep = (.now + wait, task)
        await task.value
        idleSleep = nil
    }
    /// Ends the sweep; false when it was armed since `arms` and has to look again.
    func endIdleSweep(since arms: Int) -> Bool {
        guard arms == idleArms else { return false }
        idleTask = nil
        return true
    }

    /// Sessions that were pointed at emu_run_apk, or used it: emu_boot asks each one only once.
    private var apkSimAdvised: Set<SessionID> = []
    func adviseApkSimOnce(_ session: SessionID) -> Bool { apkSimAdvised.insert(session).inserted }
    func forgetApkSimAdvice(_ session: SessionID) { apkSimAdvised.remove(session) }
    func allBootedSims() -> [String] { Array(bootedSims.keys) }
    func takeEmulator(session: SessionID?) -> AndroidEmulator? { emulators.removeValue(forKey: session ?? "") }

    func store(ticket: HeavyJobTicket, sessionID: SessionID?) { tickets[ticket.id.uuidString] = (ticket, sessionID) }
    /// Takes the ticket when `session` may end it: its own, or any when the Mac app (nil) asks.
    /// `.denied` names the session that holds it.
    enum TicketTake { case taken(HeavyJobTicket), denied(holder: SessionID), missing }
    func takeTicket(_ jobID: String, by session: SessionID?) -> TicketTake {
        guard let t = tickets[jobID] else { return .missing }
        if let session, let holder = t.sessionID, holder != session { return .denied(holder: holder) }
        tickets[jobID] = nil
        return .taken(t.ticket)
    }
    func takeTickets(session: SessionID?) -> [HeavyJobTicket] {
        let ids = tickets.filter { $0.value.sessionID == session }.map(\.key)
        return ids.compactMap { tickets.removeValue(forKey: $0)?.ticket }
    }

    func put(recording: SimRecording, udid: String) { simRecordings[udid] = recording }
    func recording(udid: String) -> SimRecording? { simRecordings[udid] }
    func takeRecording(udid: String) -> SimRecording? { simRecordings.removeValue(forKey: udid) }
    func takeRecordings(session: SessionID?) -> [SimRecording] {
        let keys = simRecordings.filter { $0.value.sessionID == session }.map(\.key)
        return keys.compactMap { simRecordings.removeValue(forKey: $0) }
    }

    func emulator(session: SessionID?, make: @Sendable () -> AndroidEmulator) -> AndroidEmulator {
        let key = session ?? ""
        if let e = emulators[key] { return e }
        let e = make()
        emulators[key] = e
        return e
    }
    func allEmulators() -> [AndroidEmulator] { Array(emulators.values) }
}

public final class JoinerToolRouter: ToolRouter {
    let admission: AdmissionController
    let runner: any CommandRunner
    let credentials: any ASCCredentialStore
    let playCredentials: any PlayCredentialStore
    let http: any HTTPClient
    let deviceWaitTimeout: Duration
    let heavyWaitTimeout: Duration
    /// Longest one wait_for_resources / heavy_job_begin call blocks before it returns "queued". 90 s: Claude
    /// Code moves an MCP call to the background after 120 s, and a backgrounded wait led agents to call again
    /// or poll. A place still queued is kept, and the session gets a message when the slot is granted
    /// (`slotNotice`), so no harness needs to call twice. Codex (tool_timeout_sec 3700 s) could wait longer,
    /// but gets the same short wait: a blocked call can do no other work, the message route reaches every
    /// harness, and one rule is easier for agents to follow. `joiner heavy` waits in one call (`block`).
    let waitSlice: Duration
    let sdkPath: String?
    let projectRoot: @Sendable (SessionID?) -> String?
    let state = ToolState()
    /// Real phones agents hold, and the mobilecli that drives them (`PhoneTools.swift`).
    let phones = PhoneClaims()
    /// simslim (slim simulators). Its `cli` is nil when simslim isn't installed or the router is a test's.
    let simslim: SimSlimService
    /// Minutes with no tool use and no viewer before a device an agent booted is shut down.
    let idleShutdownAfter: Duration
    /// Whether emu_run_apk can work here (the Android CLI is installed).
    let apkSimAvailable: @Sendable () -> Bool
    /// Shared by every session's `AndroidEmulator`, so two boots never take the same port.
    let emulatorPorts = EmulatorPorts()
    /// Longest wait for another simslim change on the same simulator.
    let claimWait: Duration
    /// apksim apps agents started. The daemon has one; tests give each router its own.
    let apkSims: ApkSimRuns
    /// A message to an agent's session.
    let sendMessage: @Sendable (SessionID, String) -> Void

    public convenience init(admission: AdmissionController, monitor: ResourceMonitor) {
        self.init(admission: admission, runner: ProcessRunner(), credentials: KeychainASCCredentialStore(),
                  http: URLSessionHTTPClient())
    }

    init(admission: AdmissionController, runner: any CommandRunner, credentials: any ASCCredentialStore,
         http: any HTTPClient, playCredentials: any PlayCredentialStore = KeychainPlayCredentialStore(), deviceWaitTimeout: Duration = .seconds(120), heavyWaitTimeout: Duration = .seconds(3600), waitSlice: Duration = .seconds(90),
         sdkPath: String? = nil, idleShutdownAfter: Duration = .seconds(15 * 60),
         projectRoot: @escaping @Sendable (SessionID?) -> String? = { _ in nil },
         messages: @escaping @Sendable (SessionID, String) -> Void = { SessionMessages.send($0, $1) },
         simslim: SimSlim? = nil, apkSims: ApkSimRuns = .shared,
         apkSimAvailable: @escaping @Sendable () -> Bool = { ApkSim.isInstalled }, claimWait: Duration = .seconds(200)) {
        self.sendMessage = messages
        self.apkSims = apkSims; self.apkSimAvailable = apkSimAvailable; self.claimWait = claimWait
        self.idleShutdownAfter = idleShutdownAfter
        self.simslim = SimSlimService(cli: simslim)
        self.admission = admission; self.runner = runner; self.credentials = credentials; self.http = http; self.playCredentials = playCredentials
        self.deviceWaitTimeout = deviceWaitTimeout; self.heavyWaitTimeout = heavyWaitTimeout; self.waitSlice = waitSlice
        self.sdkPath = sdkPath; self.projectRoot = projectRoot
        // A build slot granted while the agent's call had already returned "queued" reaches it as a message.
        Task { [state] in
            await admission.setSlotNoticeHandler { notice in
                await JoinerToolRouter.slotNotice(notice, state: state, send: messages)
            }
        }
    }

    public func isAppTool(_ name: String) -> Bool { name == "listing_preview" || (name.hasPrefix("browser_") && !BrowserEngine.isAvailable) }

    /// After a daemon restart: reads the device leases saved at `url`, keeps the ones whose device is still
    /// booted, and puts them back under the idle sweep and session-end cleanup. Booted devices nobody
    /// holds are adopted by the admission controller and swept on its conservative clock.
    public func restoreDevices(from url: URL) async {
        for r in await admission.restoreDevices(from: url) where !r.hook && r.lease.platform.rawValue == "ios" {
            await state.noteBooted(sim: r.lease.id, session: r.lease.holderSessionID)
        }
        await armIdleSweep()
    }

    /// Tools only the Mac app calls (credentials, live-view bookkeeping). An agent's call names its session.
    static let appOnlyTools: Set<String> = ["store_credentials", "device_viewing", "device_hold", "cu_stop_all", "cu_status"]

    /// Call when a session ends: frees its manual heavy-job tickets and stops its screen recordings.
    public func sessionEnded(_ sessionID: SessionID) async {
        // Devices a hook leased for a shell boot become adopted (swept on the conservative clock).
        await admission.sessionEnded(sessionID)
        await phones.sessionEnded(sessionID)
        await BuildHosts.sims?.sessionEnded(sessionID)
        for t in await state.takeTickets(session: sessionID) { await admission.release(t) }
        for r in await state.takeRecordings(session: sessionID) { _ = try? await Simctl(runner: runner, gate: OpenGate()).stopRecording(r.recording) }
        for r in await state.takeEmuRecordings(session: sessionID) { try? await adb.stopRecording(r.recording, pullTo: r.local) }
        // Devices the session booted and never shut down: shut them down so idle simulators and emulators do not pile up.
        let sim = Simctl(runner: runner, gate: deviceGate(sessionID))
        for udid in await state.takeBootedSims(session: sessionID) { try? await sim.shutdown(udid) }
        if let em = await state.takeEmulator(session: sessionID) {
            for r in await em.allRunning() { try? await em.kill(avd: r.avd) }
        }
        // Leases still held (restored after a daemon restart, so no controller above knows them).
        for lease in await admission.leases(heldBy: sessionID) where !lease.id.hasPrefix("wait-probe-") {
            await shutDownIdle(lease)
        }
        await shutDownApkSims(ownedBy: sessionID)
        await state.forgetApkSimAdvice(sessionID)
        await forgetActions(of: sessionID)
        await armIdleSweep()
        await BrowserEngine.shared.endSession(String(sessionID))
        await CUEngine.shared.sessionEnded(String(sessionID))
    }

    public func call(sessionID: SessionID?, name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String) {
        var out: ToolOutput
        let notes = CallNotes()
        var inUse: [String] = []
        do {
            let args = try ToolArgs(json: argumentsJSON)
            if sessionID != nil, Self.appOnlyTools.contains(name) {
                throw ToolError("\(name) can only be used from the JoinerCode app.")
            }
            // A device stays out of the idle sweep while any call that targets it is in flight
            // (xcode_test runs up to 45 minutes), and so do the devices the calling session holds.
            inUse = await beginDeviceUse(args, session: sessionID)
            out = try await ToolCaller.$session.withValue(sessionID) {
                try await ToolCaller.$tool.withValue(name) {
                    try await ToolCaller.$notes.withValue(notes) {
                        try await dispatch(name: name, args: args, session: sessionID)
                    }
                }
            }
        } catch is CancellationError {
            out = .fail("Cancelled.")
        } catch let e as ToolError {
            out = .fail(e.message)
        } catch let e as AppDevError {
            out = .fail(e.description)
        } catch {
            out = .fail("\(name) failed: \(error)")
        }
        for n in notes.all { out.blocks.append(.text(n)) }
        if !inUse.isEmpty {
            await admission.endDeviceUse(inUse)
            // The sweep skips in-use devices and may have ended for lack of a deadline: start it again.
            await armIdleSweep()
        }
        return (out.ok, out.contentJSON)
    }

    /// Marks the devices a call names, and those its session holds, as in use. Returns the keys to end.
    func beginDeviceUse(_ a: ToolArgs, session: SessionID?) async -> [String] {
        var refs = Self.deviceRefs(a)
        if session != nil { refs += await admission.leases(heldBy: session).map(\.id) }
        guard !refs.isEmpty else { return [] }
        return await admission.beginDeviceUse(refs)
    }

    /// Device references in a call's arguments: udids, serials, `device`, and the id in an xcodebuild destination.
    static func deviceRefs(_ a: ToolArgs) -> [String] {
        var refs = ["udid", "serial", "device", "source_udid"].compactMap { a.raw[$0] as? String }
            .filter { !$0.isEmpty && $0 != "all" }
        if let d = a.raw["destination"] as? String, let id = destinationID(d) { refs.append(id) }
        return refs
    }

    /// `platform=iOS Simulator,id=<udid>` gives the udid.
    static func destinationID(_ destination: String) -> String? {
        for part in destination.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == "id", !kv[1].isEmpty { return kv[1] }
        }
        return nil
    }

    func dispatch(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput {
        try Task.checkCancellation()
        if name.hasPrefix("sim_") || name.hasPrefix("emu_") || name.hasPrefix("ui_") || name.hasPrefix("app_") || name.hasPrefix("device_") {
            await admission.touchDevices(heldBy: session)
        }
        if isAppTool(name) { return .fail("\(name) runs inside the Mac app and cannot be handled by the daemon.") }
        // A udid written <host>/<udid> is a simulator on another Mac, see RemoteSimTools.swift.
        if let out = try await dispatchRemoteSim(name: name, args: a, session: session) { return out }
        switch name {
        case "system_status": return await systemStatus()
        case "wait_for_resources": return try await waitForResources(a, session)
        case "heavy_job_begin": return try await heavyJobBegin(a, session)
        case "heavy_job_end": return try await heavyJobEnd(a, session)

        case "sim_list": return try await simList(a)
        case "sim_boot": return try await simBoot(a, session)
        case "sim_shutdown": return try await simShutdown(a, session)
        case "sim_install": return try await simInstall(a)
        case "sim_launch": return try await simLaunch(a)
        case "sim_terminate": return try await simTerminate(a)
        case "sim_open_url": return try await simOpenURL(a)
        case "sim_screenshot": return try await simScreenshot(a)
        case "sim_record_start": return try await simRecordStart(a, session)
        case "sim_record_stop": return try await simRecordStop(a)
        case "sim_type": return try await simType(a)
        case "sim_swipe": return try await simSwipe(a)
        case "sim_status_bar": return try await simStatusBar(a)
        case "sim_rotate": return try await simRotate(a)
        case "sim_fold": return try await simFold(a)
        case "sim_dynamic_type": return try await simDynamicType(a)
        case "sim_push": return try await simPush(a)
        case "sim_location": return try await simLocation(a)
        case "sim_privacy": return try await simPrivacy(a)
        case "sim_mode": return try await simMode(a, session)

        case "emu_list": return try await emuList()
        case "emu_boot": return try await emuBoot(a, session)
        case "emu_run_apk": return try await emuRunApk(a, session)
        case "emu_shutdown": return try await emuShutdown(a, session)
        case "emu_install": return try await emuInstall(a)
        case "emu_launch": return try await emuLaunch(a)
        case "emu_screenshot": return try await emuScreenshot(a)
        case "emu_type": return try await emuType(a)
        case "emu_swipe": return try await emuSwipe(a)
        case "emu_key": return try await emuKey(a)
        case "emu_open_url": return try await emuOpenURL(a)

        case "xcode_schemes": return try await xcodeSchemes(a, session)
        case "xcode_build": return try await xcodeBuildTool(a, session, test: false)
        case "xcode_test": return try await xcodeBuildTool(a, session, test: true)

        case "asc_apps": return try await ascApps()
        case "asc_builds": return try await ascBuilds(a)
        case "asc_testflight_add": return try await ascTestflightAdd(a)
        case "asc_listing_get": return try await ascListingGet(a)
        case "asc_listing_update": return try await ascListingUpdate(a)
        case "asc_reviews": return try await ascReviews(a)
        case "listing_lint": return try await listingLint(a)
        case "screenshot_plan": return try screenshotPlan(a)
        case "device_viewing": return try await deviceViewing(a)   // sent by the Mac app, see IdleShutdown.swift
        case "device_hold": return try await deviceHold(a)         // the owner takes a device over, see UIActionTools.swift

        case "notify_user", "ask_user", "page_save", "page_list", "page_read":
            return .fail("\(name) is not available yet: only the daemon can answer it, and this call did not go through it.")
        default:
            // v2 groups live in their own files so parallel work never edits this switch.
            if let out = try await dispatchStore(name: name, args: a, session: session) { return out }
            if let out = try await dispatchAppDevExtra(name: name, args: a, session: session) { return out }
            if let out = try await dispatchBrowserExtra(name: name, args: a, session: session) { return out }
            if let out = try await dispatchComputerUse(name: name, args: a, session: session) { return out }
            if let out = try await dispatchBuildHosts(name: name, args: a, session: session) { return out }
            if let out = try await dispatchPhone(name: name, args: a, session: session) { return out }
            return .fail("Unknown tool: \(name)")
        }
    }

    func deviceGate(_ session: SessionID?) -> AdmissionDeviceGate {
        AdmissionDeviceGate(admission: admission, sessionID: session, timeout: deviceWaitTimeout)
    }

    /// Explains a denied lease with who holds the devices.
    func leaseDeniedMessage(id: String) async -> String {
        let policy = await admission.policy
        let held = await admission.leases
        let limit = await admission.deviceMemoryBudget.map { "devices that fit in memory, at most \(max($0.hardCap, policy.maxBootedDevices))" }
            ?? "\(policy.maxBootedDevices) devices"
        var s = "No device lease for \(id) became free within \(Self.seconds(deviceWaitTimeout)) s (limit \(limit), iOS and Android combined)."
        if !held.isEmpty {
            s += " Held: " + held.map { "\($0.name) [\($0.platform.rawValue)]" + ($0.holderSessionID.map { " by \($0)" } ?? "") }.joined(separator: ", ") + "."
        }
        return s + " Shut one down (sim_shutdown or emu_shutdown) or call wait_for_resources with kind device."
    }

    static func seconds(_ d: Duration) -> Int {
        let c = d.components
        return Int(c.seconds) + (c.attoseconds > 0 && c.seconds == 0 ? 1 : 0)
    }

    static func duration(seconds: Int) -> Duration { .seconds(max(0, seconds)) }

    func screenshotOutput(_ png: Data, fullSize: Bool, savePath: String?) throws -> ToolOutput {
        var notes: [String] = []
        if let savePath {
            try png.write(to: URL(fileURLWithPath: savePath))
            notes.append("Saved native PNG to \(savePath).")
        }
        var blocks: [ToolOutput.Block] = []
        var sent = png
        var mime = "image/png"
        // A JPEG at 1200 px long side: about a fifth of a 1600 px PNG, and plenty to judge layout and
        // color. Native PNG with fullSize (or savePath for a file to inspect pixels).
        if !fullSize, let s = ImageTools.downscalePNG(png, maxLongSide: 1200, jpegQuality: 0.8) {
            sent = s.data
            mime = "image/jpeg"
            notes.append("Downscaled \(s.from.w)x\(s.from.h) to \(s.to.w)x\(s.to.h) JPEG to save tokens; pass fullSize true for the native PNG.")
        } else if let size = ImageTools.pixelSize(png) {
            notes.append("Image is \(size.w)x\(size.h).")
        }
        blocks.append(.image(sent, mimeType: mime))
        blocks.append(.text(notes.joined(separator: " ")))
        return ToolOutput(ok: true, blocks: blocks)
    }
}
