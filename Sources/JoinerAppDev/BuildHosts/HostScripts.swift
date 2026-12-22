import Foundation
import JoinerProtocol

/// The kind of computer a build host is. Decides which scripts run on it and how files get there.
public enum HostOS: String, Sendable, Hashable, CaseIterable {
    case mac, linux, windows

    /// A host saved before `BuildHost.os` existed is a Mac.
    public init(_ host: BuildHost) { self = HostOS(rawValue: host.os ?? "") ?? .mac }

    public var isPOSIX: Bool { self != .windows }
    public var displayName: String {
        switch self { case .mac: "Mac"; case .linux: "Linux PC"; case .windows: "Windows PC" }
    }
}

/// The steps a host script performs. Same names on every OS.
public enum HostRole: String, Sendable {
    case lock, run, prepare, finishSync, extract, pull, probe, clean, prune
    /// Simulators on another Mac (`RemoteSimScripts`).
    case simlist, simhold, simtool, siminstall, simframes
    /// Moving an agent there (`MoveScripts`).
    case moveprep, movein, moveundo
}

/// One call to a host: the command line for ssh, and what goes on stdin before the call's own input.
public struct HostInvocation: Sendable {
    public var commandLine: String
    /// Empty for POSIX hosts. For Windows: the script and the arguments (`WindowsScripts`).
    public var prefix: Data
}

public enum HostScripts {
    public static func invocation(_ os: HostOS, _ role: HostRole, _ args: [String]) -> HostInvocation {
        switch os {
        case .mac:
            return HostInvocation(commandLine: RemoteScripts.commandLine(macScript(role), role: role.rawValue, args), prefix: Data())
        case .linux:
            return HostInvocation(commandLine: LinuxScripts.commandLine(linuxScript(role), role: role.rawValue, args), prefix: Data())
        case .windows:
            return HostInvocation(commandLine: WindowsScripts.commandLine, prefix: WindowsScripts.prefix(role: role.rawValue, args: args))
        }
    }

    static func macScript(_ r: HostRole) -> String {
        switch r {
        case .lock: RemoteScripts.lock
        case .run: RemoteScripts.run
        case .prepare: RemoteScripts.prepare
        case .finishSync: RemoteScripts.finishSync
        case .extract: RemoteScripts.extract
        case .pull: RemoteScripts.pull
        case .probe: RemoteScripts.probe
        case .clean: RemoteScripts.clean
        case .prune: RemoteScripts.prune
        case .simlist: RemoteSimScripts.list
        case .simhold: RemoteSimScripts.hold
        case .simtool: RemoteSimScripts.tool
        case .siminstall: RemoteSimScripts.install
        case .simframes: RemoteSimScripts.frames
        case .moveprep: MoveScripts.prep
        case .movein: MoveScripts.bringIn
        case .moveundo: MoveScripts.undo
        }
    }

    static func linuxScript(_ r: HostRole) -> String {
        switch r {
        case .lock: LinuxScripts.lock
        case .run: LinuxScripts.run
        case .prepare: LinuxScripts.prepare
        case .finishSync: LinuxScripts.finishSync
        case .extract: LinuxScripts.extract
        case .pull: LinuxScripts.pull
        case .probe: LinuxScripts.probe
        case .clean: LinuxScripts.clean
        case .prune: LinuxScripts.prune
        case .simlist, .simhold, .simtool, .siminstall, .simframes: "echo 'joiner remote: simulators need a Mac' >&2; exit 126"
        case .moveprep: MoveScripts.prep
        case .movein: MoveScripts.bringIn
        case .moveundo: MoveScripts.undo
        }
    }

    /// Stdin for a call: the prefix, then `body`.
    public static func input(_ inv: HostInvocation, body: RemoteCommand.Body) -> RemoteCommand.Input {
        if inv.prefix.isEmpty {
            switch body {
            case .hold: return .holdOpen
            case .none: return .none
            case .data(let d): return .data(d)
            case .file(let u): return .scripted(prefix: Data(), body: .file(u))
            }
        }
        return .scripted(prefix: inv.prefix, body: body)
    }
}
