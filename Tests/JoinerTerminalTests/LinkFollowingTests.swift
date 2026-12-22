import Foundation
import JoinerProtocol
import Testing
@testable import JoinerTerminal

@Suite struct LinkFollowingTests {
    @Test func cellsMapToCharactersPastWideOnes() throws {
        // 日 takes two cells and one UTF-16 unit; 🎉 two of each.
        let rows = ["日 a 🎉 b"]
        for (column, offset) in [(0, 0), (1, 0), (2, 1), (3, 2), (5, 4), (6, 4), (8, 7), (50, 8)] {
            #expect(LinkFollowing.tap(rows: rows, row: 0, column: column)?.offset == offset, "column \(column)")
        }
        #expect(LinkFollowing.tap(rows: rows, row: 1, column: 0) == nil)
        #expect(LinkFollowing.tap(rows: rows, row: 0, column: -1) == nil)
    }

    @Test func onlyTheRowsAroundTheClickAreSent() throws {
        let rows = (0..<100).map { "row \($0)" }
        let t = try #require(LinkFollowing.tap(rows: rows, row: 50, column: 2))
        #expect(t.rows.count == 2 * LinkTap.context + 1 && t.rows[t.row] == "row 50")
        let top = try #require(LinkFollowing.tap(rows: rows, row: 1, column: 2))
        #expect(top.row == 1 && top.rows.first == "row 0")
    }

    @Test func anAddressBehindATitleIsToldFromOneOnScreen() {
        #expect(LinkFollowing.isVisible("https://a.com/long/path", in: ["│ see https://a.com/lo │", "│ ng/path              │"]))
        #expect(!LinkFollowing.isVisible("https://a.com/long/path", in: ["see the docs"]))
    }

    @Test func answersBecomeWhatOpens() {
        #expect(LinkFollowing.opens(LinkTarget(kind: .file, path: "/a/b c.swift", line: 4))?.url.path == "/a/b c.swift")
        #expect(LinkFollowing.opens(LinkTarget(kind: .local, url: "http://localhost:3000"))?.url.port == 3000)
        #expect(LinkFollowing.opens(LinkTarget(kind: .missing, path: "/x")) == nil)
    }
}
