import Foundation
@testable import JoinerAppDev

final class FakeRunning: RunningCommand, @unchecked Sendable {
    let pid: Int32 = 4242
    let lock = NSLock()
    var interrupted = false, terminated = false
    var result = CommandResult()
    func interrupt() { lock.lock(); interrupted = true; lock.unlock() }
    func terminate() { lock.lock(); terminated = true; lock.unlock() }
    func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool { true }
    func wait() async -> CommandResult { lock.withLock { result } }
}

final class FakeRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [CommandSpec] = []
    var handler: @Sendable (CommandSpec) -> CommandResult
    var streamLines: [String] = []
    let running = FakeRunning()

    init(_ handler: @escaping @Sendable (CommandSpec) -> CommandResult = { _ in CommandResult() }) { self.handler = handler }

    func run(_ spec: CommandSpec) async throws -> CommandResult {
        lock.withLock { calls.append(spec) }
        return handler(spec)
    }
    func start(_ spec: CommandSpec) async throws -> any RunningCommand {
        lock.withLock { calls.append(spec) }
        // Screenshots run as a started process (see Simctl.capturePNG); the handler writes the file
        // or gives the output the process ends with.
        if spec.arguments.contains("screenshot") {
            let r = handler(spec)
            running.lock.withLock { running.result = r }
        }
        return running
    }
    func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> {
        lock.withLock { calls.append(spec) }
        let lines = streamLines
        return AsyncThrowingStream { c in for l in lines { c.yield(l) }; c.finish() }
    }
    var lastArgs: [String] { calls.last?.arguments ?? [] }
}

actor RecordingGate: DeviceGate {
    var allow: Bool
    private(set) var acquired: [String] = []
    private(set) var released: [String] = []
    init(allow: Bool = true) { self.allow = allow }
    func acquire(platform: DevicePlatform, id: String, name: String) async -> Bool {
        if allow { acquired.append(id) }
        return allow
    }
    func release(id: String) async { released.append(id) }
}
