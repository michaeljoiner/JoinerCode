import Foundation

/// Where each turn started in a terminal's scrollback, as absolute rows (0 is the oldest row
/// Ghostty still keeps), and the math for drawing and jumping to them. Pure, so it's tested
/// without a surface.
public struct TurnMarkers: Equatable, Sendable {
    public private(set) var rows: [UInt64] = []
    /// Rows shown above a turn's first row when jumping to it, so the prompt that started it is in view.
    public static let context: UInt64 = 6
    /// Oldest markers are dropped past this.
    public static let limit = 500

    public init(rows: [UInt64] = []) {
        self.rows = Array(Set(rows)).sorted()
    }

    /// Records a turn starting at `row`. A marker within a row of an existing one is the same turn.
    public mutating func add(_ row: UInt64) {
        if rows.contains(where: { $0.distance(to: row).magnitude <= 1 }) { return }
        let i = rows.firstIndex { $0 > row } ?? rows.endIndex
        rows.insert(row, at: i)
        if rows.count > Self.limit { rows.removeFirst(rows.count - Self.limit) }
    }

    /// Drops markers past the end of the content (the scrollback was cleared or shrank).
    public mutating func clamp(total: UInt64) {
        rows.removeAll { $0 >= total }
    }

    /// The row to scroll to so the turn starting at `row` shows from its top.
    public static func target(_ row: UInt64) -> UInt64 {
        row > context ? row - context : 0
    }

    /// The viewport top for the turn before the one at `top` (the current viewport top), if any.
    public func previous(before top: UInt64) -> UInt64? {
        rows.map(Self.target).last { $0 < top }
    }

    /// The viewport top for the next turn after `top`, if any.
    public func next(after top: UInt64) -> UInt64? {
        rows.map(Self.target).first { $0 > top }
    }

    /// Each marker's position down a track, 0 (top) to 1 (bottom), for content `total` rows tall.
    /// Empty while everything fits on screen (`total <= visible`): there's nothing to scroll to.
    public func fractions(total: UInt64, visible: UInt64) -> [Double] {
        guard total > visible, total > 0 else { return [] }
        return rows.filter { $0 < total }.map { Double($0) / Double(total) }
    }
}
