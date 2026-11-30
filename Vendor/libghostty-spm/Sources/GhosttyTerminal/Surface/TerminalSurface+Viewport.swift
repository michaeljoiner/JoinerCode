//
//  TerminalSurface+Viewport.swift
//  libghostty-spm
//
//  JoinerCode addition: read-only access to what is on screen, for hosts that
//  draw over the grid (link hints, find bars, scroll markers).
//

import CoreGraphics
import Foundation
import GhosttyKit

/// The visible rows' text and where each cell sits, in view points from the
/// surface's top-left corner.
public struct TerminalViewportText: Sendable, Equatable {
    /// One string per viewport row, top to bottom. Wide glyphs take one
    /// `Character` but two cells.
    public let rows: [String]
    public let columns: Int
    public let cellSize: CGSize
    /// The top-left corner of the first cell (the window padding).
    public let origin: CGPoint

    public init(rows: [String], columns: Int, cellSize: CGSize, origin: CGPoint) {
        self.rows = rows
        self.columns = columns
        self.cellSize = cellSize
        self.origin = origin
    }

    /// The rect covering `length` cells from `column` on viewport `row`.
    public func rect(column: Int, row: Int, length: Int = 1) -> CGRect {
        CGRect(
            x: origin.x + CGFloat(column) * cellSize.width,
            y: origin.y + CGFloat(row) * cellSize.height,
            width: CGFloat(max(1, length)) * cellSize.width,
            height: cellSize.height,
        )
    }
}

public extension TerminalSurface {
    /// The grid size and cell metrics, nil before the first frame.
    var gridMetrics: TerminalGridMetrics? { size() }

    /// Reads every visible row without touching the selection or the mouse.
    /// `scale` is the view's backing scale. One read per row, so call it on
    /// demand (a key press), never per frame.
    func viewportText(scale: CGFloat) -> TerminalViewportText? {
        guard let grid = viewportGrid(scale: scale) else { return nil }
        let rows = (0 ..< grid.rows).map { row -> String in
            let start = row * grid.columns
            let text = readCells(start ... start + grid.columns - 1, columns: grid.columns, viewport: true)?.text ?? ""
            return text.replacingOccurrences(of: "\n", with: "")
        }
        return TerminalViewportText(rows: rows, columns: grid.columns, cellSize: grid.cellSize, origin: grid.origin)
    }

    /// The viewport row the cursor is on, nil before the first frame.
    func cursorViewportRow(scale: CGFloat) -> Int? {
        guard let grid = viewportGrid(scale: scale) else { return nil }
        let bottom = imePoint().y
        let row = Int(floor((bottom - 0.5 - grid.origin.y) / grid.cellSize.height))
        return min(grid.rows - 1, max(0, row))
    }

    private func viewportGrid(scale: CGFloat) -> TerminalSelectionGrid? {
        guard let metrics = size(), metrics.columns > 0,
              let first = readCells(0 ... 0, columns: Int(metrics.columns), viewport: true)
        else { return nil }
        return TerminalSelectionGrid(
            metrics: metrics, scale: scale,
            firstBaseline: first.firstBaseline, imeBottom: imePoint().y,
        )
    }
}
