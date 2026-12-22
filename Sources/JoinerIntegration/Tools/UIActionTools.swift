import Foundation
import JoinerAppDev
import JoinerProtocol

// What happens around every tap, swipe and key: the wait for the screen to settle and the diff that comes
// back, the owner's take over, and recording the actions as a Maestro flow.

/// The owner has a device (`device_hold`).
struct DeviceHold: Sendable {
    /// The id the Mac app used (a udid, `avd:<name>` or a serial).
    var id: String
    var platform: JoinerAppDev.DevicePlatform
    var name: String
    var before: UISnapshot?
    /// Agents turned away meanwhile; they get a message when the device is free.
    var refused: Set<SessionID> = []
    var expiry: Task<Void, Never>?
    var token = UUID()
}

/// What `beforeAction` found out, for `afterAction`.
struct ActionBaseline: Sendable {
    var settle: Bool
    /// The screen right before the action, when something needed it.
    var screen: UISnapshot?
    /// What the diff compares with: the last screen this agent was told about, else `screen`.
    var known: UISnapshot?
}

extension JoinerToolRouter {
    // MARK: Settle and diff

    /// Call before acting. `settle` is on for agents (the diff replaces their next ui_tree) and off for the
    /// Mac app, which shows the live screen.
    func beforeAction(_ a: ToolArgs, _ p: JoinerAppDev.DevicePlatform, _ device: String, screen: UISnapshot? = nil) async throws -> ActionBaseline {
        let me = ToolCaller.session
        let settle = try a.bool("settle", default: me != nil)
        let known = settle ? await state.seen(device: device, by: me) : nil
        let recording = await state.edit { $0.flowRecordings[device]?.session == me } && me != nil
        var screen = screen
        // A recording names elements by what is on screen right now, so an old read won't do.
        if screen == nil, recording || (settle && known == nil) {
            screen = try? await uiDriver.snapshot(p, device: device, interactiveOnly: false)
        }
        return ActionBaseline(settle: settle, screen: screen, known: known ?? screen)
    }

    /// `done` plus what changed. The action already happened, so a screen that can't be read is only a note.
    func afterAction(_ done: String, _ p: JoinerAppDev.DevicePlatform, _ device: String, _ b: ActionBaseline) async -> ToolOutput {
        guard b.settle else { return .text(done + " The screen may have changed; call ui_tree before using refs.") }
        do {
            let out = try await uiDriver.settle(p, device: device, before: b.screen ?? b.known)
            let now = await state.adopt(snapshot: out.snapshot)
            await state.noteSeen(now, by: ToolCaller.session)
            let diff = b.known.map { UIDiff(from: $0, to: now).render() } ?? now.render(maxNodes: 50)
            let late = out.settled ? "" : "\nStill changing after \(String(format: "%.0f", out.elapsed)) s; use ui_wait_for for what you expect next."
            return .text(done + "\n" + diff + late)
        } catch {
            let why = (error as? AppDevError)?.description ?? "\(error)"
            return .text(done + "\nCouldn't read the screen afterwards: \(why.prefix(200))")
        }
    }

    // MARK: Take over

    /// Tools that act on a device. Reading it (ui_tree, screenshots, logs) stays open while the owner has it.
    static let takeoverBlocked: Set<String> = [
        "sim_shutdown", "sim_install", "sim_launch", "sim_terminate", "sim_open_url", "sim_type", "sim_swipe", "sim_status_bar",
        "sim_rotate", "sim_fold", "sim_dynamic_type", "sim_push", "sim_location", "sim_privacy", "sim_home", "sim_mode",
        "emu_shutdown", "emu_install", "emu_launch", "emu_type", "emu_swipe", "emu_key", "emu_open_url", "emu_run_apk",
        "emu_snapshot", "emu_animations", "emu_rotate", "ui_tap", "ui_type", "device_appearance", "perf_trace", "flow_run",
        "store_capture", "proof_sheet", "xcode_test",
    ]
    /// A take over nobody ends (the Mac app quit, say) ends by itself, so agents aren't stuck.
    static let holdLimit: Duration = .seconds(30 * 60)

