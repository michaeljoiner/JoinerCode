import SwiftUI

/// Left-to-right flow layout that wraps to new rows. With no width proposed it measures as one row. A
/// subview wider than the whole width gets that width (a long button label truncates) instead of
/// spilling past the edge.
struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = arrange(width: bounds.width, subviews: subviews)
        for (i, f) in r.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(f.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var frames: [CGRect] = []
        for s in subviews {
            var sz = s.sizeThatFits(.unspecified)
            if sz.width > width { sz = s.sizeThatFits(ProposedViewSize(width: width, height: nil)); sz.width = min(sz.width, width) }
            if x > 0, x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), frames)
    }
}

/// Two subviews, text then buttons: side by side while the text keeps at least `minText`, otherwise the
/// buttons go under the text (indented by `indent`) and wrap there. The row never asks for more width
/// than it is given, so long answer labels can't push a column past its edges.
struct TextThenButtonsLayout: Layout {
    var spacing: CGFloat
    var minText: CGFloat
    var indent: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let b = subviews[1].sizeThatFits(.unspecified)
        guard let w = proposal.width else {
            let t = subviews[0].sizeThatFits(.unspecified)
            return CGSize(width: t.width + spacing + b.width, height: max(t.height, b.height))
        }
        if sideBySide(w, b.width) {
            let t = subviews[0].sizeThatFits(ProposedViewSize(width: w - spacing - b.width, height: nil))
            return CGSize(width: w, height: max(t.height, b.height))
        }
        let t = subviews[0].sizeThatFits(ProposedViewSize(width: w, height: nil))
        let bw = max(0, w - indent)
        let bs = subviews[1].sizeThatFits(ProposedViewSize(width: bw, height: nil))
        return CGSize(width: w, height: t.height + spacing + bs.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let w = bounds.width
        let b = subviews[1].sizeThatFits(.unspecified)
        if sideBySide(w, b.width) {
            let tw = w - spacing - b.width
            let t = subviews[0].sizeThatFits(ProposedViewSize(width: tw, height: nil))
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY - t.height / 2),
                              proposal: ProposedViewSize(width: tw, height: t.height))
            subviews[1].place(at: CGPoint(x: bounds.maxX - b.width, y: bounds.midY - b.height / 2), proposal: ProposedViewSize(b))
            return
        }
        let t = subviews[0].sizeThatFits(ProposedViewSize(width: w, height: nil))
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: w, height: t.height))
        let bw = max(0, w - indent)
        let bs = subviews[1].sizeThatFits(ProposedViewSize(width: bw, height: nil))
        subviews[1].place(at: CGPoint(x: bounds.minX + indent, y: bounds.minY + t.height + spacing),
                          proposal: ProposedViewSize(width: bw, height: bs.height))
    }

    private func sideBySide(_ width: CGFloat, _ buttons: CGFloat) -> Bool {
        width - spacing - buttons >= minText
    }
}
