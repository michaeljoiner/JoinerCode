import Foundation
import JoinerProtocol

/// What fork-from-checkpoint needs from the workspace beyond the checkpoints themselves.
public protocol CheckpointForkWorkspace: CheckpointWorkspace {
    /// A new worktree and branch whose files are the checkpoint's. `sessionID` and `refName` name the checkpoint,
    /// `newSessionID` is the session that will run in the worktree.
    func forkWorktree(project: Project, cwd: String, sessionID: SessionID, refName: String,
                      newSessionID: SessionID, title: String) async throws -> WorktreeInfo
}

extension Daemon {
    /// The first message of a forked session. The earlier conversation does not come along.
    static func forkSeedPrompt(turn: Int, parentTitle: String) -> String {
        "This session is a fork of \"\(parentTitle)\" at turn \(turn). The files are exactly as they were after that turn, "
        + "in a new branch of their own. The earlier conversation was not carried over, so read the files before you change anything "
        + "and wait for the next instruction."
    }

    static func forkTitle(parent: String, turn: Int) -> String { "Fork of \(parent), turn \(turn)" }

    /// forkFromCheckpoint: a new worktree and branch from the checkpoint, and a new session there with the
    /// same harness, account, model and mode. Replies `ForkResult` once the session is registered.
    func handleForkFromCheckpoint(_ c: Connection, _ rid: String, _ sessionID: SessionID, _ refName: String) {
        guard let parent = sessions[sessionID] else { reply(c, rid, false, "no such session"); return }
        guard let project = projects[parent.projectID] else { reply(c, rid, false, "no such project"); return }
        guard let ws = workspace as? any CheckpointForkWorkspace else {
            reply(c, rid, false, "Forking is not available in this daemon.")
            return
        }
        let req = NewSessionRequest(projectID: project.id, harnessID: parent.harnessID, accountID: parent.accountID,
                                    title: nil, initialPrompt: nil, useWorktree: true, role: .worker,
                                    model: parent.model, effort: parent.effort,
                                    // The parent's stored mode as is: a fork matches it, a legacy parent follows the policy.
                                    chatMode: parent.chatMode)
        if let problem = validateNewSession(req) { reply(c, rid, false, problem); return }
        let cwd = parent.cwd, parentTitle = parent.title
        Task { [self] in
            let verdict = await governor.admitAgentStart()
            if verdict.level == .hold {
                queue.async { self.reply(c, rid, false, "Held by resource governor: " + verdict.reasons.joined(separator: "; ")) }
                return
            }
            var prep = NewSessionPrep()
            var full = req
            do {
                guard let cp = try await ws.turnCheckpoints(cwd: cwd, sessionID: sessionID).first(where: { $0.refName == refName }) else {
                    throw CheckpointCommandError("No such checkpoint for this session. It may have been cleaned up.")
                }
                let title = Self.forkTitle(parent: parentTitle, turn: cp.turn)
                prep.worktree = try await ws.forkWorktree(project: project, cwd: cwd, sessionID: sessionID, refName: refName,
                                                          newSessionID: prep.id, title: title)
                prep.note = "Forked from \(parentTitle) at turn \(cp.turn)."
                full.title = title
                full.initialPrompt = Self.forkSeedPrompt(turn: cp.turn, parentTitle: parentTitle)
            } catch {
                let message = (error as? CheckpointCommandError)?.message ?? "Could not fork: \(error)"
                queue.async { self.reply(c, rid, false, message) }
                return
            }
            let started = full, ready = prep
            queue.async {
                self.finishNewSession(started, project, verdict, prepared: ready) { result in
                    // Runs on the daemon queue, like `finishNewSession`.
                    switch result {
                    case .success(let id):
                        let json = try? Self.encodeCheckpointPayload(ForkResult(sessionID: id))
                        self.reply(c, rid, json != nil, json == nil ? "could not encode the result" : nil, payload: json)
                    case .failure(let e):
                        self.reply(c, rid, false, e.message)
                    }
                }
            }
        }
    }
}
