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
        } onChange: { [weak self] in
            Task { @MainActor in self?.connectionStateChanged(); self?.observeConnection() }
        }
        connectionStateChanged()
    }

    private func connectionStateChanged() {
        if store.connected {
            everConnected = true
            supervisor?.cancel()
            supervisor = nil
            if connection != .connected { connection = .connected }
            if showDisconnected { showDisconnected = false }
            return
        }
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
