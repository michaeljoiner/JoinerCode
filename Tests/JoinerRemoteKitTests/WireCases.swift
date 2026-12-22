import JoinerProtocol
import JoinerRemoteKit

// One name per case of each wire enum, mapped by switches with no default: adding a case to `Command`,
// `ServerEvent` or `RemoteMessage` breaks this file until the case is listed here, and then
// `FixtureTests.testEveryCaseHasALine` fails until `WireFixtures` has a sample for it.

enum CommandCase: String, CaseIterable {
    case hello, upsertProject, removeProject, listFolders, addProject, backgroundWork
    case upsertAccount, removeAccount, newSession, stopSession, removeSession, renameSession
    case setSessionAutoTitle, resumeSession, restartSession, setSessionModel, createPairingOffer, confirmPairing
    case listDevices, revokeDevice, setDeviceReadOnly, remoteNetworkStatus, setVisibility, sendInput
    case answer, resize, checkHarnessUpdates, updateHarness, harnessReleaseNotes, setHarnessAutoUpdate
    case setHarnessLaunchDefaults, setAdmissionPolicy, heavyJobAction, callTool, toolResponse, upsertTask
    case removeTask, resolveProposal, editProposal, listChanges, fileDiff, sendReview
    case prAction, sessionAction, message, instructionStack, lintInstructions, applyLintFix
    case sideQuestion, writeInstructionFile, instructionHistory, readableTurns, subagentTurns, readableImage
    case readFile, listAgentFiles, uploadAttachment, listTranscripts, transcriptTurns, openTranscript, transcriptCheckpoints
    case rewindTranscript, usageReport, searchConversation, buildHosts, upsertBuildHost, removeBuildHost
    case testBuildHost, generateBuildHostKey, remoteJobs, remoteJobLog, watchRemoteJob, cancelRemoteJob
    case setBuildRouting, cleanBuildHostMirrors
    case interruptSession, messageWithMode, editQueuedMessage, handoffSession, listCheckpoints, checkpointDiff
    case restoreCheckpoint, startTournament, telemetryReport, listTournaments, mergeTournamentWinner
    case setPermissionMode, forkFromCheckpoint, backgroundTaskOutput
    case listPages, readPage, removePage
    case resolveLink, listLinks, listLinkedFolder, readLinked

    init(_ value: Command) {
        switch value {
        case .hello: self = .hello
        case .upsertProject: self = .upsertProject
        case .removeProject: self = .removeProject
        case .listFolders: self = .listFolders
        case .addProject: self = .addProject
        case .backgroundWork: self = .backgroundWork
        case .upsertAccount: self = .upsertAccount
        case .removeAccount: self = .removeAccount
        case .newSession: self = .newSession
        case .stopSession: self = .stopSession
        case .removeSession: self = .removeSession
        case .renameSession: self = .renameSession
        case .setSessionAutoTitle: self = .setSessionAutoTitle
        case .resumeSession: self = .resumeSession
        case .restartSession: self = .restartSession
        case .setSessionModel: self = .setSessionModel
        case .createPairingOffer: self = .createPairingOffer
        case .confirmPairing: self = .confirmPairing
        case .listDevices: self = .listDevices
        case .revokeDevice: self = .revokeDevice
        case .setDeviceReadOnly: self = .setDeviceReadOnly
        case .remoteNetworkStatus: self = .remoteNetworkStatus
        case .setVisibility: self = .setVisibility
        case .sendInput: self = .sendInput
        case .answer: self = .answer
        case .resize: self = .resize
        case .checkHarnessUpdates: self = .checkHarnessUpdates
        case .updateHarness: self = .updateHarness
        case .harnessReleaseNotes: self = .harnessReleaseNotes
        case .setHarnessAutoUpdate: self = .setHarnessAutoUpdate
        case .setHarnessLaunchDefaults: self = .setHarnessLaunchDefaults
        case .setAdmissionPolicy: self = .setAdmissionPolicy
        case .heavyJobAction: self = .heavyJobAction
        case .callTool: self = .callTool
        case .toolResponse: self = .toolResponse
        case .upsertTask: self = .upsertTask
        case .removeTask: self = .removeTask
        case .resolveProposal: self = .resolveProposal
        case .editProposal: self = .editProposal
        case .listChanges: self = .listChanges
        case .fileDiff: self = .fileDiff
        case .sendReview: self = .sendReview
        case .prAction: self = .prAction
        case .sessionAction: self = .sessionAction
        case .message: self = .message
        case .instructionStack: self = .instructionStack
        case .lintInstructions: self = .lintInstructions
        case .applyLintFix: self = .applyLintFix
        case .sideQuestion: self = .sideQuestion
        case .writeInstructionFile: self = .writeInstructionFile
        case .instructionHistory: self = .instructionHistory
        case .readableTurns: self = .readableTurns
        case .subagentTurns: self = .subagentTurns
        case .readableImage: self = .readableImage
        case .readFile: self = .readFile
        case .listAgentFiles: self = .listAgentFiles
        case .listPages: self = .listPages
        case .readPage: self = .readPage
        case .resolveLink: self = .resolveLink
        case .listLinks: self = .listLinks
        case .listLinkedFolder: self = .listLinkedFolder
        case .readLinked: self = .readLinked
        case .removePage: self = .removePage
        case .uploadAttachment: self = .uploadAttachment
        case .listTranscripts: self = .listTranscripts
        case .transcriptTurns: self = .transcriptTurns
        case .openTranscript: self = .openTranscript
        case .transcriptCheckpoints: self = .transcriptCheckpoints
        case .rewindTranscript: self = .rewindTranscript
        case .usageReport: self = .usageReport
        case .searchConversation: self = .searchConversation
        case .buildHosts: self = .buildHosts
        case .upsertBuildHost: self = .upsertBuildHost
        case .removeBuildHost: self = .removeBuildHost
        case .testBuildHost: self = .testBuildHost
        case .generateBuildHostKey: self = .generateBuildHostKey
        case .remoteJobs: self = .remoteJobs
        case .remoteJobLog: self = .remoteJobLog
        case .watchRemoteJob: self = .watchRemoteJob
        case .cancelRemoteJob: self = .cancelRemoteJob
        case .setBuildRouting: self = .setBuildRouting
        case .cleanBuildHostMirrors: self = .cleanBuildHostMirrors
        case .interruptSession: self = .interruptSession
        case .messageWithMode: self = .messageWithMode
        case .editQueuedMessage: self = .editQueuedMessage
        case .handoffSession: self = .handoffSession
        case .listCheckpoints: self = .listCheckpoints
        case .checkpointDiff: self = .checkpointDiff
        case .restoreCheckpoint: self = .restoreCheckpoint
        case .startTournament: self = .startTournament
        case .telemetryReport: self = .telemetryReport
        case .listTournaments: self = .listTournaments
        case .mergeTournamentWinner: self = .mergeTournamentWinner
        case .setPermissionMode: self = .setPermissionMode
        case .forkFromCheckpoint: self = .forkFromCheckpoint
        case .backgroundTaskOutput: self = .backgroundTaskOutput
        }
    }
}

