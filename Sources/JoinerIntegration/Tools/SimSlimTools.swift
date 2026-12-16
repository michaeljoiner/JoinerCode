import Foundation
import JoinerAppDev
import JoinerProtocol
import JoinerSystem

// Slim and stock simulators (simslim). Simulators JoinerCode boots for agents run slim by default,
// keeping what the project needs on; App Store media runs stock. Without simslim, or when a simslim
// command fails, everything runs stock as before and the device cap stays at two.

/// What the router remembers about simslim: the catalog, each booted simulator's setup and memory,
/// and each project's derived needs. Every call runs the CLI off the caller's task, with a timeout.
actor SimSlimService {
    nonisolated let cli: SimSlim?
    private var cachedCatalog: SimSlimCatalog?
    private var catalogFailedAt: Date?
    struct Device { var setup: SimSetup?; var memory: SimSlimMeasurement?; var managedDisabled: Int?; var at: Date }
    private var devices: [String: Device] = [:]
    private var lastList: Date?
    private var needsCache: [String: (at: Date, needs: [SimNeed])] = [:]
    /// udid to the needs doctor last found working, and when.
    private var doctorOK: [String: (needs: [String], at: Date)] = [:]

    static let measureTTL: TimeInterval = 30
    static let needsTTL: TimeInterval = 300
    static let doctorTTL: TimeInterval = 120
    static let catalogRetry: TimeInterval = 600

    init(cli: SimSlim?) { self.cli = cli }

    var installed: Bool { cli != nil }

    /// The catalog, read once. Nil when simslim is missing or failed in the last ten minutes.
    func catalog() async -> SimSlimCatalog? {
        guard let cli else { return nil }
        if let c = cachedCatalog { return c }
        if let f = catalogFailedAt, Date().timeIntervalSince(f) < Self.catalogRetry { return nil }
        do {
            let c = try await cli.catalog()
            guard !c.categories.isEmpty else { throw AppDevError.parse("empty catalog") }
            cachedCatalog = c
            return c
        } catch {
            catalogFailedAt = .now
            return nil
        }
    }

    /// Booted simulators' setups and memory: one `list --booted` (it measures every booted one) plus a
    /// `status --dropped` for a slim one whose kept categories are unknown or changed. Cached briefly.
    func footprints(force: Bool = false) async -> [String: DeviceFootprint] {
        guard let cli, let catalog = await catalog() else { return [:] }
        if force || lastList.map({ Date().timeIntervalSince($0) >= Self.measureTTL }) ?? true {
            guard let list = try? await cli.list(bootedOnly: true) else { return current() }
            let now = Date()
            var next: [String: Device] = [:]
            for d in list where d.isBooted {
                var e = devices[d.udid] ?? Device(at: now)
                if e.managedDisabled != d.managedDisabled || e.setup == nil {
                    if (d.managedDisabled ?? 0) == 0 {
                        e.setup = SimSetup(mode: .stock, kept: catalog.categoryIDs)
                    } else if let s = try? await cli.status(d.udid) {
                        e.setup = catalog.setup(from: s)
                    } else {
                        e.setup = SimSetup(mode: .slim, kept: [])
                    }
                }
                e.managedDisabled = d.managedDisabled
                e.memory = d.memory ?? e.memory
                e.at = now
                next[d.udid] = e
            }
            devices = next
            lastList = now
        }
        return current()
    }

    private func current() -> [String: DeviceFootprint] {
        var out: [String: DeviceFootprint] = [:]
        for (id, d) in devices {
            guard let m = d.memory, m.bytes > 0 else { continue }
            out[id] = DeviceFootprint(bytes: UInt64(m.bytes), mode: d.setup?.mode.rawValue,
                                      kept: d.setup?.mode == .slim ? d.setup?.kept : nil, at: d.at)
        }
        return out
    }

    /// A booted simulator's setup, from the cache or a fresh status.
    func setup(_ udid: String) async -> SimSetup? {
        if let d = devices[udid], let s = d.setup, Date().timeIntervalSince(d.at) < Self.measureTTL { return s }
        guard let cli, let catalog = await catalog(), let s = try? await cli.status(udid) else { return nil }
        let setup = catalog.setup(from: s)
        var d = devices[udid] ?? Device(at: .now)
        d.setup = setup; d.managedDisabled = s.managedDisabled; d.at = .now
        devices[udid] = d
        return setup
    }

    /// A shut-down simulator's setup for its next boot (from the offline store; a hint).
    func offlineSetup(_ udid: String) async -> SimSetup? {
        guard let catalog = await catalog(), let labels = SimSlim.offlineDisabledLabels(udid: udid) else { return nil }
        return catalog.setup(disabledLabels: labels)
    }

    /// Forget what is known about a simulator whose setup just changed.
    func invalidate(_ udid: String) {
        devices[udid] = nil
        doctorOK[udid] = nil
        lastList = nil
    }

    /// The project's derived needs (cached five minutes) and its settings.
    func project(root: String?) -> (derived: [SimNeed], settings: SimProjectSettings) {
        guard let root, !root.isEmpty else { return ([], SimProjectSettings()) }
        let settings = SimProjectSettings.read(root: root)
        if let c = needsCache[root], Date().timeIntervalSince(c.at) < Self.needsTTL { return (c.needs, settings) }
        let derived = SimNeeds.derive(root: root)
        needsCache[root] = (.now, derived)
        return (derived, settings)
    }

    func forgetProject(root: String) { needsCache[root] = nil }

    func doctorPassed(_ udid: String, needs: [String]) -> Bool {
        guard let d = doctorOK[udid], Date().timeIntervalSince(d.at) < Self.doctorTTL else { return false }
        return Set(needs).isSubset(of: d.needs)
    }

    func noteDoctorPassed(_ udid: String, needs: [String]) { doctorOK[udid] = (needs, .now) }

    // MARK: Boot watch state

    /// Boots and shutdowns seen from the device set and the admission refresh.
    private var tracker = SimBootTracker()
    /// Simulators simslim is working on for JoinerCode right now: the boot watch leaves them alone.
    private var working: Set<String> = []
    /// udid to the project whose agent last used it.
    private var lastUsedBy: [String: String] = [:]
    /// Project roots agents work in, for matching simulator names.
    private var knownRoots: Set<String> = []
    private var nearbyRoots: (at: Date, roots: [String], from: Set<String>)?
    /// Simulators set to stock on purpose (App Store media, mode stock): the boot watch doesn't slim them.
    private var stockPins: [String: String] = [:]
    /// What the boot watch did lately, newest last, for sim_mode's report.
    private(set) var recent: [String] = []
    var watcher: SimDeviceSetWatcher?
    var checkAgain = false
    var bootedNow: [String: String] { tracker.booted }

    func observe(booted: [String: String], busy: Bool, slotSessions: [String]) -> SimBootTracker.Change {
        tracker.observe(booted: booted, busy: busy, slotSessions: slotSessions)
    }

    func idleBoots() -> [SimBootSighting] { tracker.idle() }
    func retry(_ s: SimBootSighting) { tracker.retry(s) }
    var hasWaitingBoots: Bool { !tracker.waiting.isEmpty }

    /// Claims a simulator for one simslim change; false while another is in progress.
    func begin(_ udid: String) -> Bool { working.insert(udid).inserted }
    func end(_ udid: String) { working.remove(udid) }

    func noteUse(_ udid: String, root: String?) {
        guard let root, !root.isEmpty else { return }
        lastUsedBy[udid] = root
        knownRoots.insert(root)
    }

    func noteRoot(_ root: String?) { if let root, !root.isEmpty { knownRoots.insert(root) } }
    func lastUser(_ udid: String) -> String? { lastUsedBy[udid] }

    func pinStock(_ udid: String, _ reason: String) { stockPins[udid] = reason }
    func unpinStock(_ udid: String) { stockPins[udid] = nil }
    func stockPin(_ udid: String) -> String? { stockPins[udid] }

    func log(_ line: String) {
        recent.append(Date.now.formatted(date: .omitted, time: .shortened) + " " + line)
        if recent.count > 8 { recent.removeFirst(recent.count - 8) }
    }

    /// The project a simulator named `name` belongs to: among the roots agents use and the folders next to
    /// them (listed again every ten minutes).
    func owner(named name: String) -> String? {
        guard SimDeviceOwners.stem(name) != nil else { return nil }
        let now = Date()
        if nearbyRoots.map({ now.timeIntervalSince($0.at) > 600 || $0.from != knownRoots }) ?? true {
            nearbyRoots = (now, SimDeviceOwners.siblings(of: knownRoots), knownRoots)
        }
        return SimDeviceOwners.match(deviceName: name, roots: knownRoots.union(nearbyRoots?.roots ?? []), preferred: knownRoots)
    }

    /// Projects whose simulators these are: last used by the project's agent, or named after it.
    func devices(ownedBy root: String, among list: [SimDevice]) -> [SimDevice] {
        list.filter { lastUsedBy[$0.udid] == root || (lastUsedBy[$0.udid] == nil && owner(named: $0.name) == root) }
    }
}

