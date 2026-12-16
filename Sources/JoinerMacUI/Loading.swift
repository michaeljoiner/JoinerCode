import AppKit
import SwiftUI

// The app's one activity indicator and its loading placeholders. Both animate in Core Animation (the
// render server runs them, the app does no work per frame), only while the window can be seen, and
// stand still under Reduce Motion (`VisibleAnimationView`).

/// A small turning arc sized to the text beside it: the same mark as a working agent in the sidebar,
/// in a quiet color unless the caller passes one.
struct JCSpinner: View {
    var size: CGFloat = 12
    var color: Color = JC.secondaryStrong

    var body: some View {
        SpinningRing(color: color, size: size * UIScale.shared.factor)
            .accessibilityLabel("Loading")
    }
}

/// A placeholder bar that pulses softly while what it stands for loads.
struct SkeletonBar: View {
    var width: CGFloat? = nil
    /// Nil fills the height offered.
    var height: CGFloat? = 10
    var radius: CGFloat = 4

    var body: some View {
        PulseLayer(radius: radius)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
            .accessibilityHidden(true)
    }
}

/// Rows of a table or list while it loads (Usage, past conversations).
struct SkeletonRows: View {
    var rows = 5
    var height: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: JC.Space.m) {
            ForEach(0..<rows, id: \.self) { i in
                HStack(spacing: JC.Space.m) {
                    SkeletonBar(width: 16, height: height, radius: height / 2)
                    SkeletonBar(width: [180, 140, 210, 160, 120][i % 5], height: height)
                    Spacer(minLength: JC.Space.xl)
                    SkeletonBar(width: 48, height: height)
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

private struct PulseLayer: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> PulseView { PulseView() }
    func updateNSView(_ v: PulseView, context: Context) { v.layer?.cornerRadius = radius }

    final class PulseView: VisibleAnimationView {
        /// One period for every bar, started on the same beat, so the bars on screen pulse together.
        private static let period: CFTimeInterval = 1.1

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = QI.nsColor(QI.Hex.text, alpha: (0.075, 0.075)).cgColor
            layer?.cornerCurve = .continuous
        }
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            updateAnimating()
        }

        override func startAnimating() {
            guard let layer, layer.animation(forKey: "pulse") == nil else { return }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0.45
            a.duration = Self.period
            a.autoreverses = true
            a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a.isRemovedOnCompletion = false
            let now = CACurrentMediaTime()
            a.beginTime = now - now.truncatingRemainder(dividingBy: Self.period * 2)
            layer.add(a, forKey: "pulse")
        }

        override func stopAnimating() { layer?.removeAnimation(forKey: "pulse") }
    }
}
