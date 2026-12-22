import Foundation
import JoinerProtocol

/// The build computer commands (`.buildHosts` and the rest). Runs on the daemon queue; anything that can
/// reach over SSH replies later from a task.
extension Daemon {
    /// Default page of jobs for `.remoteJobs`.
    static let defaultJobLimit = 50

    func installComputeSink() {
        installMoveHooks()
        ComputeHub.setSink(BuildComputeObserver(
            hostsChanged: { [weak self] hosts in
                guard let self else { return }
                self.queue.async { self.broadcast(.buildHosts(hosts: hosts)) }
            },
            jobChanged: { [weak self] job in
                guard let self else { return }
                self.queue.async { self.broadcast(.remoteJobUpserted(job: job)) }
            },
            jobOutput: { [weak self] id, data in
                guard let self else { return }
                self.queue.async { self.sendJobOutput(id, data) }
            }))
        ComputeHub.setContextLookup { [weak self] sid in
            guard let self else { return nil }
            if DispatchQueue.getSpecific(key: Self.queueKey) != nil { return self.context(forSession: sid) }
            return self.queue.sync { self.context(forSession: sid) }
        }
    }

    private func context(forSession sid: SessionID) -> ComputeHub.SessionContext? {
        guard let s = sessions[sid] else { return nil }
        return ComputeHub.SessionContext(projectID: s.projectID, title: s.title, routing: projects[s.projectID]?.buildRouting)
    }

    /// Output goes only to connections that asked for this job (`.watchRemoteJob`), never to the whole feed.
    /// The bytes travel as base64, like `wire.tsv`, the phones and the Windows daemon expect.
    private func sendJobOutput(_ id: String, _ data: Data) {
        guard let line = try? JoinerWire.line(ServerEvent.remoteJobOutput(jobID: id, data: data.base64EncodedString())) else { return }
        for c in connections.values where c.subscribed && c.watchedJobs.contains(id) { c.writer.write(line) }
    }

    func computeSnapshot() -> (hosts: [BuildHostState], jobs: [RemoteJob])? {
        ComputeHub.provider?.snapshot()
    }

    func handleCompute(_ c: Connection, _ rid: String, _ command: Command) {
        guard let p = ComputeHub.provider else { reply(c, rid, false, "Remote builds are not set up on this Mac."); return }
        let macOnly = "Only the Mac app can change build computers"
        switch command {
        case .buildHosts(let refresh):
            respond(c, rid) { Self.json(await p.hostStates(refresh: refresh ?? false)) }
        case .upsertBuildHost(let host):
            guard c.kind == .mac else { reply(c, rid, false, macOnly); return }
            respond(c, rid) { try await p.upsert(host); return nil }
        case .removeBuildHost(let name):
            guard c.kind == .mac else { reply(c, rid, false, macOnly); return }
            respond(c, rid) { try await p.remove(name: name); return nil }
        case .testBuildHost(let name):
            guard c.kind == .mac else { reply(c, rid, false, macOnly); return }
            respond(c, rid) { Self.json(await p.test(name: name)) }
        case .generateBuildHostKey:
            guard c.kind == .mac else { reply(c, rid, false, macOnly); return }
            respond(c, rid) { Self.json(try await p.generateKey()) }
        case .cleanBuildHostMirrors(let name):
            guard c.kind == .mac else { reply(c, rid, false, macOnly); return }
            respond(c, rid) { Self.json(["message": try await p.cleanMirrors(name: name)]) }
        case .remoteJobs(let limit):
            reply(c, rid, true, payload: Self.json(p.jobs(limit: limit ?? Self.defaultJobLimit)))
        case .remoteJobLog(let id, let from):
            guard let chunk = p.log(jobID: id, fromByte: from ?? 0) else { reply(c, rid, false, "no such job"); return }
            reply(c, rid, true, payload: Self.json(chunk))
        case .watchRemoteJob(let id, let on):
            if on { c.watchedJobs.insert(id) } else { c.watchedJobs.remove(id) }
            reply(c, rid, true)
        case .cancelRemoteJob(let id):
            if p.cancel(jobID: id) { reply(c, rid, true) } else { reply(c, rid, false, "That job already finished.") }
        case .setBuildRouting(let pid, let routing):
            guard c.kind == .mac else { reply(c, rid, false, macOnly); return }
            guard var proj = projects[pid] else { reply(c, rid, false, "no such project"); return }
            if let r = routing, let host = r.host, !host.isEmpty,
               !p.snapshot().hosts.contains(where: { $0.host.name.caseInsensitiveCompare(host) == .orderedSame }) {
                reply(c, rid, false, "No build computer named \(host)."); return
            }
            proj.buildRouting = (routing == BuildRouting.default) ? nil : routing
            projects[pid] = proj
            broadcast(.projectUpserted(proj)); markDirty(); reply(c, rid, true)
        default:
            reply(c, rid, false, "not a build command")
        }
    }

    /// Runs `work` off the queue and replies on it. A thrown error becomes the reply's error.
    private func respond(_ c: Connection, _ rid: String, _ work: @escaping @Sendable () async throws -> String?) {
        Task { [self] in
            let out: (String?, String?)
            do { out = (try await work(), nil) } catch { out = (nil, "\(error)") }
            queue.async { self.reply(c, rid, out.1 == nil, out.1, payload: out.0) }
        }
    }
}