/// A tool call's `mode` and `keep` arguments.
struct SimModeRequest: Sendable {
    var mode: SimModeChoice?
    var keep: [String]
    var explicit: Bool { mode != nil || !keep.isEmpty }
}

extension JoinerToolRouter {
    static let slimBlurb = "Slim simulators run without the services apps rarely need (simslim)."

    func simModeRequest(_ a: ToolArgs) throws -> SimModeRequest {
        var mode: SimModeChoice?
        if let raw = try a.optString("mode"), !raw.isEmpty {
            guard let m = SimModeChoice(rawValue: raw.lowercased()) else { throw ToolError("Argument 'mode' must be slim, stock or auto.") }
            mode = m == .auto ? nil : m
        }
        return SimModeRequest(mode: mode, keep: try a.stringArray("keep").map { $0.lowercased() })
    }

    /// The project folder for needs and settings: `project` (a folder, or the folder of an .xcodeproj or
    /// .xcworkspace), else the session's directory.
    func simProjectRoot(_ a: ToolArgs, _ session: SessionID?) -> String? {
        if let p = (try? a.optString("project")) ?? nil, !p.isEmpty {
            let path = (p as NSString).expandingTildeInPath
            if path.hasSuffix(".xcodeproj") || path.hasSuffix(".xcworkspace") { return (path as NSString).deletingLastPathComponent }
            return path
        }
        return projectRoot(session)
    }

