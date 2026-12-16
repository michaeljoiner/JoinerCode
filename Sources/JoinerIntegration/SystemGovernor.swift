import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
import JoinerSystem

/// `ResourceGovernor` over `ResourceMonitor` and `AdmissionController`.
///
/// Heavy-job gating: when a PreToolUse hook reports a heavy command, the call waits for a slot and takes a
/// hook ticket (`HeavyJobTicket.hook`). The admission controller ties that ticket to the heavy process the
/// call starts and keeps it while the process runs, so a background build (`run_in_background`, `&`) holds
/// its slot after the tool call returns, and a long archive keeps it past any fixed lifetime. A session
/// may hold several tickets at once (parallel tool calls); a new heavy command never frees an earlier one.
/// PostToolUse / Stop / session end each end one open call (`hookCallEnded`); a ticket whose call is over
/// and whose process has exited is freed.
public final class SystemGovernor: ResourceGovernor {
    public let admission: AdmissionController
    private let monitor: ResourceMonitor?
    private let holdTimeout: Duration

    /// - Parameter monitor: the live sampler; when given, snapshots also fire on memory pressure changes.
    ///   Tests pass nil and a fake `SystemSampling` inside `admission`.
    public init(admission: AdmissionController, monitor: ResourceMonitor? = nil, holdTimeout: Duration = .seconds(590)) {
        self.admission = admission; self.monitor = monitor
        self.holdTimeout = holdTimeout
    }

    public func snapshot() async -> SystemSnapshot? { await admission.currentSnapshot() }

    public func admitAgentStart() async -> AdmissionVerdict { await admission.verdictForNewAgent() }

    public func heavyJobAction(id: String, action: HeavyJobAction) async -> String? {
        let done: Bool
        switch action {
        case .stop: done = await admission.stopRunning(id: id) != nil
        case .remove: done = await admission.removeQueued(id: id) != nil
        case .moveTop: done = await admission.moveQueued(id: id, .top)
        case .moveUp: done = await admission.moveQueued(id: id, .up)
        case .moveDown: done = await admission.moveQueued(id: id, .down)
        case .moveBottom: done = await admission.moveQueued(id: id, .bottom)
        }
        return done ? nil : (action == .stop ? "That job isn't running anymore" : "That job isn't in the line anymore")
    }

    public func setPolicy(_ policy: AdmissionPolicy) {
        Task { [admission] in await admission.setPolicy(policy) }
    }

    public func agentsChanged(count: Int, pids: [Int32]) {
        Task { [admission] in
            await admission.setActiveAgentCount(count)
            await admission.setManagedRoots(Set(pids))
        }
    }

