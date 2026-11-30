import Foundation
import Observation
import JoinerProtocol
import JoinerTerminal

/// The app's agent terminals, kept outside any view so they survive a project or agent switch. Only
/// the terminals on screen are in the view tree; the rest wait here, still attached, and are freed
/// after two minutes unseen, when more than six are waiting (`TerminalSurfaceCache`), or as soon as
/// their session ends or goes away while unseen (`liveRunsChanged`). Also owns the
/// "focus the visible terminal" request and the re-attach after an attach process ends early.
@MainActor
@Observable
final class TerminalPool {
    static let shared = TerminalPool()

    @ObservationIgnored let surfaces = TerminalSurfaceCache(hiddenLifetime: .seconds(120), maxHidden: 6)
    /// Bumped to move keyboard focus to the visible terminal.
    private(set) var focusRequest = 0
    /// Bumped per run when its surface is rebuilt after the attach process ended.
    private var generations: [String: Int] = [:]
    /// Rebuilds in a row per run, for the backoff. Reset once a surface lived a while.
    @ObservationIgnored private var failures: [String: Int] = [:]
    @ObservationIgnored private var retrying: Set<String> = []
    /// Runs of sessions that haven't ended; nil until the first `liveRunsChanged`.
    @ObservationIgnored private var liveRuns: Set<String>?

    private init() {
        surfaces.isWanted = { [unowned self] key in self.isLive(key: key) }
        TerminalStyleTheme.install()
    }

    /// A hidden surface is kept only while its run is live: an ended session's last screen is rebuilt
    /// from the daemon if it's opened again, and a removed or restarted session's is freed at once.
    private func isLive(key: String) -> Bool {
        guard let liveRuns else { return true }
        return TerminalSurfaceCache.key(key, isIn: liveRuns)
    }

    /// The sessions' runs changed (a session started, ended, restarted or went away). `live` are the
    /// runs of sessions that haven't ended, `all` every session's current run.
    func runsChanged(live: Set<String>, all: Set<String>) {
        guard live != liveRuns else { return }
        liveRuns = live
        surfaces.releaseUnwanted()
        // Re-attach bookkeeping for runs that no longer exist. An ended run keeps its generation, so
        // the terminal on screen keeps its key (and its last screen).
        for run in generations.keys where !all.contains(run) { generations[run] = nil }
        for run in failures.keys where !live.contains(run) { failures[run] = nil }
    }

    /// The cache key for a session's current run.
    func key(runKey: String) -> String {
        TerminalSurfaceCache.key(run: runKey, generation: generations[runKey] ?? 0)
    }

    func requestFocus() { focusRequest &+= 1 }

    /// Pastes `text` into the terminal of the session's run `runKey`. False when it has none yet.
    func paste(_ text: String, runKey: String) -> Bool {
        surfaces.paste(text, key: key(runKey: runKey))
    }

    /// The attach process under `key` ended. While `stillRunning()` holds after a short backoff, the
    /// dead surface is freed and the next view of `runKey` builds a new one. An ended session keeps
    /// its last screen.
    func attachEnded(runKey: String, key: String, stillRunning: @escaping @MainActor () -> Bool) {
        guard !retrying.contains(key) else { return }
        if let age = surfaces.age(of: key), age > .seconds(30) { failures[runKey] = 0 }
        let attempt = failures[runKey, default: 0]
        failures[runKey] = attempt + 1
        retrying.insert(key)
        Task { [weak self] in
            try? await Task.sleep(for: TerminalSurfaceCache.retryDelay(attempt: attempt))
            guard let self else { return }
            self.retrying.remove(key)
            guard stillRunning(), self.key(runKey: runKey) == key else { return }
            self.generations[runKey, default: 0] += 1
            self.surfaces.discard(key)
        }
    }
}