    /// The project's needs: derived from its files, with the edits from its settings.
    func simNeeds(root: String?) async -> (needs: [String], setting: SimModeChoice) {
        let p = await simslim.project(root: root)
        return (p.settings.needs(derived: p.derived.map(\.id)), p.settings.mode)
    }

    /// The plan for one simulator, or nil when simslim can't be used (stock, as before).
    func simPlan(purpose: SimPurpose, request: SimModeRequest, root: String?) async -> SimPlan? {
        guard let catalog = await simslim.catalog() else { return nil }
        let p = await simNeeds(root: root)
        let unknown = request.keep.filter { catalog.categories(for: $0).isEmpty }
        var plan = SimModePolicy.plan(call: request.mode, keep: request.keep.filter { !unknown.contains($0) }, project: p.setting,
                                      needs: p.needs, purpose: purpose, catalog: catalog)
        if !unknown.isEmpty { plan.reason += "; ignored unknown keep ids " + unknown.joined(separator: ", ") }
        return plan
    }

    /// Takes the device lease, sets the simulator up for `purpose` and boots it (or confirms it is booted).
    /// Throws `AppDevError.leaseDenied` when no lease frees up. Returns one line about the mode, if any.
    func bootSimulator(_ udid: String, name: String?, session: SessionID?, purpose: SimPurpose,
                       request: SimModeRequest = SimModeRequest(mode: nil, keep: []), root: String?) async throws -> String? {
        let device = try? await plainSim.list().devices.first { $0.udid == udid }
        let booted = device?.isBooted ?? false
        let plan = await simPlan(purpose: purpose, request: request, root: root)
        let budget = await admission.deviceMemoryBudget
        if let plan, let budget, !booted {
            await admission.expectDeviceFootprint(id: udid, bytes: plan.mode == .slim ? budget.slimSimBytes : budget.stockSimBytes)
        }
        let gate = deviceGate(session)
        guard await gate.acquire(platform: .ios, id: udid, name: name ?? device?.name ?? udid) else {
            await admission.expectDeviceFootprint(id: udid, bytes: nil)
            throw AppDevError.leaseDenied(id: udid)
        }
        await simslim.noteUse(udid, root: root)
        // Held for the setup and the boot, so the boot watch doesn't act on this boot too.
        var claimed = false
        let note: String?
        do {
            note = try await claimingSimulator(udid) {
                claimed = true
                var note: String?
                if let plan {
                    note = await applySimPlan(plan, udid: udid, booted: booted, explicit: request.explicit || purpose == .storeMedia)
                }
                try await Simctl(runner: runner, gate: gate).boot(udid, name: name ?? device?.name)
                return note
            }
        } catch {
            // Never got as far as the boot, which gives the lease back itself.
            if !claimed && !booted { await gate.release(id: udid) }
            throw error
        }
        refreshFootprintsSoon()
        return note
    }

    /// Brings a simulator to `plan`. A shut-down one is booted by simslim itself (slim boots take about
    /// 6 s); a failure leaves it as it is and says so.
    func applySimPlan(_ plan: SimPlan, udid: String, booted: Bool, explicit: Bool) async -> String? {
        guard let cli = simslim.cli else { return nil }
        // Stock on purpose (App Store media, mode stock) stays stock whatever boots it next; a slim plan ends that.
        if plan.mode == .stock && explicit { await simslim.pinStock(udid, plan.reason) }
        if plan.mode == .slim { await simslim.unpinStock(udid) }
        let current = booted ? await simslim.setup(udid) : await simslim.offlineSetup(udid)
        let step = SimModePolicy.transition(to: plan, from: current, booted: booted, explicit: explicit)
        let keeps = plan.keep.isEmpty ? "" : " (keeps " + plan.keep.joined(separator: ", ") + ")"
        do {
            switch step {
            case .none:
                guard let current else { return nil }
                if booted && current.mode != plan.mode {
                    return "It is already booted \(current.mode.rawValue); left as it is. Use sim_mode to switch (it reboots)."
                }
                return current.mode == .slim ? "Slim simulator\(Self.keptText(current.kept))." : nil
            case .prepareSlim(let except):
                try await cli.on(udid, except: except)
                await simslim.invalidate(udid)
                return "Booted slim\(keeps): \(Self.slimBlurb) If the app needs push, StoreKit, iCloud, widgets or Siri, call sim_mode."
            case .prepareStock:
                try await cli.off(udid)
                await simslim.invalidate(udid)
                return "Booted stock (\(plan.reason))."
            case .enableLive(let cats):
                _ = try await cli.enable(udid, cats)
                await simslim.invalidate(udid)
                return "Turned on \(cats.joined(separator: ", ")) on this slim simulator, no reboot."
            case .slimLive(let except):
                try await cli.on(udid, except: except, noReboot: true)
                await simslim.invalidate(udid)
                return "Slimmed it in place\(keeps), no reboot."
            case .rebootStock:
                try await cli.off(udid)
                await simslim.invalidate(udid)
                return "Switched it to stock (\(plan.reason)); it rebooted."
            }
        } catch {
            return "simslim could not set it up (\(Self.short(error))); it runs as it is."
        }
    }

    static func keptText(_ kept: [String]) -> String { kept.isEmpty ? "" : ", keeps " + kept.joined(separator: ", ") }

