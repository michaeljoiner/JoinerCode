import Foundation
import Synchronization
import JoinerProtocol
import JoinerDaemonKit
import JoinerBrowser
import JoinerAppDev

/// Late-bound reference to the daemon. Adapters are built before the `Daemon` (it takes them in its
/// initializer) but need to call back into it (event streams pushing outcomes, update guards).
public final class DaemonHandle: Sendable {
    private let box = Mutex<Daemon?>(nil)

    public init() {}

    public func bind(_ daemon: Daemon) {
        box.withLock { $0 = daemon }
        SessionNames.install { [weak daemon] id in daemon?.sessionLabel(id) }
        SubagentLoad.install { [weak daemon] in daemon?.runningSubagents() ?? [] }
        SessionMessages.install { [weak daemon] id, text in daemon?.deliverSystemMessage(text, to: id) }
        SessionMessages.installCoordinatorCopy { [weak daemon] id, text in daemon?.deliverToCoordinator(about: id, text) }
        ProofPages.install { [weak daemon] id, title, summary, pictures in
            await daemon?.savePictures(title: title, summary: summary, pictures: pictures, for: id)
        }
        // Computer use asks the owner on the agent's card and shows who controls which app.
        let host = ComputerUseWiring.host(daemon: { [weak self] in self?.box.withLock { $0 } },
                                          label: { [weak self] id in self?.sessionLabel(id) })
        Task { await CUEngine.shared.setHost(host) }
    }

    /// The workspace service the daemon is built with (git worktrees, PR/CI, instruction files).
    public static func makeWorkspace() -> any WorkspaceService { WorkspaceFactory.make() }

    /// "<agent title> (<project name>)" for a session id, nil when unknown.
    public func sessionLabel(_ id: SessionID) -> String? { box.withLock { $0 }?.sessionLabel(id) }

    /// The session's working directory, so app dev tools default to the agent's project.
    public func sessionDirectory(_ id: SessionID) -> String? { box.withLock { $0 }?.sessionDirectory(id) }

    /// OpenCode's messages changed; readers refetch (coalesced in the daemon).
    public func readableTurnsChanged(_ id: SessionID) { box.withLock { $0 }?.readableTurnsChanged(id) }

    public func apply(outcome: JoinerDaemonKit.HookOutcome, to sessionID: SessionID) {
        box.withLock { $0 }?.apply(outcome: outcome, to: sessionID)
    }

    public func runningSessionCount(harnessID: HarnessID) -> Int {
        box.withLock { $0 }?.runningSessionCount(harnessID: harnessID) ?? 0
    }

    /// The MCP token for a session (`JOINER_SESSION_TOKEN`); nil before the daemon is bound.
    public func sessionToken(for id: SessionID) -> String? { box.withLock { $0 }?.sessionToken(for: id) }

    /// Where Claude posts its HTTP hooks (nil unless the daemon runs with `JOINER_HTTP_HOOKS=1`).
    public var httpHookEndpoint: HTTPHookEndpoint? { box.withLock { $0 }?.httpHookEndpoint }

    public func publishHarnesses(_ infos: [HarnessInfo]) {
        box.withLock { $0 }?.setHarnessInfos(infos)
    }

    /// Browser wiring for daemon start, run off the daemon queue: an agent's `allow_origin` asks the
    /// owner on its session's card (no daemon bound, or no answer, is a no), and dev servers a previous
    /// daemon left running are stopped.
    public func startBrowserServices() {
        Task.detached(priority: .utility) { [self] in
            await BrowserEngine.shared.setOriginApprover { [self] session, origins in
                guard let daemon = box.withLock({ $0 }) else { return false }
                return await daemon.approveBrowserOrigins(sessionID: session, origins: origins)
            }
            await DevServerManager.shared.reapOrphans()
        }
    }
}
