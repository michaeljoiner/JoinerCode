import SwiftUI
import JoinerProtocol

/// Wrapping row of chips.
struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = arrange(width: bounds.width, subviews: subviews)
        for (i, p) in r.origins.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var origins: [CGPoint] = []
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), origins)
    }
}

/// Side panel: the project's task board and file claims.
struct BoardPanel: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var newTitle = ""
    @State private var doneOpen = false

    var body: some View {
        let tasks = model.store.tasks(in: project.id)
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let blockers: (BoardTask) -> [BoardTask] = { t in t.blockedBy.compactMap { byID[$0] }.filter { $0.status != .done } }
        let inProgress = tasks.filter { $0.status == .inProgress }
        let pending = tasks.filter { $0.status == .pending }
        let ready = pending.filter { blockers($0).isEmpty }
        let blocked = pending.filter { !blockers($0).isEmpty }
        let review = tasks.filter { $0.status == .review }
        let done = tasks.filter { $0.status == .done }.sorted { $0.updatedAt > $1.updatedAt }
        let open = tasks.count - done.count

        VStack(alignment: .leading, spacing: JC.z(12)) {
            HStack(spacing: JC.z(8)) {
                Text("Board").font(JC.ui(JC.Size.heading, weight: .semibold))
                Spacer()
                InfoChip { Text("\(open) open") }
                InfoChip { Text("\(done.count) done") }
            }
            addField(nextNumber: (tasks.map(\.number).max() ?? 0) + 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: JC.z(8)) {
                    section("In progress", inProgress, drop: .inProgress, always: true, blockers: blockers)
                    section("Ready", ready, drop: .pending, always: true, blockers: blockers)
                    section("Blocked", blocked, drop: .pending, always: false, blockers: blockers)
                    section("Review", review, drop: .review, always: true, blockers: blockers)
                    doneSection(done, blockers: blockers)
                }
                .padding(.bottom, JC.z(4))
            }
            .scrollIndicators(.never)
            .frame(maxHeight: .infinity)
            ClaimsFooter(project: project)
        }
        .padding(JC.z(16))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.02))
    }

    private func addField(nextNumber: Int) -> some View {
        HStack(spacing: JC.z(8)) {
            Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(JC.secondary)
            TextField("Add task", text: $newTitle)
                .textFieldStyle(.plain).font(JC.ui(JC.Size.bodySmall))
                .onSubmit {
                    let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    model.send(.upsertTask(BoardTask(projectID: project.id, number: nextNumber, title: t)))
                    newTitle = ""
                }
        }
        .padding(.horizontal, JC.z(12)).frame(height: JC.z(32))
        .glassSurface(.pill, cornerRadius: JC.Radius.card)
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [BoardTask], drop: TaskStatus, always: Bool,
                         blockers: @escaping (BoardTask) -> [BoardTask]) -> some View {
        if always || !items.isEmpty {
            VStack(alignment: .leading, spacing: JC.z(8)) {
                HStack(spacing: JC.z(6)) {
                    SectionLabel(title)
                    if !items.isEmpty { Text("\(items.count)").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary) }
                }
                .padding(.top, JC.z(4))
                if items.isEmpty {
                    Text("Nothing here").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary.opacity(0.7))
                        .frame(maxWidth: .infinity, minHeight: JC.z(28))
                        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous)
                            .strokeBorder(JC.Fill.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                }
                ForEach(items) { t in TaskCard(task: t, blockers: blockers(t)) }
            }
            .dropDestination(for: String.self) { ids, _ in move(ids, to: drop); return true }
        }
    }

    @ViewBuilder
    private func doneSection(_ done: [BoardTask], blockers: @escaping (BoardTask) -> [BoardTask]) -> some View {
        if !done.isEmpty {
            VStack(alignment: .leading, spacing: JC.z(8)) {
                Button { withAnimation(.smooth(duration: 0.2)) { doneOpen.toggle() } } label: {
                    HStack(spacing: JC.z(6)) {
                        DisclosureChevron(open: doneOpen)
                        SectionLabel("Done")
                        Text("\(done.count)").font(JC.ui(JC.Size.caption))
                    }
                    .foregroundStyle(JC.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, JC.z(4))
                if doneOpen {
                    ForEach(done.prefix(5)) { t in TaskCard(task: t, blockers: blockers(t)) }
                    if done.count > 5 {
                        Text("\(done.count - 5) older not shown").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                    }
                }
            }
            .dropDestination(for: String.self) { ids, _ in move(ids, to: .done); return true }
        }
    }

    private func move(_ ids: [String], to status: TaskStatus) {
        for id in ids {
            guard var t = model.store.tasks.first(where: { $0.id == id }), t.projectID == project.id, t.status != status else { continue }
            t.status = status; t.updatedAt = .now
            model.send(.upsertTask(t))
        }
    }
}