    static func short(_ error: Error) -> String {
        let s = (error as? AppDevError)?.description ?? "\(error)"
        return String(s.prefix(160))
    }

    /// Before installing, launching or testing on a slim simulator: checks the project's needs with
    /// `simslim doctor` and turns on what is off, live. Returns one line for the agent, or nil.
    func ensureSimNeeds(_ udid: String, root: String?) async -> String? {
        guard let cli = simslim.cli, let catalog = await simslim.catalog() else { return nil }
        await simslim.noteUse(udid, root: root)
        let needs = (await simNeeds(root: root)).needs.filter { catalog.feature($0) != nil }
        guard !needs.isEmpty, !(await simslim.doctorPassed(udid, needs: needs)),
              let setup = await simslim.setup(udid), setup.mode == .slim else { return nil }
        guard let doc = try? await cli.doctor(udid, requires: needs) else { return nil }
        let broken = doc.broken.map(\.id)
        if broken.isEmpty { await simslim.noteDoctorPassed(udid, needs: needs); return nil }
        let cats = catalog.categories(for: broken)
        do {
            _ = try await cli.enable(udid, cats)
            await simslim.invalidate(udid)
            await simslim.noteDoctorPassed(udid, needs: needs)
            refreshFootprintsSoon()
            return "Slim simulator: turned on \(broken.joined(separator: ", ")) (\(cats.joined(separator: ", "))) for this app, no reboot."
        } catch {
            return "Slim simulator: \(broken.joined(separator: ", ")) is off and simslim could not turn it on (\(Self.short(error))). Call sim_mode with mode stock."
        }
    }

    /// Measures booted simulators now and once more after their services settle, and hands the numbers
    /// to the admission controller. Two one-shot measurements, no loop.
    func refreshFootprintsSoon() {
        guard simslim.cli != nil else { return }
        let service = simslim, admission = admission
        Task { [weak self] in
            // simslim failed at startup and works now: turn the memory-aware cap on.
            if await admission.deviceMemoryBudget == nil { await self?.startSimSlim() }
            await admission.noteDeviceFootprints(await service.footprints(force: true))
            try? await Task.sleep(for: .seconds(60))
            await admission.noteDeviceFootprints(await service.footprints(force: true))
        }
    }

    /// Wires simslim into the admission controller: the memory-aware cap when it works, the plain cap
    /// of two otherwise.
    func startSimSlim() async {
        guard simslim.cli != nil, await simslim.catalog() != nil else {
            await admission.setDeviceMemoryBudget(nil, simslimInstalled: simslim.cli != nil)
            return
        }
        let service = simslim
        await admission.setFootprintProvider { _ in await service.footprints() }
        await admission.setBootPreparer { [weak self] platform, id, session in
            await self?.prepareHookBoot(platform: platform, id: id, session: session)
        }
        await admission.setDeviceMemoryBudget(.standard, simslimInstalled: true)
        await admission.noteDeviceFootprints(await service.footprints(force: true))
        await startBootWatch()
    }

    /// A hook let a shell `simctl boot` or an Xcode device session through for `id`: if that simulator is
    /// shut down, write its slim (or stock) setup now so the boot that follows comes up that way.
    func prepareHookBoot(platform: JoinerProtocol.DevicePlatform, id: String, session: SessionID?) async -> String? {
        guard platform == .ios, let cli = simslim.cli,
              let list = try? await plainSim.list(),
              let d = list.devices.first(where: { $0.udid == id }) ?? list.devices.first(where: { $0.name == id && $0.isAvailable }),
              !d.isBooted else { return nil }
        let root = projectRoot(session)
        await simslim.noteUse(d.udid, root: root)
        let pinned = await simslim.stockPin(d.udid)
        var plan = pinned.map { SimPlan(mode: .stock, reason: $0) }
        if plan == nil { plan = await simPlan(purpose: .agent, request: SimModeRequest(mode: nil, keep: []), root: root) }
        guard let plan else { return nil }
        let current = await simslim.offlineSetup(d.udid)
        let changed: Bool? = await whileClaimed(d.udid) {
            do {
                switch SimModePolicy.transition(to: plan, from: current, booted: false, explicit: false) {
                case .prepareSlim(let except):
                    if current?.mode == .slim, Set(except).isSubset(of: current?.kept ?? []) { return false }
                    try await cli.on(d.udid, except: except, preserveBootState: true)
                case .prepareStock: try await cli.off(d.udid, preserveBootState: true)
                default: return false
                }
                return true
            } catch { return false }
        }
        guard changed == true else { return nil }
        await simslim.invalidate(d.udid)
        if let budget = await admission.deviceMemoryBudget {
            await admission.expectDeviceFootprint(id: id, bytes: plan.mode == .slim ? budget.slimSimBytes : budget.stockSimBytes)
        }
        refreshFootprintsSoon()
        return "\(d.name) will boot \(plan.mode.rawValue)."
    }

    // MARK: sim_mode