enum EventCase: String, CaseIterable {
    case welcome, snapshot, projectUpserted, projectRemoved, accountUpserted, accountRemoved
    case sessionUpserted, sessionRemoved, attentionRaised, attentionResolved, harnesses, system
    case policy, output, reply, toolRequest, toolResult, taskUpserted
    case taskRemoved, claims, proposalUpserted, proposalRemoved, devices, pairingRequest
    case pairingResolved, remoteNetwork, turnsChanged, subagents, subagentTurnsChanged, localNetwork
    case daemonAccess, messageDelivery, turnMarker, agentNotification, buildHosts, remoteJobUpserted
    case remoteJobOutput, readerDelta, tournamentUpdated, pageUpserted, pageRemoved, remoteSims

    init(_ value: ServerEvent) {
        switch value {
        case .welcome: self = .welcome
        case .snapshot: self = .snapshot
        case .projectUpserted: self = .projectUpserted
        case .projectRemoved: self = .projectRemoved
        case .accountUpserted: self = .accountUpserted
        case .accountRemoved: self = .accountRemoved
        case .sessionUpserted: self = .sessionUpserted
        case .sessionRemoved: self = .sessionRemoved
        case .attentionRaised: self = .attentionRaised
        case .attentionResolved: self = .attentionResolved
        case .harnesses: self = .harnesses
        case .system: self = .system
        case .policy: self = .policy
        case .output: self = .output
        case .reply: self = .reply
        case .toolRequest: self = .toolRequest
        case .toolResult: self = .toolResult
        case .taskUpserted: self = .taskUpserted
        case .taskRemoved: self = .taskRemoved
        case .claims: self = .claims
        case .proposalUpserted: self = .proposalUpserted
        case .proposalRemoved: self = .proposalRemoved
        case .devices: self = .devices
        case .pairingRequest: self = .pairingRequest
        case .pairingResolved: self = .pairingResolved
        case .remoteNetwork: self = .remoteNetwork
        case .turnsChanged: self = .turnsChanged
        case .subagents: self = .subagents
        case .subagentTurnsChanged: self = .subagentTurnsChanged
        case .localNetwork: self = .localNetwork
        case .daemonAccess: self = .daemonAccess
        case .messageDelivery: self = .messageDelivery
        case .turnMarker: self = .turnMarker
        case .agentNotification: self = .agentNotification
        case .buildHosts: self = .buildHosts
        case .remoteJobUpserted: self = .remoteJobUpserted
        case .remoteJobOutput: self = .remoteJobOutput
        case .readerDelta: self = .readerDelta
        case .tournamentUpdated: self = .tournamentUpdated
        case .pageUpserted: self = .pageUpserted
        case .pageRemoved: self = .pageRemoved
        case .remoteSims: self = .remoteSims
        }
    }
}

enum RemoteCase: String, CaseIterable {
    case hello, welcome, event, command, attach, detach
    case attachFailed, registerPush, pushRegistered, ping, pong, pairingProof
    case pairingAccepted, pairingRejected, error

    init(_ value: RemoteMessage) {
        switch value {
        case .hello: self = .hello
        case .welcome: self = .welcome
        case .event: self = .event
        case .command: self = .command
        case .attach: self = .attach
        case .detach: self = .detach
        case .attachFailed: self = .attachFailed
        case .registerPush: self = .registerPush
        case .pushRegistered: self = .pushRegistered
        case .ping: self = .ping
        case .pong: self = .pong
        case .pairingProof: self = .pairingProof
        case .pairingAccepted: self = .pairingAccepted
        case .pairingRejected: self = .pairingRejected
        case .error: self = .error
        }
    }
}
