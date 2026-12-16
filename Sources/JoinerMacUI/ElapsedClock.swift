import SwiftUI
import AppKit

/// Time since `since` ("12s", "3m", "1h 4m", as `ElapsedText.format`), counted by a small AppKit
/// view with its own timer. A SwiftUI `TimelineView` re-ran its content every second, and the new
/// text re-laid-out the stack around it, once a second per working agent on screen. This view redraws itself and only asks
/// SwiftUI for a new layout when its width changes ("9s" to "10s", "59s" to "1m").
///
/// The timer runs only while the window is on screen, and fires when the text changes: once a second
/// for the first minute, then once a minute.
struct ElapsedClock: NSViewRepresentable {
    let since: Date
    var size: CGFloat = JC.Size.label
    var color: Color = JC.secondary

    func makeNSView(context: Context) -> ElapsedClockView { ElapsedClockView() }

    /// Exactly its text's size. Without this SwiftUI treats the wrapped view as flexible, and a clock
    /// in a VStack took half the column's spare height.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ElapsedClockView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    func updateNSView(_ v: ElapsedClockView, context: Context) {
        v.configure(since: since, font: .monospacedDigitSystemFont(ofSize: size * UIScale.shared.factor, weight: .regular),
                    color: NSColor(color))
    }
}

final class ElapsedClockView: NSView {
    private var since = Date.distantPast
    private var font = NSFont.monospacedDigitSystemFont(ofSize: JC.Size.label, weight: .regular)
    private var color = NSColor.secondaryLabelColor
    private(set) var text = ""
    private var size = NSSize.zero
    private var timer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { size }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(since: Date, font: NSFont, color: NSColor) {
        let restyled = font != self.font || color != self.color
        let moved = since != self.since
        guard restyled || moved || text.isEmpty else { return }
        self.since = since; self.font = font; self.color = color
        refresh(force: restyled)
        if moved { schedule() }
    }

    /// Seconds until the text next changes, for `elapsed` seconds in.
    nonisolated static func untilNextChange(_ elapsed: TimeInterval) -> TimeInterval {
        let t = max(0, elapsed)
        let n = Int(t)
        let next = n < 60 ? Double(n + 1) : Double((n / 60 + 1) * 60)
        return max(0.05, next - t)
    }

    private func refresh(force: Bool = false) {
        let new = ElapsedText.format(Date().timeIntervalSince(since))
        guard force || new != text else { return }
        text = new
        setAccessibilityValue(new)
        let measured = (new as NSString).size(withAttributes: [.font: font])
        let fit = NSSize(width: ceil(measured.width), height: ceil(font.ascender - font.descender + font.leading))
        if fit != size {
            size = fit
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let h = font.ascender - font.descender + font.leading
        (text as NSString).draw(at: NSPoint(x: 0, y: (bounds.height - h) / 2), withAttributes: attrs)
    }

    // MARK: Timer

    private var onScreen: Bool { window?.occlusionState.contains(.visible) ?? false }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard onScreen else { return }
        let t = Timer(timeInterval: Self.untilNextChange(Date().timeIntervalSince(since)), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
                self?.schedule()
            }
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        occlusionChanged()
    }

    @objc private func occlusionChanged() {
        if onScreen { refresh() }
        schedule()
    }

    override func removeFromSuperview() {
        timer?.invalidate()
        timer = nil
        super.removeFromSuperview()
    }
}
