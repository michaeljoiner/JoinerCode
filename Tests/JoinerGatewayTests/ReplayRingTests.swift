import Testing
import Foundation
@testable import JoinerGateway

@Suite struct ReplayRingTests {
    private func d(_ s: String) -> Data { Data(s.utf8) }
    private func text(_ frames: [Data]) -> [String] { frames.map { String(decoding: $0, as: UTF8.self) } }

    @Test func systemFramesKeepOnlyTheNewestInOrder() {
        var r = ReplayRing(capacity: 10)
        r.record(seq: 1, data: d("a"), isSystem: false)
        r.record(seq: 2, data: d("sys2"), isSystem: true)
        r.record(seq: 3, data: d("b"), isSystem: false)
        r.record(seq: 4, data: d("sys4"), isSystem: true)
        r.record(seq: 5, data: d("c"), isSystem: false)
        #expect(r.count == 3)
        #expect(text(r.frames(after: 0)) == ["a", "b", "sys4", "c"])
        #expect(text(r.frames(after: 3)) == ["sys4", "c"])
        #expect(text(r.frames(after: 4)) == ["c"])
        r.record(seq: 6, data: d("sys6"), isSystem: true)
        #expect(text(r.frames(after: 5)) == ["sys6"])
        #expect(r.floor(next: 7) == 1)
    }

    @Test func capacityEvictsOldestEvents() {
        var r = ReplayRing(capacity: 3)
        for i in 1...2000 { r.record(seq: UInt64(i), data: d("e\(i)"), isSystem: false) }
        #expect(r.count == 3)
        #expect(r.floor(next: 2001) == 1998)
        #expect(text(r.frames(after: 1997)) == ["e1998", "e1999", "e2000"])
        r.removeAll()
        #expect(r.count == 0)
        #expect(r.floor(next: 2001) == 2001)
        #expect(r.frames(after: 0).isEmpty)
    }
}
