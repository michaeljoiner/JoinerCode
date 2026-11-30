import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// Two to four agents side by side: one row for two or three, a 2x2 grid for four. Clicking a pane's
/// header focuses it (the header follows the focused agent). Each pane shows its own attention card.
struct SplitTerminals: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let ids: [SessionID]
    let focused: SessionID?

    var body: some View {
        // One lookup table per pass instead of a scan of every session per pane.
        let byID = Dictionary(model.store.sessions(in: project.id).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Equal cells, each tile offered exactly its own (`TileGrid`): stacks measured every tile's
        // terminal at two more widths on each change. One flat list, so a tile keeps its identity (and
        // its terminal) when a fourth one moves it to the second row.
        // Edge to edge like a single terminal: the tiles touch, split by hairlines.
        let shown = ids.filter { byID[$0] != nil }
        TileGrid(spacing: 0) {
            ForEach(shown, id: \.self) { id in
                if let s = byID[id] { pane(s) }
            }
        }
        .overlay {
            GeometryReader { g in
                Path { p in
                    for line in Self.dividers(shown.count, in: g.size) {
                        p.move(to: line.from); p.addLine(to: line.to)
                    }
                }
                .stroke(JC.Fill.hairline, lineWidth: 1)
            }
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The lines between `count` tiles laid out by `TileGrid` with no spacing.
    static func dividers(_ count: Int, in size: CGSize) -> [(from: CGPoint, to: CGPoint)] {
        let (columns, rows) = TileGrid.shape(count)
        guard columns > 0 else { return [] }
        let w = size.width / CGFloat(columns), h = size.height / CGFloat(rows)
        let vertical = (1..<max(1, columns)).map { c in
            (from: CGPoint(x: (w * CGFloat(c)).rounded(), y: 0), to: CGPoint(x: (w * CGFloat(c)).rounded(), y: size.height))
        }
        let horizontal = (1..<max(1, rows)).map { r in
            (from: CGPoint(x: 0, y: (h * CGFloat(r)).rounded()), to: CGPoint(x: size.width, y: (h * CGFloat(r)).rounded()))
        }
        return vertical + horizontal
    }

    private func pane(_ s: Session) -> some View {
        let on = s.id == focused
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                HarnessLogo(harnessID: s.harnessID, glyph: model.store.harness(s.harnessID)?.glyph ?? "terminal", size: 12)
                Dot(color: s.state.color, size: 6)
                Text(model.displayTitle(s)).font(JC.ui(JC.Size.small, weight: on ? .semibold : .regular)).lineLimit(1)
                Text(s.state.label).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button { withAnimation(.smooth(duration: 0.2)) { model.removeFromSplit(s.id, in: project.id) } } label: {
                    Image(systemName: "xmark").font(JC.ui(JC.Size.micro, weight: .bold)).foregroundStyle(JC.secondary)
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Remove from side by side")
            }
            .padding(.horizontal, 12).frame(height: 30)
            .contentShape(Rectangle())
            .onTapGesture { model.selectedSession[project.id] = s.id }
            Group {
                if model.isDemo {
                    DemoTerminal(session: s, fontSize: 11.5)
                } else {
                    AgentTerminal(session: s, wantsFocus: s.id == focused)
                }
            }
            .overlay(alignment: .bottom) { AttentionBar(sessionID: s.id).padding(8) }
            .simultaneousGesture(TapGesture().onEnded { model.selectedSession[project.id] = s.id })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The focused tile: a line in its state's color along its top, no frame.
        .overlay(alignment: .top) {
            Rectangle().fill(s.state.color.opacity(on ? 0.75 : 0)).frame(height: 2)
        }
        .clipped()
    }
}
