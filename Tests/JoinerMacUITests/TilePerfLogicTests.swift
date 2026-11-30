import Foundation
import CoreGraphics
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The logic behind the side-by-side and at-rest speedups: tile cells and the elapsed clock's schedule.
@MainActor
@Suite struct TilePerfLogicTests {
    @Test func tileGridCells() {
        let bounds = CGRect(x: 10, y: 20, width: 1008, height: 608)
        #expect(TileGrid.shape(2) == (2, 1))
        #expect(TileGrid.shape(3) == (3, 1))
        #expect(TileGrid.shape(4) == (2, 2))
        let two = TileGrid.cells(2, in: bounds, spacing: 8)
        #expect(two == [CGRect(x: 10, y: 20, width: 500, height: 608), CGRect(x: 518, y: 20, width: 500, height: 608)])
        let four = TileGrid.cells(4, in: bounds, spacing: 8)
        #expect(four.count == 4)
        #expect(four[3] == CGRect(x: 518, y: 328, width: 500, height: 300))
        #expect(TileGrid.cells(0, in: bounds, spacing: 8).isEmpty)
    }

    @Test func elapsedClockFiresWhenTheTextChanges() {
        #expect(abs(ElapsedClockView.untilNextChange(0.3) - 0.7) < 0.001)
        #expect(abs(ElapsedClockView.untilNextChange(59.5) - 0.5) < 0.001)
        // Past a minute the text reads in minutes: the next change is the next whole minute.
        #expect(abs(ElapsedClockView.untilNextChange(61) - 59) < 0.001)
        #expect(abs(ElapsedClockView.untilNextChange(3_659) - 1) < 0.001)
        #expect(ElapsedClockView.untilNextChange(-5) > 0)
    }
}
