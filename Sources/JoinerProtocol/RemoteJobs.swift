import Foundation

// Remote builds on the wire (docs/compute-hosts.md): build computers with their health, jobs
// sent to them, and how each project routes its builds. The daemon side lives in the remote-builds lane.

/// One build computer as clients see it: its saved settings, the last health check, and the job it is
/// running now.
public struct BuildHostState: Codable, Sendable, Hashable, Identifiable {
    public var host: BuildHost
    /// Nil until it has been checked.
    public var health: BuildHostHealth?
    /// `RemoteJob.id` of the job running there now.
    public var activeJobID: String?

    public var id: String { host.name }

    public init(host: BuildHost, health: BuildHostHealth? = nil, activeJobID: String? = nil) {
        self.host = host; self.health = health; self.activeJobID = activeJobID
    }
}

/// A build or test sent to a build computer.
public struct RemoteJob: Codable, Sendable, Hashable, Identifiable {
    public enum Phase: String, Codable, Sendable, Hashable, CaseIterable {
        case queued, syncing, running, pulling, succeeded, failed, cancelled, timedOut

        /// Succeeded, failed, cancelled or timed out.
        public var isFinished: Bool {
            switch self {
            case .queued, .syncing, .running, .pulling: return false
            case .succeeded, .failed, .cancelled, .timedOut: return true
            }
        }
    }

    public var id: String
    /// `BuildHost.name`.
    public var host: String
    public var projectID: ProjectID?
    public var sessionID: SessionID?
    /// The agent's tab title when the job started, kept so the job reads well after the agent is gone.
    public var sessionTitle: String?
    /// Short name for lists ("xcodebuild test", "cargo build").
    public var label: String
    /// The command line run on the build computer.
    public var command: String
    /// Working folder on this computer; the build computer runs in its mirror of it.
    public var cwd: String
    public var phase: Phase
    public var queuedAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var exitCode: Int?
    /// Files and bytes sent to the mirror before the run.
    public var syncFiles: Int?
    public var syncBytes: UInt64?
    /// Paths brought back after the run (relative to `cwd`).
    public var pulled: [String]
    public var error: String?
    /// The last lines of output, for a list row or a notification.
    public var tail: String?

    public init(id: String, host: String, projectID: ProjectID? = nil, sessionID: SessionID? = nil,
                sessionTitle: String? = nil, label: String, command: String, cwd: String, phase: Phase = .queued,
                queuedAt: Date, startedAt: Date? = nil, endedAt: Date? = nil, exitCode: Int? = nil,
                syncFiles: Int? = nil, syncBytes: UInt64? = nil, pulled: [String] = [], error: String? = nil,
                tail: String? = nil) {
        self.id = id; self.host = host; self.projectID = projectID; self.sessionID = sessionID
        self.sessionTitle = sessionTitle; self.label = label; self.command = command; self.cwd = cwd
        self.phase = phase; self.queuedAt = queuedAt; self.startedAt = startedAt; self.endedAt = endedAt
        self.exitCode = exitCode; self.syncFiles = syncFiles; self.syncBytes = syncBytes; self.pulled = pulled
        self.error = error; self.tail = tail
    }
}

/// How one project's builds pick a computer (`Project.buildRouting`). Nil on a project means `.prefer`.
public struct BuildRouting: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, Hashable, CaseIterable {
        /// Always build here.
        case local
        /// Build here, and offer a build computer when this one is busy.
        case offer
        /// Use a build computer when one is healthy and idle, else build here.
        case prefer
        /// Always use a build computer; wait for one.
        case always
    }

    public var mode: Mode
    /// `BuildHost.name` to use. Nil: any healthy one.
    public var host: String?

    /// `prefer`: once the owner has set up a build computer, agents use it when it's free.
    public static let `default` = BuildRouting(mode: .prefer)

    public init(mode: Mode, host: String? = nil) { self.mode = mode; self.host = host }
}

/// One step of `.testBuildHost` (reach it, log in, find the tools, write to the mirror folder).
public struct BuildHostCheckStep: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var ok: Bool
    public var detail: String?

    public init(id: String, title: String, ok: Bool, detail: String? = nil) {
        self.id = id; self.title = title; self.ok = ok; self.detail = detail
    }
}

/// Reply payload of `.generateBuildHostKey`: where the private key is, and the public key to put on
/// the build computer.
public struct BuildHostKey: Codable, Sendable, Hashable {
    public var keyPath: String
    public var publicKey: String

    public init(keyPath: String, publicKey: String) { self.keyPath = keyPath; self.publicKey = publicKey }
}

/// Reply payload of `.remoteJobLog`: log text from `fromByte` on. Ask again from `nextByte` until `done`.
public struct RemoteJobLogChunk: Codable, Sendable, Hashable {
    public var text: String
    public var nextByte: Int
    /// The job has finished and this chunk reaches the end of its log.
    public var done: Bool

    public init(text: String, nextByte: Int, done: Bool) { self.text = text; self.nextByte = nextByte; self.done = done }
}
