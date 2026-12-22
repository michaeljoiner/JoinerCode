import Foundation
import JoinerProtocol

extension Daemon {
    /// Switches a driven session's permission mode: Claude's `set_permission_mode`, Codex's approval policy
    /// (from the next turn), an ACP agent's `session/set_mode`. A mode the agent doesn't have is refused.
    func handlePermissionMode(_ c: Connection, _ rid: String, _ sessionID: SessionID, _ mode: String) {
        guard var s = sessions[sessionID], s.state != .exited else { reply(c, rid, false, "The session is not running."); return }
        guard chat.sessions[sessionID] != nil else {
            reply(c, rid, false, "Permission modes can be switched in chat sessions only."); return
        }
        // Codex's approval modes and OpenCode's agents would loosen what keeps the coordinator read-only.
        if s.isCoordinator, s.harnessID != "claude" {
            reply(c, rid, false, "The coordinator stays read-only, so its mode can't be changed."); return
        }
        do { try chatDrivers.setPermissionMode(mode, for: sessionID) } catch {
            reply(c, rid, false, "\(error)"); return
        }
        s.permissionMode = mode
        commit(s)
        reply(c, rid, true)
    }
}