    /// Shows how simulators are set up and switches one; also reads and saves the project's setting.
    func simMode(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        if a.has("disk") { return try await simDisk(a, session) }
        let root = simProjectRoot(a, session)
        await simslim.noteRoot(root)
        var lines: [String] = []
        // Project setting and needs.
        if let raw = try a.optString("setting"), !raw.isEmpty {
            guard let m = SimModeChoice(rawValue: raw.lowercased()) else { throw ToolError("Argument 'setting' must be auto, slim or stock.") }
            guard let root else { throw ToolError("Pass project (the project folder) to change its setting.") }
            var s = SimProjectSettings.read(root: root)
            s.mode = m
            try s.write(root: root)
            lines.append("Project setting: \(Self.settingTitle(m)).")
            if m == .stock {
                let back = await applyProjectStock(root: root)
                if !back.isEmpty { lines.append("Set back to stock for their next boot: " + back.joined(separator: ", ") + ".") }
            }
        }
        if a.has("needs") {
            guard let root else { throw ToolError("Pass project (the project folder) to change its needs.") }
            let wanted = Set(try a.stringArray("needs").map { $0.lowercased() })
            let derived = (await simslim.project(root: root)).derived.map(\.id)
            var s = SimProjectSettings.read(root: root)
            for id in Set(derived).union(wanted).union(s.add).union(s.remove) { s.set(id, on: wanted.contains(id), derived: derived) }
            try s.write(root: root)
            lines.append("Project needs: " + (wanted.isEmpty ? "none" : wanted.sorted().joined(separator: ", ")) + ".")
        }
        // Switch one simulator.
        let request = try simModeRequest(a)
        if let udid = try a.optString("udid"), !udid.isEmpty, request.explicit || a.has("mode") {
            try await checkHolder(udid, a)
            guard simslim.cli != nil else { return .fail("simslim is not installed, so every simulator runs stock. \(SimSlim.installHint)") }
            guard let booted = try await plainSim.list().devices.first(where: { $0.udid == udid }) else { throw ToolError("No simulator \(udid) (sim_list).") }
            guard let plan = await simPlan(purpose: .agent, request: request, root: root) else { return .fail("simslim is not working right now; simulators run stock.") }
            if booted.isBooted {
                lines.append(await switchBooted(udid, to: plan) ?? "No change.")
            } else {
                lines.append(await prepareShutDown(udid, name: booted.name, plan: plan))
            }
        }
        let report = await simModeReport(root: root)
        if try a.bool("json", default: false) {
            var obj = report.object
            obj["messages"] = lines
            let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
            return .text(String(decoding: data, as: UTF8.self))
        }
        return .structured((lines + [report.text]).joined(separator: "\n"), report.object)
    }

    /// The Mac's switch and an agent's explicit request: a full switch reboots; adding categories doesn't.
    func switchBooted(_ udid: String, to plan: SimPlan) async -> String? {
        guard simslim.cli != nil else { return nil }
        if plan.mode == .stock { await simslim.pinStock(udid, plan.reason) } else { await simslim.unpinStock(udid) }
        return (try? await claimingSimulator(udid) { await switchBootedClaimed(udid, to: plan) }) ?? nil
    }

    private func switchBootedClaimed(_ udid: String, to plan: SimPlan) async -> String? {
        guard let cli = simslim.cli else { return nil }
        let current = await simslim.setup(udid)
        do {
            switch (current?.mode, plan.mode) {
            case (.slim?, .slim):
                let missing = plan.keep.filter { !(current?.kept ?? []).contains($0) }
                guard !missing.isEmpty else { return "Already slim\(Self.keptText(current?.kept ?? []))." }
                _ = try await cli.enable(udid, missing)
                await simslim.invalidate(udid)
                refreshFootprintsSoon()
                return "Turned on \(missing.joined(separator: ", ")), no reboot."
            case (_, .slim):
                try await cli.on(udid, except: plan.keep)
                await simslim.invalidate(udid)
                refreshFootprintsSoon()
                return "Switched to slim\(Self.keptText(plan.keep)); it rebooted."
            case (.stock?, .stock): return "Already stock."
            case (_, .stock):
                try await cli.off(udid)
                await simslim.invalidate(udid)
                refreshFootprintsSoon()
                return "Switched to stock; it rebooted."
            }
        } catch {
            return "simslim failed: \(Self.short(error))"
        }
    }

    /// sim_mode on a shut-down simulator: writes the setup its next boot starts with, by any route, and
    /// pins stock so the boot watch keeps it that way.
    func prepareShutDown(_ udid: String, name: String, plan: SimPlan) async -> String {
        guard let cli = simslim.cli else { return "simslim is not installed." }
        if plan.mode == .stock { await simslim.pinStock(udid, plan.reason) } else { await simslim.unpinStock(udid) }
        do {
            try await claimingSimulator(udid) {
                switch plan.mode {
                case .slim: try await cli.on(udid, except: plan.keep, preserveBootState: true)
                case .stock: try await cli.off(udid, preserveBootState: true)
                }
            }
            await simslim.invalidate(udid)
            return "\(name) is shut down; its next boot, by any route, comes up \(plan.mode.rawValue)\(Self.keptText(plan.mode == .slim ? plan.keep : []))."
        } catch {
            return "simslim could not set up \(name) (\(Self.short(error)))."
        }
    }

    static func settingTitle(_ m: SimModeChoice) -> String {
        switch m { case .auto: "Auto"; case .slim: "Always slim"; case .stock: "Always stock" }
    }

