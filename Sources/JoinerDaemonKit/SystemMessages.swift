import Foundation
import JoinerProtocol

extension Daemon {
    /// A message from JoinerCode itself to one session (the build slot is yours now), by the same route as
    /// peer messages and digests (`deliverMessage`): Claude's inbox when it can take one, else typed when
    /// idle or handed over on the next hook. Safe to call from any thread.
    public func deliverSystemMessage(_ text: String, to sessionID: SessionID) {
        queue.async { _ = self.deliverMessage(text, to: sessionID, fromPeer: nil, viaInbox: true) }
    }

    /// A copy for the coordinator of the session's project, when the session is a worker under one: the
    /// coordinator plans around the build queue too (on Nov 25 one kept saying another project's build
    /// held the slot long after it ended).
    public func deliverToCoordinator(about sessionID: SessionID, _ text: String) {
        queue.async {
            guard let s = self.sessions[sessionID], !s.isCoordinator,
                  let c = self.coordinatorSession(in: s.projectID), c.id != sessionID else { return }
            let who = "\(s.title) (\(self.projects[s.projectID]?.name ?? "unknown project"))"
            _ = self.deliverMessage("Build queue, for \(who): \(text)", to: c.id, fromPeer: nil, viaInbox: true)
        }
    }
}
