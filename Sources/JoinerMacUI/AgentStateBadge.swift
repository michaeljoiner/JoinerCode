import AppKit
import SwiftUI
import JoinerProtocol

/// What an agent is doing, readable at a glance: a turning ring while it works, a check once it has
/// finished, a stop mark once it has ended. Shapes differ as well as colors, so the states read apart
/// at tab size.
struct AgentStateBadge: View {
    let state: SessionState
    var size: CGFloat = 12
    /// A bare grey check for done, for long lists (the sidebar) where a column of green discs would
    /// shout louder than the one agent that needs you.
    var quietDone = false

    var body: some View {
        Group {
            switch state {
            case .working: SpinningRing(color: JC.blue, size: size)
            case .starting: SpinningRing(color: JC.blue.opacity(0.55), size: size)
            case .needsInput: symbol("exclamationmark.circle.fill", JC.amber)
            case .done where quietDone:
                Image(systemName: "checkmark").font(JC.ui(JC.Size.micro, weight: .semibold)).foregroundStyle(JC.secondary)
            case .done: symbol("checkmark.circle.fill", JC.green)
            case .ready: symbol("circle", JC.green.opacity(0.8))
            case .error: symbol("xmark.octagon.fill", JC.red)
            case .rateLimited, .waitingForResources: symbol("hourglass.circle.fill", state.color)
            case .parked: symbol("pause.circle.fill", JC.idle)
            case .exited: symbol("stop.circle.fill", JC.idle)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(state.label)
    }

    private func symbol(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).resizable().scaledToFit().foregroundStyle(color)
    }
}

/// A ring that turns. The turning is a Core Animation layer animation, which the render server runs
/// on its own: the app does no work per frame. (A SwiftUI `repeatForever` animation is stepped by
/// SwiftUI in this process every frame, which re-laid-out the whole window 60 times a second for
/// every working agent on screen.)
struct SpinningRing: View {
    let color: Color
    var size: CGFloat

    var body: some View {
        RingLayer(color: NSColor(color), lineWidth: max(1.5, size * 0.16))
            .padding(size * 0.08)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct RingLayer: NSViewRepresentable {
    let color: NSColor
    let lineWidth: CGFloat

    func makeNSView(context: Context) -> RingView { RingView() }
    func updateNSView(_ v: RingView, context: Context) { v.configure(color: color, lineWidth: lineWidth) }

    final class RingView: VisibleAnimationView {
        private let track = CAShapeLayer(), arc = CAShapeLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for l in [track, arc] { l.fillColor = nil; layer?.addSublayer(l) }
            arc.lineCap = .round
            arc.strokeEnd = 0.3
        }
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(color: NSColor, lineWidth: CGFloat) {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            track.strokeColor = color.withAlphaComponent(0.22).cgColor
            arc.strokeColor = color.cgColor
            track.lineWidth = lineWidth; arc.lineWidth = lineWidth
            CATransaction.commit()
            needsLayout = true
        }

        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            let inset = track.lineWidth / 2
            let path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
            for l in [track, arc] { l.frame = bounds; l.path = path }
            CATransaction.commit()
            updateAnimating()
        }

        override func startAnimating() {
            guard arc.animation(forKey: "spin") == nil else { return }
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = 0
            a.toValue = -2 * Double.pi // clockwise
            a.duration = 0.9
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            arc.add(a, forKey: "spin")
        }

        override func stopAnimating() { arc.removeAnimation(forKey: "spin") }
    }
}

/// A view with an endless Core Animation that runs only while someone can see it: stopped while
/// its window is covered or minimized or the app is in the background, started again on return.
/// The render server runs these animations, but each frame still makes WindowServer recomposite
/// the translucent, blurred window.
class VisibleAnimationView: NSView {
    /// Adds the animation if it isn't running. Subclasses override.
    func startAnimating() {}
    /// Removes the animation. Subclasses override.
    func stopAnimating() {}

    /// Visible, and the person hasn't asked macOS to reduce motion (then the mark stands still).
    private var canBeSeen: Bool {
        guard let window, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        return NSApp.isActive && window.occlusionState.contains(.visible)
    }

    func updateAnimating() {
        if canBeSeen { startAnimating() } else { stopAnimating() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        if let window {
            center.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(self, selector: #selector(visibilityChanged), name: NSApplication.didBecomeActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(visibilityChanged), name: NSApplication.didResignActiveNotification, object: nil)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(visibilityChanged),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        } else {
            NSWorkspace.shared.notificationCenter.removeObserver(self)
        }
        updateAnimating()
    }

    @objc private func visibilityChanged(_ note: Notification) { updateAnimating() }
}