    /// Text and JSON describing simslim, the booted simulators and the project.
    func simModeReport(root: String?) async -> (text: String, object: [String: Any]) {
        var obj: [String: Any] = ["installed": simslim.cli != nil]
        var lines: [String] = []
        guard simslim.cli != nil else {
            obj["installHint"] = SimSlim.installHint
            return ("simslim is not installed: every simulator runs stock and at most two devices run at once. \(SimSlim.installHint)", obj)
        }
        let catalog = await simslim.catalog()
        obj["working"] = catalog != nil
        let feet = await simslim.footprints(force: true)
        await admission.noteDeviceFootprints(feet)
        let booted = (try? await plainSim.list().devices(booted: true)) ?? []
        var sims: [[String: Any]] = []
        for d in booted {
            let f = feet[d.udid]
            var row: [String: Any] = ["udid": d.udid, "name": d.name]
            if let m = f?.mode { row["mode"] = m }
            if let k = f?.kept { row["kept"] = k }
            if let b = f?.bytes { row["memoryMB"] = Int(b / 1_048_576) }
            sims.append(row)
            let mem = f.map { String(format: " %.1f GB", Double($0.bytes) / 1_073_741_824) } ?? ""
            lines.append("\(d.name) \(d.udid): \(f?.mode ?? "unknown")\(Self.keptText(f?.kept ?? []))\(mem)")
        }
        obj["simulators"] = sims
        if lines.isEmpty { lines.append("No simulators are booted.") }
        if let catalog {
            obj["categories"] = catalog.categories.map { ["id": $0.id, "name": $0.name, "approxMemoryMB": $0.approxMemoryMB ?? 0] }
        }
        if let root {
            let p = await simslim.project(root: root)
            let needs = p.settings.needs(derived: p.derived.map(\.id))
            obj["project"] = root
            obj["setting"] = p.settings.mode.rawValue
            obj["needs"] = needs
            obj["derived"] = p.derived.map { ["id": $0.id, "evidence": $0.evidence] }
            obj["knownNeeds"] = SimNeeds.known.map { ["id": $0.id, "title": $0.title] }
            if let plan = await simPlan(purpose: .agent, request: SimModeRequest(mode: nil, keep: []), root: root) {
                obj["plan"] = ["mode": plan.mode.rawValue, "keep": plan.keep, "reason": plan.reason]
                lines.append("Next boot for this project: \(plan.mode.rawValue)\(Self.keptText(plan.keep)) (\(plan.reason)).")
            }
            lines.append("Project setting \(Self.settingTitle(p.settings.mode)); needs: " + (needs.isEmpty ? "none found" : needs.joined(separator: ", ")) + ".")
        }
        if catalog == nil { lines.append("simslim did not answer; simulators run stock until it does.") }
        let recent = await simslim.recent
        if !recent.isEmpty {
            obj["recent"] = recent
            lines.append("Boot watch: " + recent.suffix(3).joined(separator: " "))
        }
        return (lines.joined(separator: "\n"), obj)
    }
}

// MARK: Boot watch: slim however a simulator boots

extension SimSlimService {
    private static let checkKey = "\u{0}check"
    /// One look at the device set at a time; a change during a look asks for one more.
    func beginCheck() -> Bool {
        if begin(Self.checkKey) { return true }
        checkAgain = true
        return false
    }

    /// Ends a look; true when another change came in meanwhile (the caller looks again).
    func endCheck() -> Bool {
        if checkAgain { checkAgain = false; return true }
        end(Self.checkKey)
        return false
    }

    func setWatcher(_ w: SimDeviceSetWatcher) { watcher = w }
}

extension JoinerToolRouter {
    /// Starts noticing boots by any route: CoreSimulator's device set (kernel events) and the admission
    /// refresh. Simulators already booted are looked at straight away.
    func startBootWatch() async {
        // Only a real simslim (tests' routers use a fake path and drive the watch by hand).
        guard let cli = simslim.cli, FileManager.default.isExecutableFile(atPath: cli.executable),
              await simslim.watcher == nil else { return }
        let w = SimDeviceSetWatcher { [weak self] in Task { await self?.recheckSimulators() } }
        await simslim.setWatcher(w)
        _ = w.start()
        await admission.setBootWatch(booted: { [weak self] sims in await self?.admissionSaw(sims) },
                                     idle: { [weak self] in await self?.heavyWorkEnded() })
        await recheckSimulators()
    }

    /// The admission refresh saw booted simulators: look properly only when the set differs from ours.
    func admissionSaw(_ sims: [DeviceLease]) async {
        if Set(sims.map(\.id)) != Set(await simslim.bootedNow.keys) { await recheckSimulators() }
    }

    /// Looks at which simulators are booted (simctl) and acts on boots and shutdowns.
    func recheckSimulators() async {
        guard simslim.cli != nil, await simslim.beginCheck() else { return }
        repeat {
            guard let list = try? await plainSim.list() else { continue }
            let booted = Dictionary(list.devices.filter(\.isBooted).map { ($0.udid, $0.name) }, uniquingKeysWith: { a, _ in a })
            let work = await admission.heavyWorkState()
            let change = await simslim.observe(booted: booted, busy: work.busy, slotSessions: work.sessions)
            if !change.isEmpty {
                let names = Dictionary(list.devices.map { ($0.udid, $0.name) }, uniquingKeysWith: { a, _ in a })
                Task { [weak self] in
                    for s in change.ready { await self?.slimAfterBoot(s) }
                    for u in change.shutDown { await self?.prepareAfterShutdown(u, name: names[u] ?? u) }
                }
            }
        } while await simslim.endCheck()
    }

