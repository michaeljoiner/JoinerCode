import Foundation
import JoinerProtocol

/// What a paired phone may ask the daemon to do. Everything else is refused before it is forwarded.
enum AllowList {
    enum Verdict: Equatable {
        case forward
        /// Answered by the gateway itself.
        case local
        /// The phone unpairs itself: answered by the gateway, then the device is revoked.
        case revokeSelf
        case refuse(String)
    }

    /// - Parameter deviceID: the calling phone's own device id. Only that id may be revoked from a
    ///   phone (unpairing itself, allowed even when read-only); nil means "revoke all" and is refused.
    static func evaluate(_ command: Command, readOnly: Bool, deviceID: DeviceID? = nil) -> Verdict {
        switch command {
        case .hello:
            return .local
        case .revokeDevice(let id):
            guard let id, let deviceID, id == deviceID else { return .refuse("not allowed from a phone") }
            return .revokeSelf
        case .listChanges, .readableTurns, .subagentTurns, .readableImage, .listFolders, .readFile, .listAgentFiles,
             .listPages, .readPage:
            return .forward
        case .resolveLink, .listLinks, .listLinkedFolder:
            return .forward
        case .readLinked(_, let request):
            // Files are reads. Fetching from a server on the computer can do more than read, whatever the method.
            return readOnly && !request.address.lowercased().hasPrefix("file:") ? .refuse("this device is read-only") : .forward
        case .removePage:
            // The saved copy only; the file it came from stays.
            return readOnly ? .refuse("this device is read-only") : .forward
        case .listCheckpoints, .checkpointDiff:
            // Reads of a session's saved file states, like `.listChanges`.
            return .forward
        case .interruptSession, .messageWithMode, .editQueuedMessage, .handoffSession, .restoreCheckpoint, .startTournament:
            // Reader v2: stop a turn, send or edit a queued message, move between chat and terminal, put
            // files back at a checkpoint, start a Best-of-N run. All change state, so never read-only.
            return readOnly ? .refuse("this device is read-only") : .forward
        case .telemetryReport, .listTournaments, .backgroundTaskOutput:
            // Reads: figures, recent runs, the end of a background task's output.
            return .forward
        case .mergeTournamentWinner, .setPermissionMode, .forkFromCheckpoint:
            return readOnly ? .refuse("this device is read-only") : .forward
        case .addProject:
            return readOnly ? .refuse("this device is read-only") : .forward
        case .answer, .message, .newSession, .stopSession, .resumeSession, .restartSession, .setSessionModel, .removeSession,
             .renameSession, .setSessionAutoTitle, .resolveProposal, .upsertTask, .checkHarnessUpdates:
            return readOnly ? .refuse("this device is read-only") : .forward
        case .sendInput:
            // Keys typed on the phone's terminal, a few bytes at a time. Never a read: typing twice is
            // not the same as typing once, so a repeated request id is answered from memory and the
            // keys are not sent again (`isRead`).
            return readOnly ? .refuse("this device is read-only") : .forward
        case .uploadAttachment:
            // Saved under the Mac's attachments folder only, with a name the daemon picks.
            return readOnly ? .refuse("this device is read-only") : .forward
        case .writeInstructionFile:
            // The only file a phone may write. The daemon takes instruction file names only
            // (CLAUDE.md, AGENTS.md, .claude/rules/*.md, ...) inside the project or a config dir.
            return readOnly ? .refuse("this device is read-only") : .forward
        case .buildHosts, .remoteJobs, .remoteJobLog, .watchRemoteJob:
            // Build computers and their jobs, to watch from the phone.
            return .forward
        case .cancelRemoteJob:
            return readOnly ? .refuse("this device is read-only") : .forward
        case .upsertBuildHost, .removeBuildHost, .testBuildHost, .generateBuildHostKey, .setBuildRouting, .cleanBuildHostMirrors:
            // Hosts, keys and routing are set up on the computer itself.
            return .refuse("not allowed from a phone")
        case .sessionAction(_, let action):
            switch action {
            case .compact, .fork, .handOff: return readOnly ? .refuse("this device is read-only") : .forward
            case .clear: return .refuse("not allowed from a phone")
            }
        default:
            return .refuse("not allowed from a phone")
        }
    }

    /// Reads that change nothing, so a repeated request id may simply run again (their replies can
    /// be large, and are not kept for replay).
    static func isRead(_ command: Command) -> Bool {
        switch command {
        case .hello, .listChanges, .readableTurns, .subagentTurns, .readableImage, .listFolders, .readFile, .listAgentFiles,
             .listPages, .readPage, .resolveLink, .listLinks, .listLinkedFolder, .readLinked,
             .buildHosts, .remoteJobs, .remoteJobLog, .watchRemoteJob,
             .listCheckpoints, .checkpointDiff, .telemetryReport, .listTournaments, .backgroundTaskOutput: true
        default: false
        }
    }

    /// Case name only, for the log. Never includes arguments. Terminal keys come in bursts, one
    /// command per key, so they skip the reflection.
    static func name(_ command: Command) -> String {
        if case .sendInput = command { return "sendInput" }
        return Mirror(reflecting: command).children.first?.label ?? "\(command)"
    }

    /// True for events the phone must never see.
    static func hidden(_ event: ServerEvent) -> Bool {
        switch event {
        case .toolRequest, .toolResult, .devices, .pairingRequest, .pairingResolved, .remoteNetwork, .localNetwork, .welcome, .output, .reply, .remoteJobOutput, .remoteSims:
            return true
        default:
            return false
        }
    }

    /// Strips local config paths from what the phone gets.
    static func sanitize(_ event: ServerEvent) -> ServerEvent {
        switch event {
        case .accountUpserted(var a):
            a.configDir = nil
            return .accountUpserted(a)
        case .snapshot(var s):
            s.accounts = s.accounts.map { var a = $0; a.configDir = nil; return a }
            s.buildHosts = s.buildHosts.map(withoutKeyPaths)
            slim(&s)
            return .snapshot(s)
        case .taskUpserted(let t):
            return .taskUpserted(slim(t))
        case .buildHosts(let hosts):
            return .buildHosts(hosts: withoutKeyPaths(hosts))
        default:
            return event
        }
    }

    /// Leaves out of a phone's snapshot what no phone screen shows: closed proposals, finished tasks no
    /// agent points at, and the long task texts. On a busy Mac those were most of its 4 MB, sent on
    /// every fresh connection, with the thread the owner tapped waiting behind them.
    private static func slim(_ s: inout FullState) {
        let used = Set(s.sessions.compactMap(\.taskID))
        s.tasks = s.tasks?.filter { $0.status != .done || used.contains($0.id) }.map(slim)
        s.proposals = s.proposals?.filter { $0.state == .open }
    }

    /// A task as phones show it: title, status, the worker's note and the checks.
    private static func slim(_ t: BoardTask) -> BoardTask {
        var t = t
        t.body = ""
        t.handoff = nil
        return t
    }

    /// Build computers without the path of this computer's SSH key.
    private static func withoutKeyPaths(_ hosts: [BuildHostState]) -> [BuildHostState] {
        hosts.map { var h = $0; h.host.keyPath = nil; return h }
    }
}
