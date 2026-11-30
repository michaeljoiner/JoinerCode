import Foundation
import Darwin
import Testing
@testable import JoinerDaemonKit

private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func inc() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// A connected socket pair; the writer end is non-blocking. The reader never reads unless asked.
private func socketPair() throws -> (w: Int32, r: Int32) {
    var fds: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK)
    var one: Int32 = 1
    setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return (fds[0], fds[1])
}

/// Reads `fd` until the data read ends with `marker`, or 5 s pass.
private func readUntil(_ fd: Int32, endsWith marker: Data) -> Data {
    var got = Data()
    var buf = [UInt8](repeating: 0, count: 64 << 10)
    let deadline = Date().addingTimeInterval(5)
    while !got.suffix(marker.count).elementsEqual(marker), Date() < deadline {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 100) > 0 else { continue }
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n <= 0 { break }
        got.append(contentsOf: buf.prefix(n))
    }
    return got
}

@Suite(.serialized) struct AuditAttachWriterTests {
    static let big = Data(repeating: 0x61, count: 1 << 20)

    @Test func overflowWithCallbackDropsTheBacklogAndStaysOpen() async throws {
        let (wfd, rfd) = try socketPair()
        defer { close(wfd); close(rfd) }
        let q = DispatchQueue(label: "audit.writer")
        let w = FDWriter(fd: wfd, queue: q, maxPending: 256 << 10)
        let calls = Counter(), failures = Counter(), leftovers = Counter()
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            q.async {
                w.onFailure = { failures.inc() }
                w.onOverflow = { calls.inc(); k.resume() }
                w.write(Self.big)                 // the socket takes a little; the rest overflows
                if w.pendingCount != 0 || w.closed { leftovers.inc() }
                w.write(Self.big)                 // dropped until the callback has run
                if w.pendingCount != 0 { leftovers.inc() }
            }
        }
        #expect(leftovers.value == 0)
        let marker = Data("\u{1b}[0mREPLAY".utf8)
        q.sync { w.write(marker) }
        let got = readUntil(rfd, endsWith: marker)
        #expect(got.suffix(marker.count) == marker)
        q.sync {}
        #expect(calls.value == 1)
        #expect(failures.value == 0)
        #expect(!w.closed)
    }

    @Test func overflowWithoutCallbackFailsAsBefore() throws {
        let (wfd, rfd) = try socketPair()
        defer { close(wfd); close(rfd) }
        let q = DispatchQueue(label: "audit.writer2")
        let w = FDWriter(fd: wfd, queue: q, maxPending: 256 << 10)
        let failures = Counter()
        q.sync {
            w.onFailure = { failures.inc() }
            w.write(Self.big)
        }
        #expect(w.closed)
        #expect(failures.value == 1)
    }

    @Test func pendingWriterGivesUpAfterTheDeadline() async throws {
        let (wfd, rfd) = try socketPair()
        defer { close(wfd); close(rfd) }
        let q = DispatchQueue(label: "audit.writer3")
        let w = FDWriter(fd: wfd, queue: q)
        let queued = Counter()
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            q.async {
                w.onFailure = { k.resume() }
                w.write(Self.big)
                if w.pendingCount > 0 { queued.inc() }
                w.failIfPending(after: 0.1)
            }
        }
        #expect(queued.value == 1)
        #expect(w.closed)
    }

    @Test func drainedWriterIsNotFailedByTheDeadline() async throws {
        let (wfd, rfd) = try socketPair()
        defer { close(wfd); close(rfd) }
        let q = DispatchQueue(label: "audit.writer4")
        let w = FDWriter(fd: wfd, queue: q)
        let failures = Counter()
        q.sync {
            w.onFailure = { failures.inc() }
            w.write(Data("hi".utf8))
            w.failIfPending(after: 0.05)
        }
        try await Task.sleep(for: .milliseconds(200))
        q.sync {}
        #expect(!w.closed)
        #expect(failures.value == 0)
    }
}
