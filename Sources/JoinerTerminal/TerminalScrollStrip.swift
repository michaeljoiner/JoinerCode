import AppKit
import QuartzCore

/// A slim track down the terminal's right edge: a tick per turn, and a thumb for where the view
/// is while it's scrolled up. Two shape layers whose paths change only when the scrollbar or the
/// markers change, never per frame. Clicks pass through to the terminal.
final class TerminalScrollStrip: NSView {
    static let width: CGFloat = 7

    private let thumb = CAShapeLayer()
    private let ticks = CAShapeLayer()
    private var drawn: Snapshot?
    private var input: (markers: TurnMarkers, total: UInt64, offset: UInt64, visible: UInt64)?

    struct Snapshot: Equatable {
        var fractions: [Double]
        var thumb: ClosedRange<Double>?
        var height: CGFloat
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        thumb.fillColor = NSColor.white.withAlphaComponent(0.22).cgColor
        ticks.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        layer?.addSublayer(thumb)
        layer?.addSublayer(ticks)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The thumb takes the ink that contrasts with the terminal's light or dark palette.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .aqua
        CATransaction.begin(); CATransaction.setDisableActions(true)
        thumb.fillColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.22).cgColor
        CATransaction.commit()
    }

    /// Redraws only when what's shown changed.
    func update(markers: TurnMarkers, total: UInt64, offset: UInt64, visible: UInt64) {
        input = (markers, total, offset, visible)
        let fractions = markers.fractions(total: total, visible: visible)
        var range: ClosedRange<Double>?
        if total > visible, offset + visible < total {
            let lo = Double(offset) / Double(total)
            range = lo...min(1, lo + Double(visible) / Double(total))
        }
        let next = Snapshot(fractions: fractions, thumb: range, height: bounds.height)
        guard next != drawn else { return }
        drawn = next
        let h = bounds.height
        let w = bounds.width
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let tickPath = CGMutablePath()
        for f in fractions {
            let y = min(h - 2, max(0, CGFloat(f) * h - 1))
            tickPath.addRoundedRect(in: CGRect(x: 1, y: y, width: w - 2, height: 2), cornerWidth: 1, cornerHeight: 1)
        }
        ticks.path = tickPath
        if let range {
            let y0 = CGFloat(range.lowerBound) * h
            let height = max(18, CGFloat(range.upperBound - range.lowerBound) * h)
            let rect = CGRect(x: 2, y: min(y0, h - height), width: w - 4, height: height)
            thumb.path = CGPath(roundedRect: rect, cornerWidth: (w - 4) / 2, cornerHeight: (w - 4) / 2, transform: nil)
        } else {
            thumb.path = nil
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        thumb.frame = bounds
        ticks.frame = bounds
        if let input { update(markers: input.markers, total: input.total, offset: input.offset, visible: input.visible) }
    }
}