    /// Refuses an agent's action on a device the owner has taken over; `force` doesn't help. After it was
    /// given back, adds what changed to the agent's next result.
    func checkTakeover(_ ref: String) async throws {
        guard let me = ToolCaller.session else { return }
        let tool = ToolCaller.tool
        if Self.takeoverBlocked.contains(tool) {
            let name = await state.edit { s -> String? in
                guard let key = s.holds.first(where: { $0.key == ref || $0.value.id == ref })?.key else { return nil }
                s.holds[key]?.refused.insert(me)
                return s.holds[key]?.name
            }
            if let name {
                throw ToolError("The owner has taken over \(name). \(tool) was not run. You'll get a message with what changed when they give it back; "
                                + "until then do something else or end your turn. ui_tree and screenshots still work.")
            }
        }
        let note = await state.edit { s -> String? in
            guard let h = s.handbacks[ref], !h.told.contains(me) else { return nil }
            for k in s.handbacks.keys where s.handbacks[k]?.note == h.note { s.handbacks[k]?.told.insert(me) }
            return h.note
        }
        if let note { ToolCaller.notes?.add(note) }
    }

    /// From the Mac app (not an agent tool). `device` (a udid, `avd:<name>` or serial) and `held`: true takes
    /// it over, false gives it back. Without `held`: which devices are held.
    func deviceHold(_ a: ToolArgs) async throws -> ToolOutput {
        guard let held = try a.optBool("held") else {
            let ids = (await state.edit { $0.holds.values.map(\.id) } + RemoteSimRouting.held()).sorted()
            return .structured(ids.isEmpty ? "No device is taken over." : "Taken over: " + ids.joined(separator: ", "), ["held": ids])
        }
        let id = try a.string("device")
        let p = Self.platform(forDevice: id)
        let key = p == .android ? try await adbSerial(id) : id
        // Only a simulator on another Mac brings its name; one here has a lease with it.
        return held ? await takeOver(key, id: id, name: try a.optString("name"), platform: p) : await giveBack(key)
    }

    private func takeOver(_ key: String, id: String, name given: String?, platform p: JoinerAppDev.DevicePlatform) async -> ToolOutput {
        let name = await admission.lease(forDevice: id)?.name ?? given ?? id
        let token = UUID()
        // Again on a held device: the time starts over, who was refused and the first screen stay.
        let isNew = await state.edit { s in
            s.holds[key]?.expiry?.cancel()
            let isNew = s.holds[key] == nil
            var h = s.holds[key] ?? DeviceHold(id: id, platform: p, name: name)
            h.token = token
            h.expiry = Task { [weak self] in
                try? await Task.sleep(for: Self.holdLimit)
                guard !Task.isCancelled else { return }
                await self?.expireHold(key, token: token)
            }
            s.holds[key] = h
            s.handbacks[key] = nil; s.handbacks[id] = nil
            return isNew
        }
        if isNew, let screen = try? await uiDriver.snapshot(p, device: key, interactiveOnly: false) {
            await state.edit { if $0.holds[key]?.before == nil { $0.holds[key]?.before = screen } }
        }
        return .structured("You have \(name). Agents can't touch it until you give it back.", ["device": id, "held": true])
    }

    private func expireHold(_ key: String, token: UUID) async {
        guard await state.edit({ $0.holds[key]?.token == token }) else { return }
        _ = await giveBack(key)
    }

