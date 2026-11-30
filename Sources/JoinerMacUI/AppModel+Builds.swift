import AppKit
import JoinerProtocol
import JoinerCore

// The Builds page's hooks into the app: the page model, remote job output, notices when a remote job
// fails or a long one finishes, and opening a job's log from the session strip or a notification.

extension AppModel {
    /// The page model, wired to this store's request path and to `remote_run` for "Run again".
    static func makeBuilds(store: ClientStore, tools: TeeTransport) -> BuildsModel {
        BuildsModel(
            request: { [store] command, timeout in try await store.request(command, timeout: timeout) },
            runAgain: { [tools] job in
                var args: [String: any Sendable] = ["command": job.command, "host": job.host, "cwd": job.cwd]
                args["timeoutSeconds"] = 7200
                let reply = await tools.call("remote_run", args, sessionID: job.sessionID, timeout: .seconds(7300))
                guard !reply.ok else { return nil }
                // A command that ran and failed comes back as "exit N" and shows up as its own job.
                let first = reply.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? reply.text
                if first.lowercased().hasPrefix("exit ") { return nil }
                return "Couldn't run it again: " + (first.isEmpty ? "no answer." : first)
            })
    }

    /// Streams job output to the page and posts remote job notices. Called once from the app's init.
    func startBuildsHooks() {
        store.onRemoteJobOutput = { [weak self] jobID, data in self?.builds.receiveOutput(jobID: jobID, data: data) }
        observeRemoteJobs()
    }

    private func observeRemoteJobs() {
        let jobs = withObservationTracking { store.remoteJobs } onChange: { [weak self] in
            Task { @MainActor in self?.observeRemoteJobs() }
        }
        // Before the first snapshot the list is empty, not "every job finished": wait for the connection.
        guard store.connected else { return }
        let notices = builds.noticesFor(jobs, project: { [store] in store.project($0)?.name },
                                        agent: { [weak self] id in
                                            guard let self, let s = store.session(id) else { return nil }
                                            return displayTitle(s)
                                        })
        guard !notices.isEmpty else { return }
        // Not while the owner is looking at the Builds page: the list already says it.
        if NSApp.isActive, selection == .builds { return }
        for n in notices { notifications.postRemoteJob(n) }
    }

    /// The live remote job a session is waiting on, if any (the session strip shows it).
    func liveRemoteJob(for session: SessionID) -> RemoteJob? {
        store.remoteJobs.first { $0.sessionID == session && !$0.phase.isFinished }
    }

    /// Shows the Builds page with this job's log open.
    func openRemoteJob(_ jobID: String) {
        select(.builds)
        showMainWindow()
        Task { await builds.openLog(jobID) }
    }
}
