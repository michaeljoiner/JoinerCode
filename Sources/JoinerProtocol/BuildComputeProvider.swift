import Foundation

/// What the daemon needs from the build computer subsystem (`JoinerAppDev.BuildCompute`), so
/// `JoinerDaemonKit` can answer the build commands without depending on the SSH code.
///
/// `snapshot()` is synchronous and never touches the network: it is what `FullState` carries. The async
/// calls may reach out over SSH.
public protocol BuildComputeProvider: Sendable {
    /// Saved hosts with the last health result each, and recent jobs (newest first). No I/O beyond a
    /// small file read.
    func snapshot() -> (hosts: [BuildHostState], jobs: [RemoteJob])
    /// Probes hosts that have no fresh result (all of them when `refresh`) and returns the states.
    func hostStates(refresh: Bool) async -> [BuildHostState]
    func upsert(_ host: BuildHost) async throws
    func remove(name: String) async throws
    func test(name: String) async -> [BuildHostCheckStep]
    func generateKey() async throws -> BuildHostKey
    func jobs(limit: Int?) -> [RemoteJob]
    /// Log text from `fromByte`, or nil for an unknown job.
    func log(jobID: String, fromByte: Int) -> RemoteJobLogChunk?
    /// True when the job was running or waiting and is now being stopped.
    func cancel(jobID: String) -> Bool
    /// Deletes the project mirrors on a host; returns a sentence about what was freed.
    func cleanMirrors(name: String) async throws -> String
    /// Where changes go: the daemon broadcasts them. Replaces any earlier observer.
    func observe(_ observer: BuildComputeObserver?)
}

/// Callbacks from a `BuildComputeProvider`. Called on arbitrary threads.
public struct BuildComputeObserver: Sendable {
    public var hostsChanged: @Sendable ([BuildHostState]) -> Void
    public var jobChanged: @Sendable (RemoteJob) -> Void
    /// Raw output of a job, as it arrives.
    public var jobOutput: @Sendable (String, Data) -> Void

    public init(hostsChanged: @escaping @Sendable ([BuildHostState]) -> Void,
                jobChanged: @escaping @Sendable (RemoteJob) -> Void,
                jobOutput: @escaping @Sendable (String, Data) -> Void) {
        self.hostsChanged = hostsChanged; self.jobChanged = jobChanged; self.jobOutput = jobOutput
    }
}