    private func giveBack(_ key: String) async -> ToolOutput {
        guard let hold = await state.edit({ s -> DeviceHold? in
            let h = s.holds.removeValue(forKey: key)
            h?.expiry?.cancel()
            return h
        }) else { return .structured("That device wasn't taken over.", ["device": key, "held": false]) }
        var change = "The screen couldn't be read; look again before acting."
        if let screen = try? await uiDriver.snapshot(hold.platform, device: key, interactiveOnly: false) {
            let now = await state.adopt(snapshot: screen)
            change = hold.before.map { UIDiff(from: $0, to: now).render() } ?? now.render(maxNodes: 50)
            let holder = await admission.lease(forDevice: hold.id)?.holderSessionID
            if let reader = holder ?? hold.refused.first { await state.noteSeen(now, by: reader) }
        }
        let note = "The owner used \(hold.name) and gave it back. What they changed:\n\(change)"
        for s in hold.refused { sendMessage(s, note + "\nIt's yours again; carry on.") }
        await state.edit { s in for k in Set([key, hold.id]) { s.handbacks[k] = (note, hold.refused) } }
        return .structured("Gave back \(hold.name)." + (hold.refused.isEmpty ? "" : " The waiting agent was told.") + "\n" + change,
                           ["device": hold.id, "held": false, "changed": change])
    }

    // MARK: Flow recording

    /// Adds a successful action to the recording the calling session has on `device`, if any.
    func record(_ step: FlowStep, device: String, screen: UISnapshot? = nil) async {
        guard let me = ToolCaller.session else { return }
        await state.edit { s in
            guard s.flowRecordings[device]?.session == me else { return }
            s.flowRecordings[device]?.recorder.record(step, screen: screen)
        }
    }

    func flowRecord(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let action = try a.string("action")
        guard ["start", "stop", "cancel"].contains(action) else { throw ToolError("Argument 'action' must be start, stop or cancel.") }
        let (p, device) = try await appDevTarget(a, session)
        if action == "start" {
            let mine = await state.edit { s -> Bool in
                if let r = s.flowRecordings[device], r.session != session { return false }
                s.flowRecordings[device] = (session, FlowRecorder(platform: p, marksSecureFields: !ApkSim.isApkSim(device)))
                return true
            }
            guard mine else { throw ToolError("Another agent is recording on \(device).") }
            return .text("Recording on \(device). Launch the app and go through the steps with the usual tools; ui_wait_for and ui_assert become checks. Then flow_record stop with a name.")
        }
        guard let r = await state.edit({ $0.flowRecordings[device] }), r.session == session else {
            throw ToolError("You have no recording on \(device). Begin one with action start.")
        }
        if action == "cancel" {
            await state.edit { $0.flowRecordings[device] = nil }
            return .text("Recording dropped; nothing was saved.")
        }
        // The recording stays until the file is written, so a wrong name costs nothing.
        guard let name = MaestroFlows.safeName(try a.string("name")) else { throw ToolError("name must be letters, digits, dash or underscore (no path).") }
        guard r.recorder.steps > 0 else { throw ToolError("Nothing was recorded yet.") }
        guard let flow = r.recorder.flow(appID: try a.optString("bundle_or_package").flatMap { $0.isEmpty ? nil : $0 }) else {
            throw ToolError("The recording has no app launch, so pass bundle_or_package.")
        }
        var write: [String: Any] = ["name": name, "yaml": flow.yaml, "overwrite": try a.bool("overwrite", default: false)]
        if let root = try a.optString("project") { write["project"] = root }
        let saved = try await flowWrite(ToolArgs(write), session)
        guard saved.ok else { return saved }
        await state.edit { $0.flowRecordings[device] = nil }
        return .text((saved.text ?? "") + " \(r.recorder.steps) steps." + flow.notes.map { "\n- " + $0 }.joined())
    }

    /// A session ended: its recordings go, and nobody waits for its devices.
    func forgetActions(of session: SessionID) async {
        await state.edit { s in
            for (k, r) in s.flowRecordings where r.session == session { s.flowRecordings[k] = nil }
            for k in s.holds.keys { s.holds[k]?.refused.remove(session) }
        }
    }
}
