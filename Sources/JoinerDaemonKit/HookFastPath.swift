import Foundation
import Darwin
import JoinerProtocol

// Hook fast path. Claude runs PostToolUse and UserPromptSubmit synchronously so the daemon can hand
// queued messages to the agent as `additionalContext`; most of the time nothing is queued, and the
// agent's tool call waited on a daemon round trip for an empty answer.
//
// The daemon keeps `<hookFilesDirectory>/<session>/hook-quiet` present only while nothing a hook would
// hand over is queued for that session. `joiner hook ... --dir <session folder>` checks it with one
// `access()`: present, it sends the hook with `"nowait"` and exits without reading an answer; missing,
// it waits for the answer as before. The file is deleted before a message is queued (every queueing
// path calls `hookQueueChanged`), so a hook that starts after the message was queued always asks. A
// hook that saw the file a moment before the message was queued doesn't take it: it stays queued for
// the next hook, or is typed once the agent goes idle. A `nowait` hook never drains the queue.
//
// Coordinators never get the file (a digest joins their turn from inside the hook).
// Fails safe: no file (an older daemon, a session from before, a crash) means the round trip.

extension Daemon {
    static let hookQuietFile = "hook-quiet"

    /// Events whose CLI may skip the answer. PreToolUse never does: its answer is the gate.
    static func hookCanSkipAnswer(_ event: String) -> Bool {
        event == "PostToolUse" || event == "UserPromptSubmit"
    }

    func hookQuietPath(_ sid: SessionID) -> String? {
        guard let dir = config.hookFilesDirectory, !sid.isEmpty, !sid.contains("/"), sid != "..", sid != "." else { return nil }
        return dir.appending(path: sid).appending(path: Self.hookQuietFile).path(percentEncoded: false)
    }

    /// The person's own messages wait to be typed where the harness takes them mid-turn
    /// (`flushDelivery`), so a context hook leaves them queued.
    func contextKeepsUser(_ sid: SessionID) -> Bool {
        sessions[sid].map { Self.typesMidTurn.contains($0.harnessID) && $0.chatMode != true } ?? false
    }

    /// Whether a context hook would hand anything over right now.
    func hookHasContext(_ sid: SessionID) -> Bool {
        guard let items = status.sessions[sid]?.delivery.items, !items.isEmpty else { return false }
        let keepUser = contextKeepsUser(sid)
        return items.contains { !(keepUser && $0.source == .user) }
    }

    /// Brings the session's `hook-quiet` file in line with its queue. Call after anything is queued for
    /// it and after a hook took from the queue. Deleting comes first and costs one `unlink`; the file is
    /// only made again by a hook that found the queue empty.
    func hookQueueChanged(_ sid: SessionID) {
        guard let path = hookQuietPath(sid) else { return }
        // A coordinator always asks: a pending digest joins its own turn from inside the hook
        // (`digestRidesAlong`), which a hook that doesn't wait would miss, and it would be woken later.
        if hookHasContext(sid) || sessions[sid].map({ $0.state == .exited || $0.isCoordinator }) ?? true {
            unlink(path)
        } else if access(path, F_OK) != 0 {
            // Only into a folder that exists: the launcher made it for this session's settings.
            let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 { close(fd) }
        }
    }

    /// The session ended or went away: no hook of it may skip the daemon.
    func hookFilesSessionEnded(_ sid: SessionID) {
        if let path = hookQuietPath(sid) { unlink(path) }
    }
}
