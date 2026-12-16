import Foundation
import JoinerProtocol

/// What the daemon needs from the workspace for per-turn checkpoints. The workspace adapter conforms in
/// JoinerIntegration; a workspace that doesn't (the default stub, test fakes) gets a plain "not supported" reply.
public protocol CheckpointWorkspace: WorkspaceService {
    /// This session's checkpoints, oldest first, with diff stats.
    func turnCheckpoints(cwd: String, sessionID: SessionID) async throws -> [TurnCheckpointSummary]
    /// `fromRef` is a checkpoint ref or `HEAD`; a nil `toRef` means the working tree right now.
    func checkpointDiff(cwd: String, sessionID: SessionID, fromRef: String, toRef: String?) async throws -> CheckpointDiffReply
    /// Puts the files back at the checkpoint. Throws before touching anything when `conversationRollbackSupported` is false.
    /// Returns how many files created after the checkpoint were removed.
    func restoreTurnCheckpoint(cwd: String, sessionID: SessionID, refName: String,
                               conversationRollbackSupported: Bool) async throws -> Int
}

extension Daemon {
    /// Why a rewind can't happen for this session, or nil when it can. Checked before any file is touched.
    static func checkpointRestoreRefusal(for session: Session) -> String? {
        if session.state == .exited { return "This session has ended, so there is no conversation to rewind." }
        guard session.driverCapabilities?.resume == true else {
            return "This agent can't roll its conversation back, so JoinerCode won't rewind the files and leave the two out of sync."
        }
        return nil
    }

    /// What the agent is told after its files were put back, so its next step starts from what is on disk.
    static func checkpointRewindMessage(turn: Int, removedFiles: Int) -> String {
        var text = "JoinerCode rewound your files to the state after turn \(turn). Edits you made after that turn are gone"
        if removedFiles > 0 { text += ", and \(removedFiles) file\(removedFiles == 1 ? "" : "s") you created since then \(removedFiles == 1 ? "was" : "were") removed" }
        return text + ". Read the files again before you continue."
    }

    /// listCheckpoints, checkpointDiff and restoreCheckpoint. Git work runs off the daemon queue.
    func handleCheckpointCommand(_ c: Connection, _ rid: String, _ command: Command) {
        let sid: SessionID
        switch command {
        case .listCheckpoints(let id): sid = id
        case .checkpointDiff(let id, _, _): sid = id
        case .restoreCheckpoint(let id, _): sid = id
        default:
            reply(c, rid, false, "This daemon doesn't support that yet.")
            return
        }
        guard let session = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        guard let ws = workspace as? any CheckpointWorkspace else {
            reply(c, rid, false, "Checkpoints are not available in this daemon.")
            return
        }
        let cwd = session.cwd

        // The refusal comes first: nothing below runs, and no file is touched, when it applies.
        if case .restoreCheckpoint = command, let why = Self.checkpointRestoreRefusal(for: session) {
            reply(c, rid, false, why)
            return
        }
        let canRollBack = session.driverCapabilities?.resume == true

        Task { [self] in
            do {
                let json: String
                switch command {
                case .listCheckpoints:
                    json = try Self.encodeCheckpointPayload(try await ws.turnCheckpoints(cwd: cwd, sessionID: sid))
                case .checkpointDiff(_, let from, let to):
                    json = try Self.encodeCheckpointPayload(try await ws.checkpointDiff(cwd: cwd, sessionID: sid, fromRef: from, toRef: to))
                case .restoreCheckpoint(_, let ref):
                    let all = try await ws.turnCheckpoints(cwd: cwd, sessionID: sid)
                    guard let cp = all.first(where: { $0.refName == ref }) else {
                        throw CheckpointCommandError("No such checkpoint for this session. It may have been cleaned up.")
                    }
                    let removed = try await ws.restoreTurnCheckpoint(cwd: cwd, sessionID: sid, refName: ref,
                                                                     conversationRollbackSupported: canRollBack)
                    // The conversation itself can't be cut back, so the agent is told what happened to its files.
                    let told = queue.sync {
                        self.deliverMessage(Self.checkpointRewindMessage(turn: cp.turn, removedFiles: removed), to: sid,
                                            fromPeer: nil, fromOwner: true).isSuccess
                    }
                    let note = told
                        ? "The agent was told its files are back at turn \(cp.turn)."
                        : "Files are back at turn \(cp.turn). The agent could not be told right now."
                    json = try Self.encodeCheckpointPayload(CheckpointRestoreResult(filesRestored: true, conversationRolledBack: false, note: note))
                default:
                    throw CheckpointCommandError("This daemon doesn't support that yet.")
                }
                queue.async { self.reply(c, rid, true, payload: json) }
            } catch {
                let message = (error as? CheckpointCommandError)?.message ?? "\(error)"
                queue.async { self.reply(c, rid, false, message) }
            }
        }
    }

    static func encodeCheckpointPayload<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JoinerWire.encoder.encode(value), as: UTF8.self)
    }
}

struct CheckpointCommandError: Error { let message: String; init(_ m: String) { message = m } }
