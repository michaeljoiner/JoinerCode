import AppKit
import SwiftUI
import JoinerProtocol

/// The one status mark a row carries. The same table on every
/// client: color only for needs you and failures, a spinner while it works, a muted check once done.
enum StatusMark: Equatable, Sendable {
    /// Working or starting: a small spinner in `accent`.
    case spinner
    /// Needs you: a dot in `attention` with its halo.
    case attention
    /// Done: a check in `textMuted` (the row fades).
    case check
    /// Failed (the `error` state, or ended with an open failure card): a dot in `error`.
    case failed
    /// Rate limited or waiting for resources: an hourglass in `textMuted`, the reason as its tooltip.
    case hourglass
    /// Parked: a pause glyph in `textMuted` (the row fades).
    case paused
    /// Ready or ended: nothing.
    case none

    /// The mark for a session in `state`. `failureCard` is true when the session has an open failure
    /// card (`Attention.failure`), which marks an ended session as failed.
    static func of(_ state: SessionState, failureCard: Bool = false) -> StatusMark {
        if failureCard { return .failed }
        switch state {
        case .starting, .working: return .spinner
        case .needsInput: return .attention
        case .done: return .check
        case .error: return .failed
        case .rateLimited, .waitingForResources: return .hourglass
        case .parked: return .paused
        case .ready, .exited: return .none
        }
    }

    /// The whole row fades (`QI.Metric.doneOpacity`): done and parked agents. Ended rows fade too, but
    /// they sit under History, which applies its own fade.
    static func rowFades(_ state: SessionState, failureCard: Bool = false) -> Bool {
        guard !failureCard else { return false }
        return state == .done || state == .parked
    }
}

/// Draws a `StatusMark` at row size.
struct StatusMarkView: View {
    let mark: StatusMark
    /// The reason, for the hourglass's tooltip and for VoiceOver.
    var label: String = ""
    var size: CGFloat = QI.Metric.markSpinner

    var body: some View {
        Group {
            switch mark {
            case .spinner: SpinningRing(color: QI.accent, size: JC.z(size))
            case .attention:
                Circle().fill(QI.attention)
                    .frame(width: JC.z(QI.Metric.markDot), height: JC.z(QI.Metric.markDot))
                    .padding(JC.z(QI.Metric.markHalo))
                    .background(Circle().fill(QI.attentionHalo))
            case .failed:
                Circle().fill(QI.error).frame(width: JC.z(QI.Metric.markDot), height: JC.z(QI.Metric.markDot))
            case .check:
                Image(systemName: "checkmark").font(JC.ui(JC.Size.micro, weight: .semibold)).foregroundStyle(QI.textMuted)
            case .hourglass:
                Image(systemName: "hourglass").font(JC.ui(JC.Size.micro, weight: .semibold)).foregroundStyle(QI.textMuted)
            case .paused:
                Image(systemName: "pause.fill").font(JC.ui(JC.Size.micro, weight: .semibold)).foregroundStyle(QI.textMuted)
            case .none: EmptyView()
            }
        }
        .frame(minWidth: JC.z(size + 2 * QI.Metric.markHalo), minHeight: JC.z(size))
        .help(mark == .hourglass ? label : "")
        .accessibilityLabel(label)
        .accessibilityHidden(mark == .none)
    }
}

/// An agent's state as its status mark, for places that only have a state. Kept for the callers
/// that drew the old colored badges; `quietDone` no longer changes anything (done is always quiet).
struct AgentStateBadge: View {
    let state: SessionState
    var size: CGFloat = 12
    var quietDone = false

    var body: some View {
        StatusMarkView(mark: .of(state), label: state.label, size: min(size, QI.Metric.markSpinner))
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
        RingLayer(color: NSColor(color), lineWidth: max(QI.Metric.markSpinnerStroke, size * 0.145))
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
            track.strokeColor = color.withAlphaComponent(QI.Metric.markSpinnerTrackOpacity).cgColor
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
