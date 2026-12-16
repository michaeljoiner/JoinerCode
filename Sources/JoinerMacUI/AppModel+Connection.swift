import Foundation
import JoinerProtocol
import JoinerCore

/// The daemon connection as the UI shows it.
enum ConnectionStatus: Equatable, Sendable {
    case connected
    /// The socket is down; the transport keeps reconnecting and the app restarts the daemon.
    case reconnecting(since: Date)
    /// Down, and the last attempt to start the daemon failed (no `joinerd` found, or the spawn failed).
    case daemonNotRunning(since: Date)

    var isConnected: Bool { self == .connected }
}

/// A command the daemon accepted, with its reply payload (nil when the command has none).
struct CommandReply: Sendable {
    var payload: String?
}

extension AppModel {
    static let notConnectedText = "JoinerCode's daemon is not running, so that wasn't sent. Try again once it reconnects."

    /// The daemon's welcome lists this feature (`DaemonFeature`). False from older daemons and while down.
    func has(_ feature: String) -> Bool { store.daemonFeatures.contains(feature) }

    /// Whether commands can go out now. Views disable their actions when this is false.
    var canSend: Bool { isDemo || store.connected }

    /// Sends a command and waits for the daemon's reply. Returns nil when it wasn't sent or the daemon
    /// refused it; unless `quiet`, the reason goes to `transientError`.
    @discardableResult
    func perform(_ command: Command, quiet: Bool = false, timeout: Duration = .seconds(120)) async -> CommandReply? {
        guard canSend else {
            if !quiet { showError(Self.notConnectedText) }
            return nil
        }
        do {
            return CommandReply(payload: try await store.request(command, timeout: timeout))
        } catch let e as ClientStore.RequestError {
            // A slow command (a harness update) can outlive the timeout and still succeed, so a timeout
            // isn't reported as a failure; the caller still stops waiting.
            if !quiet, e.message != Self.requestTimeoutText { showError(e.message) }
            return nil
        } catch {
            if !quiet { showError("Couldn't reach the daemon: \(error.localizedDescription)") }
            return nil
        }
    }

    /// `ClientStore.request`'s timeout message.
    private static let requestTimeoutText = "The daemon did not answer in time."

    /// Shows `text` in the connection banner for a few seconds.
    func showError(_ text: String) {
        transientError = text
        transientErrorClear?.cancel()
        transientErrorClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.transientError = nil
        }
    }

    func dismissError() {
        transientErrorClear?.cancel()
        transientError = nil
    }

    // MARK: Supervision

    func observeConnection() {
        withObservationTracking {
            _ = store.connected
            _ = store.daemonFeatures
        } onChange: { [weak self] in
            Task { @MainActor in self?.connectionStateChanged(); self?.observeConnection() }
        }
        connectionStateChanged()
    }

    private func connectionStateChanged() {
        if store.connected {
            fetchTournamentsIfAdvertised()
            everConnected = true
            supervisor?.cancel()
            supervisor = nil
            if connection != .connected { connection = .connected }
            if showDisconnected { showDisconnected = false }
            return
        }
        fetchedTournaments = false
        guard supervisor == nil else { return }
        if connection.isConnected { connection = .reconnecting(since: .now) }
        guard !isDemo else { return }
        supervisor = Task { [weak self] in await self?.superviseDisconnected() }
    }

    /// Runs only while disconnected: shows the banner after a moment, then starts the daemon again
    /// (the transport only reconnects; it never relaunches a daemon that died) with backoff.
    private func superviseDisconnected() async {
        // A launch's first connect takes a moment longer (the daemon may be starting), so it waits more.
        let grace: Duration = everConnected ? .milliseconds(1500) : .seconds(4)
        try? await Task.sleep(for: grace)
        guard !Task.isCancelled, !store.connected else { return }
        showDisconnected = true
        try? await Task.sleep(for: .seconds(5) - grace)
        var delay: Duration = .seconds(5)
        while !Task.isCancelled, !store.connected {
            // A test daemon (perf.sh) is never started or restarted by the app.
            if Self.socketOverride == nil {
                let started = await Task.detached(priority: .userInitiated) { DaemonLauncher.ensureRunning() }.value
                guard !Task.isCancelled, !store.connected else { return }
                switch connection {
                case .reconnecting(let since) where !started: connection = .daemonNotRunning(since: since)
                case .daemonNotRunning(let since) where started: connection = .reconnecting(since: since)
                default: break
                }
            }
            try? await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(60))
        }
    }
}

// MARK: Tournaments

extension AppModel {
    /// Runs for a project, newest first: pushed updates over the fetched list, by `runID`.
    func tournaments(in projectID: ProjectID) -> [TournamentRunSummary] {
        var out = store.tournaments
        let seen = Set(out.compactMap(\.runID))
        out += listedTournaments.filter { $0.runID.map { !seen.contains($0) } ?? true }
        return out.filter { $0.projectID == projectID }
    }

    /// One fetch per connection that advertises `tournamentsV2`; pushes keep it current after that.
    func fetchTournamentsIfAdvertised() {
        guard has(DaemonFeature.tournamentsV2), !fetchedTournaments else { return }
        fetchedTournaments = true
        Task {
            do {
                listedTournaments = try await store.request(.listTournaments, as: [TournamentRunSummary].self, timeout: .seconds(15))
            } catch {
                fetchedTournaments = false
            }
        }
    }

    /// Starts a Best-of-N run. The reply comes when the run ends; the Board follows it through pushes.
    func startTournament(_ request: TournamentRequest) -> Bool {
        guard has(DaemonFeature.chatDriversV2), canSend else { showError(Self.notConnectedText); return false }
        tournamentNote = "Tournament started with \(request.slots.count) contenders."
        Task {
            let reply = await perform(.startTournament(request), timeout: .seconds(3 * 3600))
            if reply != nil { tournamentNote = "Tournament finished." }
        }
        return true
    }

    func mergeTournamentWinner(_ run: TournamentRunSummary, candidate: TournamentCandidateSummary) {
        guard let runID = run.runID, mergingRunID == nil else { return }
        mergingRunID = runID
        Task {
            defer { mergingRunID = nil }
            do {
                let r = try await store.request(.mergeTournamentWinner(runID: runID, candidateID: candidate.id),
                                                as: TournamentMergeResult.self, timeout: .seconds(120))
                let name = r.branch ?? candidate.branch
                tournamentNote = r.merged
                    ? (r.note ?? "Merged \(name) into the project.")
                    : "Not merged. " + (r.note ?? "The daemon gave no reason.")
            } catch {
                tournamentNote = "Not merged. \(error.localizedDescription)"
            }
        }
    }
}
