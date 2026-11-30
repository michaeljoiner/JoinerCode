import Foundation
import Testing
@testable import JoinerProcess

private func sh(_ script: String, timeout: Duration? = nil, limit: Int = JoinerProcess.defaultOutputLimit) -> ChildProcessSpec {
    ChildProcessSpec(executable: "/bin/sh", arguments: ["-c", script], timeout: timeout, outputLimit: limit)
}

private func elapsed(since start: ContinuousClock.Instant) -> Duration { ContinuousClock.now - start }

/// True once no process in the group is left, retrying briefly while launchd reaps orphans.
private func groupIsGone(_ pgid: Int32) async -> Bool {
    for _ in 0..<20 {
        if kill(-pgid, 0) != 0 { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return false
}

@Suite struct AuditChildProcessTests {
    @Test func outputLimitIsSane() {
        #expect(JoinerProcess.defaultOutputLimit >= 64 * 1024)
    }

    @Test func echoesOutput() async {
        let r = await ChildProcess.run(ChildProcessSpec(executable: "/bin/echo", arguments: ["hello", "world"]))
        #expect(r.succeeded)
        #expect(r.stdoutText == "hello world\n")
        #expect(r.stderr.isEmpty)
        #expect(r.launchError == nil)
    }

    @Test func nonZeroExitAndStderr() async {
        let r = await ChildProcess.run(sh("echo oops >&2; exit 3"))
        #expect(r.exitCode == 3)
        #expect(!r.succeeded)
        #expect(r.stderrText == "oops\n")
    }

    @Test func signalExitCode() async {
        let r = await ChildProcess.run(sh("kill -9 $$"))
        #expect(r.exitCode == 128 + SIGKILL)
    }

    @Test func missingExecutable() async {
        let r = await ChildProcess.run(ChildProcessSpec(executable: "/nonexistent/joiner-nope"))
        #expect(r.exitCode == -1)
        #expect(r.launchError != nil)
        #expect(!r.succeeded)
    }

    @Test func environmentAndDirectory() async {
        var spec = sh("echo \"$JP_TEST\"; pwd")
        spec.environment = ["JP_TEST": "set"]
        spec.currentDirectory = "/private/tmp"
        let r = await ChildProcess.run(spec)
        #expect(r.stdoutText == "set\n/private/tmp\n")
    }

    @Test func stdinRoundTrip() async {
        let input = Data((0..<300_000).map { UInt8($0 % 251) })
        var spec = ChildProcessSpec(executable: "/bin/cat")
        spec.stdin = input
        let r = await ChildProcess.run(spec)
        #expect(r.succeeded)
        #expect(r.stdout == input)
    }

    @Test func grandchildHoldingPipesDoesNotBlock() async throws {
        let start = ContinuousClock.now
        let handle = try ChildProcess.start(sh("sleep 30 & echo hi"))
        let r = await handle.wait()
        #expect(elapsed(since: start) < .seconds(3))
        #expect(r.stdoutText == "hi\n")
        #expect(r.exitCode == 0)
        // Clean up the stray sleep, which is still in the test child's own group.
        killpg(handle.pid, SIGKILL)
    }

    @Test func timeoutKillsTheWholeGroup() async throws {
        let start = ContinuousClock.now
        let handle = try ChildProcess.start(sh("sleep 60 & sleep 60", timeout: .seconds(1)))
        let r = await handle.wait()
        #expect(elapsed(since: start) < .seconds(5))
        #expect(r.timedOut)
        #expect(!r.succeeded)
        #expect(await groupIsGone(handle.pid))
        #expect(!handle.isRunning)
    }

    @Test func largeOutputIsCapped() async {
        let total = 20_000_000
        let limit = 64 * 1024
        let r = await ChildProcess.run(sh("head -c \(total) /dev/zero", limit: limit))
        #expect(r.succeeded)
        #expect(r.stdout.count == limit)
        #expect(r.truncatedBytes == total - limit)
    }

    @Test func captureKeepsHeadAndTail() {
        var c = Capture(limit: 8)
        c.append(Data("abcdef".utf8))
        c.append(Data("ghijklmnop".utf8))
        c.finish()
        #expect(String(decoding: c.data, as: UTF8.self) == "abcdmnop")
        #expect(c.dropped == 8)
    }

    @Test func cancellationKillsPromptly() async {
        let start = ContinuousClock.now
        let task = Task { await ChildProcess.run(sh("sleep 30")) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let r = await task.value
        #expect(elapsed(since: start) < .seconds(3))
        #expect(r.cancelled)
        #expect(!r.succeeded)
    }

    @Test func startStreamsOutputAndTerminates() async throws {
        let lines = LineCollector()
        var spec = sh("i=0; while true; do echo line$i; i=$((i+1)); sleep 0.05; done")
        spec.collectOutput = false
        let handle = try ChildProcess.start(spec) { chunk, isStdout in
            if isStdout { lines.add(chunk) }
        }
        #expect(handle.isRunning)
        let seen = await lines.waitFor("line3")
        #expect(seen)
        handle.terminate()
        let r = await handle.wait()
        #expect(r.exitCode == 128 + SIGTERM)
        #expect(r.stdout.isEmpty)
        #expect(lines.text.hasPrefix("line0\nline1\n"))
    }

    @Test func runBlockingFromPlainThread() async {
        let r: ChildProcessResult = await withCheckedContinuation { c in
            Thread {
                c.resume(returning: ChildProcess.runBlocking(ChildProcessSpec(executable: "/bin/echo", arguments: ["sync"])))
            }.start()
        }
        #expect(r.succeeded)
        #expect(r.stdoutText == "sync\n")
    }
}

private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func add(_ chunk: Data) { lock.withLock { data.append(chunk) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }

    func waitFor(_ needle: String) async -> Bool {
        for _ in 0..<60 {
            if text.contains(needle) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
