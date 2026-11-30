import Foundation
import JoinerProtocol
import Synchronization

/// The seam between the daemon and the build computer subsystem. `JoinerDaemonKit` can't import the SSH
/// code, so the tool layer registers a `BuildComputeProvider` here and the daemon registers where changes
/// go and how to look up a session's routing. Either side can arrive first.
public enum ComputeHub {
    private struct State {
        var provider: (any BuildComputeProvider)?
        var sink: BuildComputeObserver?
        var context: (@Sendable (SessionID) -> SessionContext?)?
    }
    private static let state = Mutex(State())

    public static var provider: (any BuildComputeProvider)? { state.withLock { $0.provider } }

    public static func install(_ p: (any BuildComputeProvider)?) {
        state.withLock { $0.provider = p }
        p?.observe(BuildComputeObserver(
            hostsChanged: { h in state.withLock { $0.sink }?.hostsChanged(h) },
            jobChanged: { j in state.withLock { $0.sink }?.jobChanged(j) },
            jobOutput: { id, d in state.withLock { $0.sink }?.jobOutput(id, d) }))
    }

    /// The daemon's side: where hosts, job changes and output go.
    static func setSink(_ s: BuildComputeObserver?) { state.withLock { $0.sink = s } }
    static func setContextLookup(_ f: (@Sendable (SessionID) -> SessionContext?)?) { state.withLock { $0.context = f } }

    /// What a remote job records about the session that started it.
    public struct SessionContext: Sendable {
        public var projectID: ProjectID
        public var title: String
        public var routing: BuildRouting?
    }

    public static func context(forSession id: SessionID) -> SessionContext? { state.withLock { $0.context }?(id) }

    /// How the project this session belongs to routes builds. `BuildRouting.default` when it has no
    /// setting or the session is unknown.
    public static func routing(forSession id: SessionID) -> BuildRouting {
        context(forSession: id)?.routing ?? .default
    }
}
