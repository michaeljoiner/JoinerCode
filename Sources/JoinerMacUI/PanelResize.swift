import SwiftUI
import AppKit

/// Side panel widths the user picked by dragging, per panel kind, kept across launches.
struct PanelWidths {
    static let key = "panelWidths"
    private var values: [String: Double]

    static func load(_ defaults: UserDefaults = .standard) -> PanelWidths {
        PanelWidths(values: defaults.dictionary(forKey: key) as? [String: Double] ?? [:])
    }
    func save(_ defaults: UserDefaults = .standard) { defaults.set(values, forKey: Self.key) }

    subscript(panel: SidePanel) -> CGFloat? {
        get { values[panel.rawValue].map { CGFloat($0) } }
        set { values[panel.rawValue] = newValue.map(Double.init) }
    }
}

/// The edge of a side panel: drag to resize. Invisible at rest; a small grip, centered in the
/// handle, while hovered and a thin full-height line while dragged. Widths step in whole points, so a
/// drag lays out once per point. The mouse handling is AppKit (`EdgeDragView`), so a drag never moves
/// the window instead and the resize cursor holds for the whole drag.
struct PanelResizeHandle: View {
    let width: CGFloat
    let range: ClosedRange<CGFloat>
    /// The pane sits right of the handle (dragging left widens it); false for a pane on the left.
    var growsLeft = true
    /// How wide the handle is to hit; nil for the usual 12 pt.
    var thickness: CGFloat?
    var onReset: (() -> Void)?
    let onChange: (CGFloat) -> Void
    let onEnd: () -> Void
    @State private var start: CGFloat?
    @State private var hover = false

    var body: some View {
        EdgeDragView(
            hover: { hover = $0 },
            began: { start = width },
            moved: { dx in
                let from = start ?? width
                // Dragging away from the pane widens it.
                let d = growsLeft ? -dx : dx
                onChange(min(range.upperBound, max(range.lowerBound, (from + d).rounded())))
            },
            ended: { start = nil; onEnd() },
            reset: { onReset?(); onEnd() })
            .frame(width: thickness ?? JC.z(12))
            .background {
                ZStack {
                    Capsule().fill(Color.white.opacity(start == nil && hover ? 0.22 : 0))
                        .frame(width: 3, height: JC.z(40))
                    Rectangle().fill(Color.white.opacity(start != nil ? 0.22 : 0)).frame(width: 1)
                }
                .animation(.easeOut(duration: 0.12), value: hover)
                .allowsHitTesting(false)
            }
            .help(onReset == nil ? "Drag to resize" : "Drag to resize. Double-click for the default width.")
            .accessibilityHidden(true)
    }
}

/// A resize strip as a plain NSView: it never moves the window, owns its cursor (held for the whole
/// drag, even off the strip) and reports horizontal drag distance in points from where the drag began.
/// A double click calls `reset`.
struct EdgeDragView: NSViewRepresentable {
    var hover: (Bool) -> Void
    var began: () -> Void
    var moved: (CGFloat) -> Void
    var ended: () -> Void
    var reset: () -> Void

    func makeNSView(context: Context) -> HandleNSView { HandleNSView() }
    func updateNSView(_ v: HandleNSView, context: Context) {
        v.hover = hover; v.began = began; v.moved = moved; v.ended = ended; v.reset = reset
    }

    final class HandleNSView: NSView {
        var hover: (Bool) -> Void = { _ in }
        var began: () -> Void = {}
        var moved: (CGFloat) -> Void = { _ in }
        var ended: () -> Void = {}
        var reset: () -> Void = {}
        private var startX: CGFloat?
        private var area: NSTrackingArea?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                   owner: self, userInfo: nil)
            addTrackingArea(a); area = a
        }
        override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
        override func mouseEntered(with event: NSEvent) { hover(true) }
        override func mouseExited(with event: NSEvent) { if startX == nil { hover(false) } }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { reset(); return }
            startX = event.locationInWindow.x
            NSCursor.resizeLeftRight.push()
            began()
        }
        override func mouseDragged(with event: NSEvent) {
            guard let startX else { return }
            moved(event.locationInWindow.x - startX)
        }
        override func mouseUp(with event: NSEvent) {
            guard startX != nil else { return }
            startX = nil
            NSCursor.pop()
            ended()
            let p = convert(event.locationInWindow, from: nil)
            if !bounds.contains(p) { hover(false) }
        }
    }
}

/// A column beside the main content that the person can widen or narrow by dragging its inner edge
/// (double-click resets). Each pane keeps its width across launches under its own key.
struct ResizablePane: ViewModifier {
    let ideal: CGFloat
    let range: ClosedRange<CGFloat>
    /// The pane is on the right of the content (its handle on its left edge).
    let trailing: Bool
    /// The most the pane may take beside the content, when the caller knows it (see `PaneLayout`).
    let room: CGFloat?
    @AppStorage private var stored: Double

    init(key: String, ideal: CGFloat, range: ClosedRange<CGFloat>, trailing: Bool, room: CGFloat?) {
        self.ideal = ideal; self.range = range; self.trailing = trailing; self.room = room
        _stored = AppStorage(wrappedValue: Double(ideal), "paneWidth." + key)
    }

    func body(content: Content) -> some View {
        let width = PaneLayout.paneWidth(CGFloat(stored), range: range, room: room)
        let handle = PanelResizeHandle(width: width, range: PaneLayout.dragRange(range, room: room), growsLeft: trailing,
                                       onReset: { stored = Double(ideal) },
                                       onChange: { stored = Double($0) }, onEnd: {})
        HStack(spacing: 0) {
            if trailing { handle }
            content.frame(width: width)
            if !trailing { handle }
        }
    }
}

extension View {
    /// See `ResizablePane`.
    func resizablePane(_ key: String, ideal: CGFloat, range: ClosedRange<CGFloat>, trailing: Bool = true, room: CGFloat? = nil) -> some View {
        modifier(ResizablePane(key: key, ideal: ideal, range: range, trailing: trailing, room: room))
    }
}
