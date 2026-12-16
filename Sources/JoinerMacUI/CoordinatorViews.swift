import SwiftUI
import JoinerProtocol

/// Small rounded label used in the session strip, board cards and changes view.
struct InfoChip<Content: View>: View {
    var tint: Color? = nil
    var height: CGFloat = 22
    /// Just the text, no capsule: for rows that are already busy.
    var plain = false
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 6) { content }
            .font(JC.ui(JC.Size.caption))
            .foregroundStyle(tint ?? Color(red: 235 / 255, green: 235 / 255, blue: 245 / 255).opacity(0.78))
            .padding(.horizontal, plain ? 0 : 9)
            .frame(height: height)
            .background(Capsule().fill(plain ? Color.clear : tint.map { $0.opacity(0.14) } ?? JC.Fill.control))
    }
}

/// Mini ring showing context window usage.
struct ContextRing: View {
    let percent: Double
    var size: CGFloat = 14
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.14), lineWidth: size * 0.14)
            Circle().trim(from: 0, to: min(1, max(0, percent / 100)))
                .stroke(contextColor(percent), style: StrokeStyle(lineWidth: size * 0.14, lineCap: .butt))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
    }
}

/// Blue below 70, amber from 70, orange from 85, red from 95.
func contextColor(_ percent: Double) -> Color {
    if percent >= 95 { return JC.red }
    if percent >= 85 { return JC.orange }
    if percent >= 70 { return JC.amber }
    return JC.blue
}

