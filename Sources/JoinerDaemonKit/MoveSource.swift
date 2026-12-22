import Foundation
import JoinerProtocol
import Synchronization

/// What the tool layer needs from the daemon to move an agent to another computer (`agent_move`): where its
/// work and conversation are, and a way to stop it. The daemon installs it with the build computer hooks.
public enum AgentMoveHub {
    public struct Source: Sendable {
        public var title: String
        public var cwd: String
        public var conversationID: String
        public var transcriptPath: String
        /// In the middle of a turn.
        public var working: Bool
    }
    public enum Answer: Sendable { case source(Source), no(String) }

    struct Hooks: Sendable {
        var source: @Sendable (SessionID) async -> Answer
        var stop: @Sendable (SessionID) async -> Bool
    }
    private static let hooks = Mutex<Hooks?>(nil)
    static func install(_ h: Hooks?) { hooks.withLock { $0 = h } }

    public static func source(_ id: SessionID) async -> Answer {
        guard let h = hooks.withLock({ $0 }) else { return .no("Moving agents needs the JoinerCode daemon.") }
        return await h.source(id)
    }
    /// Stops the agent's process as the Stop button does and waits for it to end. False when it is still running.
    public static func stop(_ id: SessionID) async -> Bool {
        guard let h = hooks.withLock({ $0 }) else { return false }
        return await h.stop(id)
    }
}

extension Daemon {
    func installMoveHooks() {
        AgentMoveHub.install(.init(
            source: { [weak self] id in
                guard let self else { return .no("The daemon is stopping.") }
                return await self.onQueue { self.moveSource(id) }
            },
            stop: { [weak self] id in
                guard let self else { return false }
                return await self.stopForMove(id)
            }))
    }

    func moveSource(_ id: SessionID) -> AgentMoveHub.Answer {
        guard let s = sessions[id] else { return .no("No agent \(id).") }
        guard ReadableHarness(s.harnessID) == .claude else { return .no("Only Claude Code agents can be moved.") }
        guard !s.isCoordinator else { return .no("A coordinator stays with its team; move a worker or a single agent.") }
        guard projects[s.projectID]?.isGeneral != true else { return .no("An agent in General has no project to move.") }
        guard let cid = status.conversationIDs[s.id],
              let path = Self.claudeTranscriptPath(configDir: claudeConfigDir(s), cwd: s.cwd, conversationID: cid) else {
            return .no("\(s.title) has no conversation yet.")
        }
        let running = live[s.id].map { !$0.exited } ?? false
        return .source(.init(title: s.title, cwd: s.cwd, conversationID: cid, transcriptPath: path,
                             working: running && [.working, .needsInput, .starting, .waitingForResources].contains(s.state)))
    }

    func stopForMove(_ id: SessionID) async -> Bool {
        await onQueue { [self] in
            if let l = live[id], !l.exited { l.stopRequested = true; terminate(l) }
            chatStop(id)
        }
        // `terminate` follows up with SIGKILL, so this ends within seconds.
        for _ in 0..<100 {
            if await onQueue({ [self] in live[id]?.exited ?? true }) { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }
}
