import CoreGraphics

/// The window's column widths in one place, so the panes' minimums always fit in the window and no
/// pane can be dragged so wide that another one is pushed out of view.
///
/// Sidebar figures are at text zoom 1; on screen they are times `UIScale.factor`. The main pane's are
/// plain points.
enum PaneLayout {
    // MARK: Sidebar

    static let sidebarDefault: CGFloat = QI.Metric.sidebarWidth
    /// The full sidebar's width range. At its narrowest the names truncate; icons, dots and badges stay.
    static let sidebarRange: ClosedRange<CGFloat> = 150...420
    /// The icon rail the sidebar becomes when dragged narrower than its full minimum.
    static let railWidth: CGFloat = 60
    /// Dragged narrower than this the sidebar becomes the rail; wider, the full sidebar again.
    static var snapPoint: CGFloat { (railWidth + sidebarRange.lowerBound) / 2 }

    // MARK: Main pane

    /// The agent's terminal at its narrowest. It runs edge to edge, with no inset of its own.
    static let terminalMin: CGFloat = 360
    /// The narrowest a side panel is laid out at, for the window's minimum.
    static let sidePanelMin: CGFloat = 320

    /// The narrowest main pane: the terminal with a side panel beside it, both at their minimums.
    static var mainMin: CGFloat { terminalMin + sidePanelHandle + sidePanelMin + sidePanelTrailing }

    /// The window's minimum width: the full sidebar at its narrowest (at this zoom) beside the narrowest
    /// main pane. Slim and hidden need less, but toggling them should never have to grow the window.
    static func windowMinWidth(scale: CGFloat) -> CGFloat {
        max(1000, (sidebarRange.lowerBound * scale + mainMin).rounded(.up))
    }

    /// The widest the full sidebar may be in a window this wide, so the main pane keeps `mainMin`.
    /// Unknown window width (0) means no limit beyond the range.
    static func sidebarMax(window: CGFloat, scale: CGFloat) -> CGFloat {
        let lower = sidebarRange.lowerBound * scale, upper = sidebarRange.upperBound * scale
        guard window > 0 else { return upper }
        return max(lower, min(upper, window - mainMin))
    }

    /// The full sidebar's on-screen width for a stored (zoom 1) width.
    static func sidebarWidth(stored: CGFloat, window: CGFloat, scale: CGFloat) -> CGFloat {
        min(sidebarMax(window: window, scale: scale), max(sidebarRange.lowerBound * scale, stored * scale))
    }

    enum SidebarDrop: Equatable {
        case rail
        /// On-screen width.
        case full(CGFloat)
    }

    /// Where a drag of the sidebar's edge lands for a proposed on-screen width.
    static func sidebarDrag(_ proposed: CGFloat, window: CGFloat, scale: CGFloat) -> SidebarDrop {
        if proposed < snapPoint * scale { return .rail }
        return .full(min(sidebarMax(window: window, scale: scale), max(sidebarRange.lowerBound * scale, proposed)))
    }

    // MARK: Panes beside content

    /// A resizable pane's width: the stored width within its range, and never more than the room
    /// left beside the content (which may be less than the range's minimum in a crowded window).
    static func paneWidth(_ stored: CGFloat, range: ClosedRange<CGFloat>, room: CGFloat?) -> CGFloat {
        let clamped = min(range.upperBound, max(range.lowerBound, stored))
        guard let room else { return clamped }
        return max(0, min(clamped, room))
    }

    /// How far a resizable pane may be dragged given the room beside the content.
    static func dragRange(_ range: ClosedRange<CGFloat>, room: CGFloat?) -> ClosedRange<CGFloat> {
        guard let room else { return range }
        return range.lowerBound...max(range.lowerBound, min(range.upperBound, room))
    }

    // MARK: Side panel (Devices, Board, Context, Browser)

    /// The gap between the terminal and the side panel's card, all of it the resize handle, so its
    /// grip sits in the middle of the gap.
    static let sidePanelHandle: CGFloat = 20
    /// Right of the side panel's card.
    static let sidePanelTrailing: CGFloat = 20
    /// Above and below the side panel's card.
    static let sidePanelInset: (top: CGFloat, bottom: CGFloat) = (top: 4, bottom: 16)
    /// The most of the window a side panel may take.
    static let sidePanelMaxShare: CGFloat = 0.6

    /// How wide the side panel may be dragged: from its own minimum to 60% of the window, and never so
    /// wide that the terminal left of it drops under `terminalMin`. `row` is the width of the
    /// terminal-plus-panel row and `window` the window's; 0 means not known yet (no limit from it).
    /// A crowded window can leave less than the minimum: the panel then keeps its minimum.
    static func sidePanelRange(min lower: CGFloat, row: CGFloat, window: CGFloat) -> ClosedRange<CGFloat> {
        let room = row > 0 ? row - terminalMin - sidePanelHandle - sidePanelTrailing : .infinity
        let share = window > 0 ? (window * sidePanelMaxShare).rounded(.down) : .infinity
        return lower...max(lower, min(room, share))
    }

    /// The side panel's width: the dragged width (or its default) within the range.
    static func sidePanelWidth(stored: CGFloat?, ideal: CGFloat, range: ClosedRange<CGFloat>) -> CGFloat {
        min(range.upperBound, max(range.lowerBound, stored ?? ideal))
    }
}
