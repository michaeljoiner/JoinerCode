import SwiftUI

/// Side-by-side tiles in equal cells: one row for two or three, a 2x2 grid for four. Each tile is
/// offered exactly its cell and is never measured. HStacks measured each tile at zero and infinite
/// width to share out the space, which laid out each tile's content at two more widths after each
/// change to it.
struct TileGrid: Layout {
    var spacing: CGFloat = 8

    /// Columns and rows for `count` tiles.
    static func shape(_ count: Int) -> (columns: Int, rows: Int) {
        guard count > 0 else { return (0, 0) }
        let columns = count == 4 ? 2 : count
        return (columns, (count + columns - 1) / columns)
    }

    /// Each tile's frame in `bounds`, in order.
    static func cells(_ count: Int, in bounds: CGRect, spacing: CGFloat) -> [CGRect] {
        let (columns, rows) = shape(count)
        guard columns > 0 else { return [] }
        let w = max(0, (bounds.width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        let h = max(0, (bounds.height - spacing * CGFloat(rows - 1)) / CGFloat(rows))
        return (0..<count).map { i in
            CGRect(x: bounds.minX + CGFloat(i % columns) * (w + spacing), y: bounds.minY + CGFloat(i / columns) * (h + spacing),
                   width: w, height: h)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, cell) in zip(subviews, Self.cells(subviews.count, in: bounds, spacing: spacing)) {
            v.place(at: cell.origin, anchor: .topLeading, proposal: ProposedViewSize(cell.size))
        }
    }
}