    /// The last heavy job ended: slim the boots that waited for it.
    func heavyWorkEnded() async {
        let ready = await simslim.idleBoots()
        for s in ready { await slimAfterBoot(s) }
    }

    /// Whose simulator it is: the agent holding its lease, a project named like it, the one whose agent
    /// held the build slot when it booted, or the project that last used it. Nil: nobody's (Auto, no needs).
    func owningRoot(udid: String, name: String, slotSessions: [SessionID] = []) async -> String? {
        if let holder = await admission.lease(forDevice: udid)?.holderSessionID, let root = projectRoot(holder) {
            await simslim.noteUse(udid, root: root)
            return root
        }
        let slotRoots = Set(slotSessions.compactMap { projectRoot($0) })
        for r in slotRoots { await simslim.noteRoot(r) }
        if let named = await simslim.owner(named: name) { return named }
        if slotRoots.count == 1, let r = slotRoots.first {
            await simslim.noteUse(udid, root: r)
            return r
        }
        return await simslim.lastUser(udid)
    }

    /// Runs `body` while holding the simulator for one simslim change; nil when something else holds it.
    func whileClaimed<T: Sendable>(_ udid: String, _ body: () async -> T) async -> T? {
        guard await simslim.begin(udid) else { return nil }
        let r = await body()
        await simslim.end(udid)
        return r
    }