struct TaskCard: View {
    @Environment(AppModel.self) private var model
    let task: BoardTask
    let blockers: [BoardTask]

    var body: some View {
        let assignee = task.assignee.flatMap { model.store.session($0) }
        VStack(alignment: .leading, spacing: JC.z(6)) {
            HStack(alignment: .firstTextBaseline, spacing: JC.z(8)) {
                Text("#\(task.number)").font(JC.ui(JC.Size.body, weight: .semibold)).foregroundStyle(Color.white.opacity(0.5))
                Text(task.title).font(JC.ui(JC.Size.body, weight: .semibold))
                    .foregroundStyle(task.status == .done ? JC.secondaryStrong : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ChipFlowLayout {
                if let s = assignee {
                    InfoChip {
                        Dot(color: s.state.color, size: 6)
                        Text(s.title + (s.state == .needsInput ? " · needs you" : ""))
                    }
                }
                if !blockers.isEmpty {
                    InfoChip { Text("after " + blockers.map { "#\($0.number)" }.joined(separator: ", ")) }
                }
                if let v = task.verificationLine {
                    InfoChip { Text(v).foregroundStyle(task.isVerifying ? JC.secondaryStrong : JC.amberText).lineLimit(1) }
                        .help(task.verification?.problems.joined(separator: "\n") ?? v)
                }
                if let s = assignee { sessionChips(s) }
                if assignee == nil && task.status == .pending && blockers.isEmpty { InfoChip { Text("unassigned") } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(10))
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
        .draggable(task.id)
        .contextMenu {
            ForEach([(TaskStatus.pending, "Move to Ready"), (.inProgress, "Move to In progress"),
                     (.review, "Move to Review"), (.done, "Move to Done")], id: \.0) { status, label in
                if status != task.status {
                    Button(label) { var t = task; t.status = status; t.updatedAt = .now; model.send(.upsertTask(t)) }
                }
            }
            Divider()
            Button("Delete", role: .destructive) { model.send(.removeTask(id: task.id)) }
        }
    }

    @ViewBuilder
    private func sessionChips(_ s: Session) -> some View {
        if let c = model.store.claims(in: s.projectID).first(where: { $0.sessionID == s.id && $0.expiresAt > .now }) {
            InfoChip { Text("\(c.pattern) claimed") }
        }
        if let d = model.bootedDevices.first(where: { $0.holderSessionID == s.id }) {
            InfoChip { Text(d.name.components(separatedBy: " · ").first ?? d.name) }
        }
        if let ch = s.changes, ch.filesChanged > 0 {
            InfoChip { Text("+\(ch.insertions) \u{2212}\(ch.deletions)") }
        }
        if let pr = s.pr, pr.checksTotal > 0 {
            if !pr.failing.isEmpty { InfoChip(tint: JC.redText) { Text("\(pr.failing.count) failing") } }
            else if pr.checksPassed == pr.checksTotal { InfoChip(tint: JC.greenText) { Text("checks pass") } }
        }
    }
}

struct ClaimsFooter: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        let claims = model.store.claims(in: project.id)
        if !claims.isEmpty {
            VStack(alignment: .leading, spacing: JC.z(6)) {
                SectionLabel("File claims").padding(.top, JC.z(4))
                // Time left only changes by the minute.
                TimelineView(.everyMinute) { ctx in
                    VStack(alignment: .leading, spacing: JC.z(6)) {
                        ForEach(claims.filter { $0.expiresAt > ctx.date }) { c in
                            HStack {
                                Text(c.pattern).font(JC.mono(JC.Size.small)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text("\(model.store.session(c.sessionID)?.title ?? "agent") · \(Self.left(c.expiresAt, from: ctx.date))")
                                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    static func left(_ date: Date, from now: Date) -> String {
        let m = max(1, Int(date.timeIntervalSince(now) / 60))
        return m >= 60 ? "\(m / 60)h" : "\(m)m"
    }
}
