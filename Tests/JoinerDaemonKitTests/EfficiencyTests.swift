import Testing
import Foundation
import Darwin
import JoinerCore
@testable import JoinerDaemonKit

/// Hot-path data structures rewritten to avoid per-line and per-flush copies. Each test checks the
/// new code gives the same bytes as the obvious implementation.
@Suite struct EfficiencyTests {

    // MARK: LineFramer

    @Test func framerReturnsEveryLineFromOneBigRead() {
        var f = LineFramer()
        var input = Data()
        for i in 0..<3000 { input.append(Data("{\"n\":\(i)}\n".utf8)) }
        let lines = f.push(input)
        #expect(lines.count == 3000)
        #expect(String(decoding: lines[0], as: UTF8.self) == "{\"n\":0}")
        #expect(String(decoding: lines[2999], as: UTF8.self) == "{\"n\":2999}")
        #expect(f.drainRemainder().isEmpty)
    }

    @Test func framerMatchesSplitAtEveryChunkSize() {
        let text = "a\n\nbb\r\n\r\nccc\n" + String(repeating: "d", count: 5000) + "\ne\r\n\nlast"
        let bytes = Array(text.utf8)
        let expected = ["a", "bb\r", "ccc", String(repeating: "d", count: 5000), "e\r"]
        for size in [1, 2, 3, 7, 64, 4096, bytes.count] {
            var f = LineFramer()
            var got: [String] = []
            var i = 0
            while i < bytes.count {
                let end = min(i + size, bytes.count)
                got += f.push(Data(bytes[i..<end])).map { String(decoding: $0, as: UTF8.self) }
                i = end
            }
            #expect(got == expected, "chunk size \(size)")
            #expect(String(decoding: f.drainRemainder(), as: UTF8.self) == "last", "chunk size \(size)")
        }
    }

    @Test func framerRemainderAfterPartialConsumption() {
        var f = LineFramer()
        f.append(Data("one\ntwo\nraw bytes".utf8))
        #expect(f.nextLine().map { String(decoding: $0, as: UTF8.self) } == "one")
        #expect(String(decoding: f.drainRemainder(), as: UTF8.self) == "two\nraw bytes")
        #expect(f.nextLine() == nil)
        f.append(Data("next\n".utf8))
        #expect(f.nextLine().map { String(decoding: $0, as: UTF8.self) } == "next")
    }

    @Test func framerOverflowsOnAnEndlessLine() {
        var f = LineFramer(maxLineBytes: 1000)
        f.append(Data("ok\n".utf8))
        #expect(f.nextLine() != nil)
        for _ in 0..<5 { f.append(Data(repeating: 0x41, count: 300)); _ = f.nextLine() }
        #expect(f.overflowed)
    }

    @Test func framerRawAppend() {
        var f = LineFramer()
        let bytes: [UInt8] = Array("x\ny\n".utf8)
        bytes.withUnsafeBytes { f.append($0) }
        #expect(f.nextLine().map { String(decoding: $0, as: UTF8.self) } == "x")
        #expect(f.nextLine().map { String(decoding: $0, as: UTF8.self) } == "y")
    }

    // MARK: RingBuffer

    @Test func ringMatchesNaiveTail() {
        var rng = SystemRandomNumberGenerator()
        for capacity in [1, 7, 64, 1000] {
            var ring = RingBuffer(capacity: capacity)
            var all: [UInt8] = []
            for step in 0..<400 {
                let n = Int.random(in: 0...(capacity * 2), using: &rng)
                let chunk = (0..<n).map { UInt8(truncatingIfNeeded: $0 &+ step) }
                // Slices with a non-zero start index must work too.
                let padded = Data([0xFF] + chunk)
                ring.append(padded.dropFirst())
                all += chunk
                #expect(ring.contents() == Data(all.suffix(capacity)), "capacity \(capacity) step \(step)")
            }
        }
    }

    // MARK: FDWriter

    @Test func writerDeliversALargeBacklogInOrder() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let (w, r) = (fds[0], fds[1])
        defer { close(r) }
        UnixSocket.setNonBlocking(w)
        let queue = DispatchQueue(label: "test.writer")
        let writer = FDWriter(fd: w, queue: queue)
        let drained = DispatchSemaphore(value: 0)
        // Several writes while the backlog exists, so appends and compaction both run.
        var expected = Data()
        queue.sync {
            writer.onDrain = { drained.signal() }
            for i in 0..<12 {
                let part = Data((0..<(300_000 + i)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ i) })
                expected.append(part)
                writer.write(part)
            }
            #expect(!writer.isIdle)
        }
        var got = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while got.count < expected.count {
            let n = read(r, &buf, buf.count)
            if n <= 0 { break }
            got.append(contentsOf: buf[0..<n])
        }
        #expect(drained.wait(timeout: .now() + 5) == .success)
        #expect(got == expected)
        queue.sync {
            #expect(writer.isIdle)
            writer.close()
        }
        close(w)
    }

    // MARK: Session memory broadcasts

    @Test func residentChangesBelowTheThresholdAreQuiet() {
        let mb: UInt64 = 1_048_576
        #expect(Daemon.residentChangeIsNotable(old: nil, new: 100 * mb))
        #expect(!Daemon.residentChangeIsNotable(old: 150 * mb, new: 160 * mb))
        #expect(Daemon.residentChangeIsNotable(old: 150 * mb, new: 170 * mb))
        #expect(!Daemon.residentChangeIsNotable(old: 1000 * mb, new: 1090 * mb))
        #expect(Daemon.residentChangeIsNotable(old: 1000 * mb, new: 1100 * mb))
        #expect(Daemon.residentChangeIsNotable(old: 1000 * mb, new: 880 * mb))
    }
}
