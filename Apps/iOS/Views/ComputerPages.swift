import SwiftUI
import JoinerRemoteKit

/// One page per paired computer, swiped left and right, with "Add computer" last when asked for.
/// Each page gets its computer in the environment. The Agents tab and the computer tab share the
/// same current page, so swiping one moves the other.
struct ComputerPager<Page: View>: View {
    @Environment(AppModel.self) private var model
    var includeAdd: Bool
    @ViewBuilder var page: (Computer) -> Page

    var body: some View {
        TabView(selection: selection) {
            ForEach(model.computers) { c in
                page(c)
                    .environment(c)
                    .tag(ComputerPage.computer(c.id))
            }
            if includeAdd {
                AddComputerPage().tag(ComputerPage.add)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .background(JC.bg)
        .safeAreaInset(edge: .top, spacing: 0) {
            PageDots(includeAdd: includeAdd)
        }
    }

    private var selection: Binding<ComputerPage> {
        if includeAdd {
            return Binding(get: { model.agentsPage }, set: { model.agentsPage = $0 })
        }
        return Binding(get: { .computer(model.current?.id ?? "") },
                       set: { if case .computer(let id) = $0 { model.select(id) } })
    }
}

/// Small dots under the header, one per computer, and a plus for the "Add computer" page.
/// Tapping a dot moves to that page.
struct PageDots: View {
    @Environment(AppModel.self) private var model
    var includeAdd: Bool

    var body: some View {
        let onAdd = includeAdd && model.agentsPage == .add
        HStack(spacing: 8) {
            ForEach(model.computers) { c in
                let on = !onAdd && c.id == model.current?.id
                Button { withAnimation(.snappy) { model.select(c.id) } } label: {
                    Circle().fill(on ? JC.text : JC.text2.opacity(0.45)).frame(width: 7, height: 7)
                        .padding(4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.name)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            if includeAdd {
                Button { withAnimation(.snappy) { model.agentsPage = .add } } label: {
                    Image(systemName: "plus").font(.system(size: 8, weight: .bold))
                        .foregroundStyle(onAdd ? JC.text : JC.text2.opacity(0.6))
                        .frame(width: 7, height: 7).padding(4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add computer")
                .accessibilityAddTraits(onAdd ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 2)
        .background(JC.bg)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Computers")
    }
}

/// A computer's glyph: a Mac mini for a Mac, a tower for a PC.
struct ComputerGlyph: View {
    var kind: ComputerPlatform
    var size: CGFloat = 15

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(JC.text2)
            .accessibilityHidden(true)
    }
}

/// Name, glyph and connection dot: the header of a computer's page.
struct ComputerHeader: View {
    @Environment(Computer.self) private var computer: Computer?

    var body: some View {
        if let computer {
            HStack(spacing: 7) {
                ComputerGlyph(kind: computer.kind, size: 17)
                Text(computer.name)
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(JC.text)
                    .lineLimit(1)
                // Color only when something is wrong.
                if !computer.isReachable {
                    Circle().fill(QI.error).frame(width: QI.Metric.markDot, height: QI.Metric.markDot)
                }
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(computer.name), \(computer.isReachable ? "connected" : "unreachable")")
            .accessibilityAddTraits(.isHeader)
        }
    }
}

extension View {
    /// The tab root's title when there are pages: the current computer's header, or "Add computer"
    /// on the last page. Same place and type as `screenTitle`.
    func computerScreenTitle(includeAdd: Bool = true) -> some View {
        modifier(ComputerScreenTitle(includeAdd: includeAdd))
    }
}

private struct ComputerScreenTitle: ViewModifier {
    @Environment(AppModel.self) private var model
    var includeAdd: Bool

    func body(content: Content) -> some View {
        let onAdd = includeAdd && model.agentsPage == .add
        content
            .navigationTitle(onAdd ? "Add computer" : (model.current?.name ?? "Computer"))
            .toolbarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if onAdd {
                        Text("Add computer")
                            .font(.system(size: 22, weight: .semibold))
                            .tracking(-0.3)
                            .foregroundStyle(JC.text)
                            .fixedSize()
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        ComputerHeader().environment(model.current)
                    }
                }
            }
    }
}

/// The last page of the Agents tab: pair another computer.
struct AddComputerPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "plus.rectangle.on.rectangle")
                .font(.system(size: JC.heroIcon, weight: .light))
                .foregroundStyle(JC.text2)
            Text("Add a computer").font(.title3.weight(.semibold)).foregroundStyle(JC.text)
            Text("Pair another Mac or PC to see its agents here. On that computer open JoinerCode Settings, Devices, Add phone.")
                .font(.subheadline).foregroundStyle(JC.text2).multilineTextAlignment(.center)
            Button("Scan pairing code") { model.addComputer() }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 260)
                .padding(.top, 4)
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JC.bg)
    }
}
