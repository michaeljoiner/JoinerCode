import Foundation
import JoinerAppDev
import JoinerProtocol

// Shuts down simulators, emulators and apksim apps agents started and then forgot. A device is idle after
// `idleShutdownAfter` with no tool call from its holder and no viewer attached; its lease is then released.
// One task sleeps until the earliest deadline, so nothing runs while no agent-booted device or apksim app exists.
extension JoinerToolRouter {
    func armIdleSweep() async {
        await state.armIdle(within: idleShutdownAfter) { [weak self] in
            Task { await self?.idleSweep() }
        }
    }

    private func idleSweep() async {
        while true {
            let arms = await state.idleArms
            var owned = Set(await state.allBootedSims())
            for em in await state.allEmulators() { for r in await em.allRunning() { owned.insert("avd:" + r.avd) } }
            // Leases restored after a daemon restart and booted devices nobody holds.
            owned.formUnion(await admission.sweepCandidates)
            let hasApkSims = !(await apkSims.isEmpty)
            guard !owned.isEmpty || hasApkSims else {
                if await state.endIdleSweep(since: arms) { return }
                continue
            }
            let (expired, next) = await admission.idleDevices(among: owned, idleFor: idleShutdownAfter)
            for lease in expired { await shutDownIdle(lease) }
            let (expiredSims, apkSimNext) = await apkSims.idle(for: idleShutdownAfter)
            for serial in expiredSims { await shutDownApkSim(serial) }
            if !expired.isEmpty || !expiredSims.isEmpty { continue }
            // A viewed device is skipped until its view closes or runs out: wake for that too. Devices with a
            // tool call in flight give no deadline; the call re-arms the sweep when it ends.
            let viewerNext = await admission.nextViewerExpiry()
            guard let wait = [next, viewerNext, apkSimNext].compactMap({ $0 }).min() else {
                if await state.endIdleSweep(since: arms) { return }
                continue
            }
            await state.idleSleep(for: wait + .seconds(1), since: arms)
        }
    }

    /// From the Mac app (not an agent tool): a device's live view opened or closed. A viewed device never
    /// counts as idle. When the view closes the idle clock restarts, so the sweep is armed again.
    /// Args: `device` (a udid or `avd:<name>`) and `viewing`.
    func deviceViewing(_ a: ToolArgs) async throws -> ToolOutput {
        let id = try a.string("device")
        let viewing = try a.requiredBool("viewing")
        await admission.setDeviceViewer(id: id, attached: viewing)
        if !viewing { await armIdleSweep() }
        return .text(viewing ? "Viewing \(id)." : "Stopped viewing \(id).")
    }

    func shutDownIdle(_ lease: DeviceLease) async {
        if lease.platform == .android {
            var killed = false
            for em in await state.allEmulators() {
                if let r = await em.allRunning().first(where: { "avd:" + $0.avd == lease.id }) {
                    for rec in await state.takeEmuRecordings(serial: r.serial) { try? await adb.stopRecording(rec.recording, pullTo: rec.local) }
                    try? await em.kill(avd: r.avd)
                    killed = true
                }
            }
            // Not started by this run of the daemon (restored or adopted): find it over adb. Adopted
            // emulators are keyed by their serial.
            if !killed {
                let serial = lease.id.hasPrefix("avd:") ? await emulatorSerial(avd: String(lease.id.dropFirst(4))) : lease.id
                if let serial {
                    for rec in await state.takeEmuRecordings(serial: serial) { try? await adb.stopRecording(rec.recording, pullTo: rec.local) }
                    _ = try? await adbRun(serial, ["emu", "kill"], timeout: 15)
                }
            }
            await admission.releaseDevice(id: lease.id)
        } else {
            if let rec = await state.takeRecording(udid: lease.id) { _ = try? await plainSim.stopRecording(rec.recording) }
            try? await Simctl(runner: runner, gate: deviceGate(lease.holderSessionID)).shutdown(lease.id)
            await state.noteShutdown(sim: lease.id)
            await admission.releaseDevice(id: lease.id)
        }
    }

    /// Stops an apksim instance cleanly with `ctl quit`, falling back to terminating its process.
    @discardableResult
    func stopApkSim(_ serial: String, process: (any RunningCommand)?) async -> Bool {
        let quit = (try? await ApkSim(runner: runner).quit(serial)) != nil
        if !quit { process?.terminate() }
        return quit || process != nil
    }

    @discardableResult
    func shutDownApkSim(_ serial: String) async -> Bool {
        let process = await apkSims.remove(serial)
        return await stopApkSim(serial, process: process)
    }

    func shutDownApkSims(ownedBy sessionID: SessionID) async {
        for (serial, process) in await apkSims.takeOwned(by: sessionID) {
            await stopApkSim(serial, process: process)
        }
    }
}