    public func snapshotStream(interval: TimeInterval) -> AsyncStream<SystemSnapshot>? {
        let admission = admission, monitor = monitor
        let period = Duration.seconds(interval)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                if let monitor {
                    // Fires every `interval` and straight away on a memory pressure change.
                    for await sample in monitor.updates(interval: period) {
                        continuation.yield(await admission.currentSnapshot(base: sample))
                    }
                } else {
                    while !Task.isCancelled {
                        continuation.yield(await admission.currentSnapshot())
                        try? await Task.sleep(for: period)
                    }
                }
                continuation.finish()
            }
            // The build pool or line changed (a job started, ended, joined or left the line): a snapshot
            // goes out now rather than on the next tick. Changes close together make one snapshot.
            let (pokes, poke) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let changes = Task {
                await admission.setChangeHandler { poke.yield() }
                for await _ in pokes {
                    try? await Task.sleep(for: .milliseconds(250))
                    if Task.isCancelled { break }
                    continuation.yield(await admission.currentSnapshot())
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                changes.cancel()
                poke.finish()
                Task { await admission.setChangeHandler(nil) }
            }
        }
    }

    public func acquireHeavySlot(sessionID: SessionID, command: String,
                                 onWait: @escaping @Sendable (String) -> Void) async -> HeavyGateDecision {
        // A simulator or emulator boot from the shell takes a device lease, so it counts against the device
        // cap like sim_boot / emu_boot. The rest of the command line is classified on its own.
        if let boot = HeavyJobClassifier.deviceBoot(command) {
            var lease = await admission.acquireDevice(platform: boot.platform, id: boot.id, name: boot.name,
                                                      sessionID: sessionID, viaHook: true, timeout: .zero)
            if lease == nil {
                let max = await admission.policy.maxBootedDevices
                onWait("Waiting for a device lease for \(boot.name) (at most \(max) simulators and emulators at once)")
                lease = await admission.acquireDevice(platform: boot.platform, id: boot.id, name: boot.name,
                                                      sessionID: sessionID, viaHook: true, timeout: holdTimeout)
            }
            if lease == nil {
                if Task.isCancelled { return .timedOut }
                let held = await admission.leases.map { $0.name }.joined(separator: ", ")
                return .deny("No device lease for \(boot.name) became free (booted: \(held)). Shut one of yours down with "
                             + "sim_shutdown or emu_shutdown, or call wait_for_resources with kind device, then boot again.")
            }
            // With simslim: a shut-down simulator is set up slim (or stock) now, so this boot comes up that way.
            _ = await admission.prepareHookBoot(platform: boot.platform, id: boot.id, session: sessionID)
        }
        // An Xcode MCP tool that may boot a simulator (device session start, RunProject) takes a lease too.
        if let device = XcodeMCP.deviceRequest(in: command) {
            var lease = await admission.acquireXcodeDevice(sessionID: sessionID, device: device, timeout: .zero)
            if lease == nil {
                let max = await admission.policy.maxBootedDevices
                onWait("Waiting for a device lease for Xcode (at most \(max) simulators and emulators at once)")
                lease = await admission.acquireXcodeDevice(sessionID: sessionID, device: device, timeout: holdTimeout)
            }
            if lease == nil {
                if Task.isCancelled { return .timedOut }
                let held = await admission.leases.map { $0.name }.joined(separator: ", ")
                return .deny("No device lease became free for Xcode (booted: \(held)). End a device session you "
                             + "no longer need (DeviceInteractionEndSession) or call wait_for_resources with kind device, then try again.")
            }
            if !device.isEmpty { _ = await admission.prepareHookBoot(platform: .ios, id: device, session: sessionID) }
        }
        guard let kind = HeavyJobClassifier.classify(command, ignoringDeviceBoots: true) else { return .allow }
        if let step = HeavyJobClassifier.bundledDeviceWork(command),
           await admission.adviseSplitOnce(session: sessionID, command: command) {
            return .deny(Self.splitReason(step))
        }
        // With a build Mac set up: a job that would wait here is offered the build Mac instead (denied now,
        // with the command to run there). Not queued, so nothing is held for it; running the same command
        // again waits here as usual (`BuildHosts.offer` remembers the offer).
        if BuildHosts.mayOffer(kind) {
            // The project's own choice (prefer, always) sends it there even when the slot here is free.
            if let routed = await BuildHosts.routed(command: command, kind: kind, session: sessionID) { return .deny(routed) }
            if await admission.acquireHeavyJob(kind: kind, command: command, sessionID: sessionID, hook: true,
                                               timeout: .zero) != nil { return .allow }
            if let offer = await BuildHosts.offer(command: command, kind: kind, session: sessionID,
                                                  why: "The build slot on this Mac is busy, so this did not run.") {
                return .deny(offer)
            }
        }
        // The session's own slot first: a second job of a session that holds a slot waits for its first one.
        let verdict = await admission.verdict(forHeavyWork: kind, session: sessionID)
        if verdict.level == .hold {
            onWait(verdict.reasons.isEmpty ? kind.rawValue : verdict.reasons.joined(separator: "; "))
        }
        // Cancelled (the hook went away while queued): the wait ends with nil and nothing is granted. Ran out
        // of time: denied, never let through (stacked builds crash this Mac); the place in line is kept.
        // When the jobs ahead are known to take longer than the hold, the wait ends at once (denied, place kept).
        guard await admission.acquireHeavyJob(kind: kind, command: command, sessionID: sessionID, hook: true,
                                              timeout: holdTimeout) != nil else {
            if Task.isCancelled { return .timedOut }
            return .deny(Self.busyReason(place: await admission.hookPlace(session: sessionID)))
        }
        return .allow
    }

    static func splitReason(_ step: String) -> String {
        "This command runs a build and device work (`\(step)`) together, so it would hold the build slot for all of it "
            + "while other agents wait. Run the build on its own, then the device steps as a separate command. "
            + "If they really must run together, run the same command again and it goes through."
    }

    /// The deny text, with the place in line and the wait estimate when the session is still queued.
    static func busyReason(place: (position: Int, estimate: AdmissionController.WaitEstimate)?) -> String {
        guard let place else { return queueBusyReason }
        return queueBusyReason + " You are number \(place.position) in line; estimated wait: \(place.estimate.phrase)."
    }

    static let queueBusyReason = "The build slot is busy, so this did not run. Your place in line is kept, and you will get "
        + "a message when the slot is yours; then run the same command again and it starts at once. Do other work or end "
        + "your turn meanwhile. Do not run it again before that message, and do not check system_status."

    /// One of the session's tool calls ended (or the session did). Its ticket stays while the heavy
    /// process it started runs.
    public func releaseHeavySlot(sessionID: SessionID) async {
        await admission.hookCallEnded(session: sessionID)
    }

    /// A tool call or turn ended. At a turn's end (Stop), a heavy_job_begin slot left open with nothing
    /// running is freed, and so are Xcode device leases (a lease still waiting for Xcode's boot stays).
    /// An Xcode device session or run that ends, or a start that failed, frees its leases.
    public func hookEnded(sessionID: SessionID, event: String, toolName: String?) async {
        switch event {
        case "Stop", "StopFailure":
            await admission.turnEnded(session: sessionID)
            await admission.releaseXcodeDevices(session: sessionID, keepPending: true)
        case "PostToolUse", "PostToolUseFailure":
            guard let tool = toolName else { return }
            if XcodeMCP.endsDeviceUse(tool) || (event == "PostToolUseFailure" && XcodeMCP.startsDeviceUse(tool)) {
                await admission.releaseXcodeDevices(session: sessionID)
            }
        default: break
        }
    }
}
