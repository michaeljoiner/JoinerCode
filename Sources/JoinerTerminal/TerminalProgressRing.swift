import SwiftUI
import JoinerProtocol

/// A thin ring for a session's OSC 9;4 progress, for its sidebar row. Draws nothing while the
/// terminal reports none. Reads only that session's activity, so other sessions' ticks don't
/// redraw it; the indeterminate state is a static partial arc (no animation running while idle).
public struct TerminalProgressRing: View {
    let activity: TerminalSessionActivity
    var size: CGFloat
    var tint: Color

    @MainActor
    public init(sessionID: SessionID, size: CGFloat = 12, tint: Color = .accentColor) {
        activity = TerminalActivity.shared.session(sessionID)
        self.size = size
        self.tint = tint
    }

    public var body: some View {
        if let p = activity.progress {
            let line = max(1.5, size / 7)
            let color: Color = p.state == .error ? .red : p.state == .paused ? .yellow : tint
            ZStack {
                Circle().stroke(color.opacity(0.22), lineWidth: line)
                Circle()
                    .trim(from: 0, to: Self.arc(p))
                    .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel(Self.label(p))
        }
    }

    /// How much of the ring is drawn: the fraction, or a quarter when there's no number.
    nonisolated static func arc(_ p: TerminalProgress) -> CGFloat {
        guard p.state != .indeterminate, let f = p.fraction else { return 0.25 }
        return CGFloat(max(0.02, min(1, f)))
    }

    nonisolated static func label(_ p: TerminalProgress) -> String {
        let percent = p.fraction.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
        switch p.state {
        case .running: return "Progress" + percent
        case .indeterminate: return "Working"
        case .paused: return "Paused" + percent
        case .error: return "Error" + percent
        }
    }
}
