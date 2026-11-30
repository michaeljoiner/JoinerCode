import Testing
import Foundation
import Darwin
@testable import JoinerDaemonKit

@Suite struct ScreenModelTests {
    private func model(_ cols: Int = 40, _ rows: Int = 6) throws -> VTScreenModel {
        try #require(VTScreenModel(cols: cols, rows: rows))
    }
    private func feed(_ m: some ScreenModel, _ s: String) { m.feed(Data(s.utf8)) }

    @Test func screenTextIsTheVisibleScreen() throws {
        let m = try model()
        feed(m, "one\r\n\u{1b}[1;31mtwo\u{1b}[0m\r\nthree")
        #expect(m.screenText() == "one\ntwo\nthree")
    }

    @Test func scrolledOutLinesAreGone() throws {
        let m = try model(20, 3)
        feed(m, (1...10).map { "line \($0)" }.joined(separator: "\r\n"))
        #expect(m.screenText() == "line 8\nline 9\nline 10", "got \(m.screenText().debugDescription)")
    }

    @Test func snapshotReproducesScreenAndModes() throws {
        let a = try model()
        feed(a, "\u{1b}[?1049h\u{1b}[?2004h\u{1b}[?1002h\u{1b}[2J\u{1b}[HTitle\r\n\u{1b}[7mselected\u{1b}[0m\u{1b}[4;5H")
        let snap = try #require(a.attachSnapshot())
        let text = String(decoding: snap, as: UTF8.self)
        #expect(text.contains("\u{1b}[?1049h"))
        #expect(text.contains("\u{1b}[?2004h"))
        #expect(text.contains("\u{1b}[?1002h"))
        let b = try model()
        b.feed(snap)
        #expect(b.screenText() == a.screenText())
        #expect(b.attachSnapshot() == snap)
    }

    @Test func snapshotIsMuchSmallerThanTheOutputItReplaces() throws {
        let m = try model(100, 30)
        let chunk = String(repeating: "some output that scrolls past the screen\r\n", count: 2000)
        feed(m, chunk)
        let snap = try #require(m.attachSnapshot())
        #expect(snap.count < 8_000, "snapshot \(snap.count) bytes for \(chunk.utf8.count) bytes of output: \(String(decoding: snap.prefix(600), as: UTF8.self).debugDescription)")
    }

    @Test func programStatusComesFromNativeOSC7501() throws {
        let m = try model()
        let msg = Data("Apply?".utf8).base64EncodedString()
        feed(m, "\u{1b}]7501;state=blocked:kind=permission:app=terraform:msg=\(msg)\u{1b}\\")
        let s = try #require(m.takeStatus())
        #expect(s.state == .blocked)
        #expect(s.kind == .permission)
        #expect(s.app == "terraform")
        #expect(s.message == "Apply?")
        #expect(m.takeStatus() == nil)
    }

    @Test func nativeStatusAgreesWithTheHandWrittenScanner() throws {
        let m = try model()
        var scanner = ProgramStatusScanner()
        let msg = Data("Run tests?".utf8).base64EncodedString()
        let bytes = Data("x\u{1b}]7501;state=working:progress=40:app=claude-code\u{7}y\u{1b}]7501;state=blocked:kind=question:msg=\(msg)\u{1b}\\".utf8)
        // Split mid-sequence, as PTY reads do.
        var last: ProgramStatus?
        for part in [bytes.prefix(9), bytes.dropFirst(9)] {
            m.feed(Data(part))
            if let s = scanner.feed(Data(part)).last { last = s }
        }
        let native = try #require(m.takeStatus())
        #expect(native.state == last?.state)
        #expect(native.kind == last?.kind)
        #expect(native.message == last?.message)
    }

    @Test func resizeFollowsThePTY() throws {
        let m = try model(40, 6)
        feed(m, "hello")
        m.resize(cols: 80, rows: 10)
        feed(m, "\r\nworld")
        #expect(m.screenText() == "hello\nworld")
    }

    // MARK: Measurements (JOINER_SCREEN_BENCH=<a PTY transcript>)

    @Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_SCREEN_BENCH"] != nil))
    func measureAgainstRingAndScanner() throws {
        let path = try #require(ProcessInfo.processInfo.environment["JOINER_SCREEN_BENCH"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let chunks = stride(from: 0, to: data.count, by: 16 * 1024).map { data.subdata(in: $0..<min($0 + 16 * 1024, data.count)) }
        let mb = Double(data.count) / 1_048_576
        func time(_ body: () -> Void) -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds; body()
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        }
        // CPU per MB of output.
        var ring = RingBuffer(); var tracker = ScreenTracker(capacity: RingBuffer.defaultCapacity); var scan = ProgramStatusScanner()
        let old = time { for c in chunks { ring.append(c); tracker.feed(c); _ = scan.feed(c) } }
        let vt = try model(120, 40)
        let new = time { for c in chunks { vt.feed(c) } }
        let both = try model(120, 40); var ring2 = RingBuffer()
        let bothT = time { for c in chunks { ring2.append(c); both.feed(c) } }
        let attachOld = time { for _ in 0..<20 { _ = ring.suffix(512 * 1024) } } / 20
        let attachNew = time { for _ in 0..<20 { _ = vt.attachSnapshot() } } / 20
        let snapshotBytes = vt.attachSnapshot()?.count ?? 0
        let textT = time { for _ in 0..<20 { _ = vt.screenText() } } / 20
        print("""
        BENCH \(String(format: "%.1f", mb)) MB of output
        BENCH ring+tracker+scanner: \(String(format: "%.1f", old / mb * 1000)) ms/MB
        BENCH vt model alone:       \(String(format: "%.1f", new / mb * 1000)) ms/MB
        BENCH ring+vt:              \(String(format: "%.1f", bothT / mb * 1000)) ms/MB
        BENCH attach payload: old up to 512 KB (copy \(String(format: "%.2f", attachOld * 1000)) ms), new \(snapshotBytes) bytes (\(String(format: "%.2f", attachNew * 1000)) ms)
        BENCH screenText: \(String(format: "%.2f", textT * 1000)) ms
        BENCH vt resident bytes per session: \(vt.memoryBytes)
        """)
        // Memory per session: 20 idle sessions' worth of each.
        func footprint() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
            return Double(info.phys_footprint) / 1_048_576
        }
        let base = footprint()
        var vts: [VTScreenModel] = []
        for _ in 0..<20 { let m = try model(120, 40); for c in chunks.prefix(64) { m.feed(c) }; vts.append(m) }
        let vtCost = (footprint() - base) / 20
        let base2 = footprint()
        var rings: [RingBuffer] = []
        for _ in 0..<20 { var r = RingBuffer(); for c in chunks { r.append(c) }; rings.append(r) }
        let ringCost = (footprint() - base2) / 20
        print("BENCH memory per session: vt \(String(format: "%.2f", vtCost)) MB (after 1 MB of output), ring \(String(format: "%.2f", ringCost)) MB (filled by the transcript)")
        withExtendedLifetime((vts, rings)) {}
    }
}