    /// Waits for another simslim change on a simulator to finish, then holds it for `body`. The wait is
    /// longer than one simslim call can take (180 s). Running anyway would put two changes on one
    /// simulator and end the other's claim.
    func claimingSimulator<T: Sendable>(_ udid: String, _ body: () async throws -> T) async throws -> T {
        let deadline = ContinuousClock.now + claimWait
        while !(await simslim.begin(udid)) {
            guard ContinuousClock.now < deadline else {
                throw ToolError("Simulator \(udid) is still being set up by something else. Try again in a minute, or use another one.")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        do {
            let r = try await body()
            await simslim.end(udid)
            return r
        } catch {
            await simslim.end(udid)
            throw error
        }
    }

    /// A simulator came up by any route. If its project's plan is slim and it runs stock, slim it in
    /// place (`on --no-reboot`, about 7 s; apps keep running) keeping what the project needs; a slim one
    /// missing something the project needs gets it turned on live. The overrides persist, so its next
    /// boots start slim. Simulators pinned to stock are left alone.
    func slimAfterBoot(_ s: SimBootSighting) async {
        guard let cli = simslim.cli, await simslim.catalog() != nil else { return }
        let root = await owningRoot(udid: s.udid, name: s.name, slotSessions: s.slotSessions)
        _ = await whileClaimed(s.udid) {
            guard await simslim.stockPin(s.udid) == nil,
                  let plan = await simPlan(purpose: .agent, request: SimModeRequest(mode: nil, keep: []), root: root),
                  plan.mode == .slim else { return }
            await simslim.invalidate(s.udid)
            guard let current = await simslim.setup(s.udid) else { return }
            let whose = root.map { " (" + ($0 as NSString).lastPathComponent + ")" } ?? ""
            do {
                switch SimModePolicy.transition(to: plan, from: current, booted: true, explicit: true) {
                case .slimLive(let except):
                    try await cli.on(s.udid, except: except, noReboot: true)
                    await simslim.log("\(s.name)\(whose) booted stock; slimmed it in place\(Self.keptText(except)).")
                case .enableLive(let cats):
                    _ = try await cli.enable(s.udid, cats)
                    await simslim.log("\(s.name)\(whose): turned on \(cats.joined(separator: ", ")) for its project.")
                default: return
                }
            } catch {
                await simslim.log("\(s.name)\(whose): simslim could not slim it (\(Self.short(error))).")
            }
            await simslim.invalidate(s.udid)
            refreshFootprintsSoon()
        }
    }

    /// A simulator shut down: write the setup its next boot should start with, whatever boots it. Stock
    /// for a pinned simulator or a project set to stock; slim for the rest when the live slim never ran.
    func prepareAfterShutdown(_ udid: String, name: String) async {
        guard let cli = simslim.cli, await simslim.catalog() != nil else { return }
        // Something may boot it again at once (a script's erase and boot): only a simulator still down.
        try? await Task.sleep(for: .seconds(3))
        guard let d = try? await plainSim.list().devices.first(where: { $0.udid == udid }), !d.isBooted, d.state == "Shutdown" else { return }
        let root = await owningRoot(udid: udid, name: name)
        _ = await whileClaimed(udid) {
            let plan: SimPlan
            if let pin = await simslim.stockPin(udid) {
                plan = SimPlan(mode: .stock, reason: pin)
            } else if let p = await simPlan(purpose: .agent, request: SimModeRequest(mode: nil, keep: []), root: root) {
                plan = p
            } else { return }
            let current = await simslim.offlineSetup(udid)
            do {
                switch SimModePolicy.transition(to: plan, from: current, booted: false, explicit: false) {
                case .prepareSlim(let except):
                    if current?.mode == .slim, Set(except).isSubset(of: current?.kept ?? []) { return }
                    try await cli.on(udid, except: except, preserveBootState: true)
                    await simslim.log("\(name) will boot slim next time.")
                case .prepareStock:
                    guard current != nil else { return }   // unreadable store: leave it
                    try await cli.off(udid, preserveBootState: true)
                    await simslim.log("\(name) will boot stock next time (\(plan.reason)).")
                default: return
                }
            } catch {
                await simslim.log("\(name): simslim could not set up its next boot (\(Self.short(error))).")
            }
            await simslim.invalidate(udid)
        }
    }

    /// A project was set to stock: its shut-down simulators that would boot slim are turned back to stock
    /// now (offline, no boot). Booted ones switch when they shut down.
    func applyProjectStock(root: String) async -> [String] {
        guard let cli = simslim.cli, await simslim.catalog() != nil,
              let list = try? await plainSim.list() else { return [] }
        var done: [String] = []
        for d in await simslim.devices(ownedBy: root, among: list.devices) where !d.isBooted {
            guard await simslim.offlineSetup(d.udid)?.mode == .slim else { continue }
            let ok = await whileClaimed(d.udid) { (try? await cli.off(d.udid, preserveBootState: true)) != nil }
            if ok == true { await simslim.invalidate(d.udid); done.append(d.name) }
        }
        return done
    }

    // MARK: Disk (Reclaim space in the Devices panel)

    /// `sim_mode` with `disk`: `plan` measures what simslim could free on each shut-down simulator
    /// (read-only); `clean` (the Mac app only, after the owner confirms) clears caches, logs and temporary
    /// files on the shut-down ones in `udids`.
    func simDisk(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard let cli = simslim.cli else { return .fail("simslim is not installed. \(SimSlim.installHint)") }
        let action = (try a.optString("disk") ?? "plan").lowercased()
        let list = try await plainSim.list()
        let busy = Set(await admission.leases.map(\.id))
        switch action {
        case "plan":
            let only = Set(try a.stringArray("udids"))
            var rows: [[String: Any]] = []
            var lines: [String] = []
            var total: Int64 = 0
            for d in list.devices where !d.isBooted && d.isAvailable && (only.isEmpty || only.contains(d.udid)) {
                guard let plan = try? await cli.diskPlan(d.udid), plan.totalBytes > 0 else { continue }
                total += plan.safeBytes
                rows.append(["udid": d.udid, "name": d.name, "totalBytes": plan.totalBytes, "safeBytes": plan.safeBytes,
                             "categories": plan.categories.filter { SimDiskPlan.safeCategories.contains($0.id) }
                                 .map { ["id": $0.id, "name": $0.name, "bytes": $0.bytes] }])
                lines.append("\(d.name) \(d.udid): \(Self.gbText(plan.safeBytes)) of \(Self.gbText(plan.totalBytes))")
            }
            rows.sort { ($0["safeBytes"] as? Int64 ?? 0) > ($1["safeBytes"] as? Int64 ?? 0) }
            let obj: [String: Any] = ["simulators": rows, "safeBytes": total, "categories": SimDiskPlan.safeCategories]
            if try a.bool("json", default: false) {
                let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
                return .text(String(decoding: data, as: UTF8.self))
            }
            return .structured((["Caches, logs and temporary files on shut-down simulators: \(Self.gbText(total)) in all."] + lines)
                .joined(separator: "\n"), obj)
        case "clean":
            guard session == nil else { return .fail("Only the owner can clean simulator disks, from the Devices panel in JoinerCode.") }
            let udids = try a.stringArray("udids")
            guard !udids.isEmpty else { throw ToolError("Pass udids: the shut-down simulators to clean.") }
            var freed: Int64 = 0
            var lines: [String] = []
            for u in udids {
                guard let d = list.devices.first(where: { $0.udid == u }) else { lines.append("\(u): no such simulator."); continue }
                if d.isBooted || busy.contains(u) { lines.append("\(d.name): skipped, it is booted or in use."); continue }
                let r: Result<SimDiskCleanResult, Error>? = await whileClaimed(u) {
                    // Booted since the list was read: simslim would shut it down, so leave it.
                    if (try? await plainSim.list().devices.first { $0.udid == u }?.isBooted) ?? true {
                        return .failure(ToolError("it booted meanwhile"))
                    }
                    do { return .success(try await cli.diskClean(u, categories: SimDiskPlan.safeCategories)) } catch { return .failure(error) }
                }
                switch r {
                case .success(let c)?:
                    freed += c.reclaimedBytes
                    lines.append("\(d.name): freed \(Self.gbText(c.reclaimedBytes)).")
                case .failure(let e)?: lines.append("\(d.name): not cleaned (\(Self.short(e))).")
                case nil: lines.append("\(d.name): skipped, simslim is working on it.")
                }
            }
            await simslim.log("Reclaimed \(Self.gbText(freed)) from \(udids.count) simulators.")
            return .structured((["Freed \(Self.gbText(freed))."] + lines).joined(separator: "\n"), ["freedBytes": freed])
        default:
            throw ToolError("Argument 'disk' must be plan or clean.")
        }
    }

    static func gbText(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
}
