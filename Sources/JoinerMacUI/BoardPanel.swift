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

/// Full workspace: the project's task board and file claims.
struct BoardPanel: View {
    @Environment(AppModel.self) private var model
    let project: Project
    /// A winner waiting for the merge confirmation.
    @State private var mergeAsk: (run: TournamentRunSummary, candidate: TournamentCandidateSummary)?
    @State private var query = ""
    /// The task just added from the To do column, until its card is there to scroll to.
    @State private var addedTask: TaskID?
    @State private var targeted: TaskStatus?

    var body: some View {
        let all = model.store.tasks(in: project.id)
        let tasks = all.filter { query.isEmpty || "#\($0.number) \($0.title) \($0.note ?? "") \($0.body)".localizedCaseInsensitiveContains(query) }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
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
                Text("Board").font(QI.Typo.title)
                InfoChip { Text("\(open) open") }
                Spacer()
                TextField("Find a task", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Button("Agents", systemImage: "terminal") { model.togglePanel(.board, in: project.id) }
            }
            if !model.tournaments(in: project.id).isEmpty || model.tournamentNote != nil {
                ScrollView { tournamentSection }.frame(maxHeight: 180)
            }
            GeometryReader { geo in
                let w = max(JC.z(236), (geo.size.width - 36) / 4)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        lane("To do", ready + blocked, .pending, JC.secondary, w, blockers,
                             nextNumber: (all.map(\.number).max() ?? 0) + 1)
                        lane("In progress", inProgress, .inProgress, JC.blue, w, blockers)
                        lane("Review", review, .review, JC.amber, w, blockers)
                        lane("Done", done, .done, JC.greenText, w, blockers)
                    }
                    .frame(height: geo.size.height)
                }
            }
            ClaimsFooter(project: project)
        }
        .padding(JC.z(16))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(QI.text.opacity(0.02))
        .onChange(of: model.boardSearchTask, initial: true) { _, task in
            guard let task, task.projectID == project.id else { return }
            query = "#\(task.number) "
            model.boardSearchTask = nil
        }
    }

    @ViewBuilder
    private var tournamentSection: some View {
        let runs = model.tournaments(in: project.id).prefix(3)
        // Only while a run exists; a note about one that didn't start shows on its own line.
        if runs.isEmpty, let note = model.tournamentNote {
            tournamentNoteLine(note)
        }
        if !runs.isEmpty {
            VStack(alignment: .leading, spacing: JC.z(10)) {
                ForEach(Array(runs), id: \.runID) { run in
                    TournamentCard(run: run, onMerge: { mergeAsk = (run, $0) }, merging: model.mergingRunID == run.runID)
                }
                if let note = model.tournamentNote { tournamentNoteLine(note) }
            }
            .confirmationDialog("Merge \(mergeAsk?.candidate.slot.harnessID ?? "the winner")'s branch?", isPresented: Binding(
                get: { mergeAsk != nil }, set: { if !$0 { mergeAsk = nil } })) {
                Button("Merge winner") { if let a = mergeAsk { model.mergeTournamentWinner(a.run, candidate: a.candidate) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This merges \(mergeAsk?.candidate.branch ?? "the branch") into the project's current branch.")
            }
        }
    }

    private func tournamentNoteLine(_ note: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(note).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Dismiss") { model.tournamentNote = nil }.buttonStyle(.plain)
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
        }
    }

    private func add(_ title: String, number: Int) {
        let t = BoardTask(projectID: project.id, number: number, title: title)
        // A search would hide the new card.
        query = ""
        addedTask = t.id
        model.send(.upsertTask(t))
    }

    private func lane(_ title: String, _ items: [BoardTask], _ status: TaskStatus, _ tint: Color,
                      _ width: CGFloat, _ blockers: @escaping (BoardTask) -> [BoardTask],
                      nextNumber: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(title).font(JC.ui(JC.Size.body, weight: .semibold))
                Spacer()
                Text("\(items.count)").monospacedDigit().foregroundStyle(JC.secondary)
            }.padding(.horizontal, 4)
            // Above the list, so it stays in reach however far the column is scrolled.
            if let nextNumber { AddTaskCard { add($0, number: nextNumber) } }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if items.isEmpty {
                            Text(query.isEmpty ? "Drop a task here" : "No matches")
                                .foregroundStyle(JC.secondary).frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                        ForEach(items) { task in TaskCard(task: task, blockers: blockers(task)) }
                    }
                }
                // New tasks go last in To do, often below the fold.
                .onChange(of: items.map(\.id)) { _, ids in
                    guard nextNumber != nil, let id = addedTask, ids.contains(id) else { return }
                    addedTask = nil
                    withAnimation(.snappy) { scroll.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        .padding(10).frame(width: width)
        .background(RoundedRectangle(cornerRadius: 14).fill(targeted == status ? tint.opacity(0.14) : QI.text.opacity(0.035)))
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { ids, _ in
            move(ids, to: status)
        } isTargeted: { active in
            if active { targeted = status } else if targeted == status { targeted = nil }
        }
    }

    private func move(_ ids: [String], to status: TaskStatus) -> Bool {
        var moved = false
        for id in ids {
            guard var t = model.store.tasks.first(where: { $0.id == id }), t.projectID == project.id, t.status != status else { continue }
            moved = true
            t.status = status; t.updatedAt = .now
            model.send(.upsertTask(t))
        }
        return moved
    }
}

/// "Add task" at the top of the To do column: a quiet row that opens into a card-sized field. Return adds
/// the task and keeps the field open for the next one; Esc, or clicking away while it's empty, closes it.
struct AddTaskCard: View {
    let add: (String) -> Void
    @State private var editing: Bool
    @State private var title = ""
    @State private var hovering = false
    @FocusState private var focused: Bool

    init(editing: Bool = false, add: @escaping (String) -> Void) {
        self.add = add
        _editing = State(initialValue: editing)
    }

    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if editing { field } else { row }
    }

    private var row: some View {
        Button { editing = true } label: {
            HStack(spacing: JC.z(6)) {
                Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold))
                Text("Add task").font(JC.ui(JC.Size.bodySmall))
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovering ? QI.text : JC.secondary)
            .padding(.horizontal, JC.z(12)).frame(height: JC.z(30))
            .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(hovering ? JC.Fill.card : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            TextField("What needs doing?", text: $title, axis: .vertical)
                .textFieldStyle(.plain).font(JC.ui(JC.Size.body)).lineLimit(1...5)
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand(perform: close)
            HStack(spacing: JC.z(8)) {
                Spacer(minLength: 0)
                Button("Cancel", action: close).buttonStyle(RectButtonStyle(kind: .plain))
                Button("Add", action: submit).buttonStyle(RectButtonStyle(kind: .filled(QI.accent, QI.onAccent)))
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(10))
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(QI.accent.opacity(0.6), lineWidth: 1))
        .onAppear { focused = true }
        .onChange(of: focused) { _, on in if !on, trimmed.isEmpty { editing = false } }
    }

    private func submit() {
        guard !trimmed.isEmpty else { return }
        add(trimmed)
        title = ""
        focused = true
    }

    private func close() {
        title = ""
        editing = false
    }
}

/// One task: number, title, one state pill and the assignee's dot. Everything else (blockers, checks,
/// claims, the device, the diff, the pull request) is in the popover a click opens.
struct TaskCard: View {
    @Environment(AppModel.self) private var model
    let task: BoardTask
    let blockers: [BoardTask]
    @State private var showDetail = false

    /// The card's one pill, most pressing first.
    enum Pill: Equatable {
        case needsYou, failing(Int), verification(String, running: Bool), after(String), unassigned, checksPass

        var text: String {
            switch self {
            case .needsYou: "Needs you"
            case .failing(let n): "\(n) failing"
            case .verification(let v, _): v
            case .after(let list): "after " + list
            case .unassigned: "unassigned"
            case .checksPass: "checks pass"
            }
        }

        var color: Color {
            switch self {
            case .needsYou: QI.attentionText
            case .failing: QI.errorText
            case .verification(_, let running): running ? QI.textMuted : QI.attentionText
            case .after, .unassigned, .checksPass: QI.textMuted
            }
        }
    }

    static func pill(task: BoardTask, blockers: [BoardTask], assignee: Session?) -> Pill? {
        if assignee?.state == .needsInput { return .needsYou }
        if let pr = assignee?.pr, pr.checksTotal > 0, !pr.failing.isEmpty { return .failing(pr.failing.count) }
        if let v = task.verificationLine { return .verification(v, running: task.isVerifying) }
        if !blockers.isEmpty { return .after(blockers.map { "#\($0.number)" }.joined(separator: ", ")) }
        if assignee == nil && task.status == .pending { return .unassigned }
        if let pr = assignee?.pr, pr.checksTotal > 0, pr.checksPassed == pr.checksTotal { return .checksPass }
        return nil
    }

    var body: some View {
        let assignee = task.assignee.flatMap { model.store.session($0) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("#\(task.number)").font(.caption.monospacedDigit()).foregroundStyle(QI.textMuted)
                Spacer()
                if let p = Self.pill(task: task, blockers: blockers, assignee: assignee) {
                    Text(p.text).font(.caption.weight(.medium)).foregroundStyle(p.color).lineLimit(1)
                }
            }
            Text(task.title).font(JC.ui(JC.Size.body, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if let note = task.verification?.problems.first ?? task.note, !note.isEmpty {
                Text(note).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(3)
            }
            if let s = assignee {
                HStack {
                    Dot(color: s.state.color, size: JC.z(QI.Metric.markDot))
                    Text(s.title).lineLimit(1)
                    Spacer()
                    if model.bootedDevices.contains(where: { $0.holderSessionID == s.id }) { Image(systemName: "iphone") }
                }.font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(10))
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        .onTapGesture { showDetail = true }
        .accessibilityAction(named: "View task") { showDetail = true }
        .popover(isPresented: $showDetail, arrowEdge: .leading) {
            ScrollView { detail(assignee) }.frame(width: JC.z(420)).frame(maxHeight: 540)
        }
        .draggable(task.id)
        .contextMenu {
            ForEach([(TaskStatus.pending, "Move to To do"), (.inProgress, "Move to In progress"),
                     (.review, "Move to Review"), (.done, "Move to Done")], id: \.0) { status, label in
                if status != task.status {
                    Button(label) { var t = task; t.status = status; t.updatedAt = .now; model.send(.upsertTask(t)) }
                }
            }
            Divider()
            Button("Delete", role: .destructive) { model.send(.removeTask(id: task.id)) }
        }
    }

    /// Every detail the card used to show as pills, one row each.
    private func detail(_ assignee: Session?) -> some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            Text("#\(task.number) \(task.title)").font(QI.Typo.title).fixedSize(horizontal: false, vertical: true)
            if !task.body.isEmpty { detailRow("Goal", task.body) }
            if let note = task.note, !note.isEmpty {
                detailRow("Worker", note)
                if let root = assignee?.cwd ?? model.store.project(task.projectID)?.rootPath {
                    TaskEvidence(root: root, note: note, number: task.number, revision: task.updatedAt)
                }
            }
            if let s = assignee {
                detailRow("Agent", s.title + (s.state == .needsInput ? " · needs you" : "")) {
                    Button("Open") { showDetail = false; model.pick(s) }
                        .buttonStyle(.plain).foregroundStyle(QI.accent)
                }
            } else {
                detailRow("Agent", "Unassigned")
                if blockers.isEmpty && task.status != .done && !task.isVerifying {
                    Button("Assign an agent…", systemImage: "person.badge.plus") {
                        showDetail = false
                        let prompt = ["Work on board task #\(task.number): \(task.title)", task.body,
                                      task.note ?? "", "Confirm task ownership before editing. Report the outcome and what you tested with task_complete."]
                            .filter { !$0.isEmpty }.joined(separator: "\n\n")
                        model.openLauncher(project: task.projectID, prompt: prompt, task: task)
                    }
                }
            }
            if !blockers.isEmpty {
                detailRow("After", blockers.map { "#\($0.number) \($0.title)" }.joined(separator: ", "))
            }
            if let v = task.verificationLine {
                let verifierSummary = ([v, task.verification?.note].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: "\n")
                detailRow("Verifier", verifierSummary)
                if let problems = task.verification?.problems, !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(problems.indices, id: \.self) { index in
                            Text(problems[index])
                                .font(QI.Typo.secondary)
                                .foregroundStyle(QI.errorText)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.leading, JC.z(94))
                }
                if task.verification?.state == .failed {
                    HStack(spacing: 8) {
                        Button("Ask an agent to fix…", systemImage: "wrench.and.screwdriver") {
                            showDetail = false
                            let findings = (task.verification?.problems ?? []).joined(separator: "\n")
                            let prompt = [
                                "Fix the verification failures on board task #\(task.number): \(task.title)",
                                task.body,
                                findings.isEmpty ? "" : "Verifier findings:\n\(findings)",
                                "Confirm task ownership before editing. Verify the fix, store any PNG screenshot under .joiner/screenshots/ and include `Screenshot: .joiner/screenshots/name.png` in task_complete."
                            ].filter { !$0.isEmpty }.joined(separator: "\n\n")
                            model.openLauncher(project: task.projectID, prompt: prompt, task: assignee == nil ? task : nil)
                        }
                    }
                    .padding(.leading, JC.z(94))
                }
            }
            if let s = assignee {
                if let message = s.lastMessage, s.taskID == task.id, !message.isEmpty, message != task.note {
                    detailRow("Latest", message)
                }
                ForEach(model.store.claims(in: s.projectID).filter { $0.sessionID == s.id && $0.expiresAt > .now }) { c in
                    detailRow("Claim", c.pattern)
                }
                if let d = model.bootedDevices.first(where: { $0.holderSessionID == s.id }) {
                    detailRow("Device", d.name) {
                        Button("View") {
                            showDetail = false
                            model.deviceTabs[s.projectID] = .live
                            model.expandedDevices = true
                            model.panels[s.projectID] = .devices
                        }
                    }
                }
                if let ch = s.changes, ch.filesChanged > 0 {
                    detailRow("Changes", "+\(ch.insertions) \u{2212}\(ch.deletions) in \(ch.filesChanged) files")
                }
                if let pr = s.pr {
                    let checks = pr.checksTotal == 0 ? "" : !pr.failing.isEmpty ? " · \(pr.failing.count) failing"
                        : pr.checksPassed == pr.checksTotal ? " · checks pass" : " · \(pr.checksPassed) of \(pr.checksTotal) checks"
                    detailRow("Pull request", "PR \(pr.number)" + checks)
                }
            }
        }
        .font(QI.Typo.row)
        .padding(JC.z(14))
        .frame(width: JC.z(420), alignment: .leading)
    }

    private func detailRow<Trailing: View>(_ label: String, _ value: String,
                                           @ViewBuilder trailing: () -> Trailing = { EmptyView() }) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JC.z(10)) {
            Text(label).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).frame(width: JC.z(84), alignment: .leading)
            Text(value).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            trailing()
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

/// Only local worker captures inside the checkout are eligible for automatic preview.
/// Resolve symlinks before reading agent-provided file names.
enum BoardEvidence {
    static func captures(root: String, note: String) -> [String] {
        let base = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath()
        let folder = base.appending(path: ".joiner/screenshots").path
        let prefix = "Screenshot: .joiner/screenshots/"
        var paths: [String] = []
        for line in note.split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let name = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            guard name.lowercased().hasSuffix(".png"), !name.contains("/"), name.utf8.count <= 255 else { continue }
            let file = URL(fileURLWithPath: folder).appending(path: name).resolvingSymlinksInPath()
            guard file.deletingLastPathComponent().path == folder, !paths.contains(file.path),
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 32 * 1024 * 1024 else { continue }
            paths.append(file.path)
            if paths.count == 2 { break }
        }
        return paths
    }
}

private struct TaskEvidence: View {
    let root: String
    let note: String
    let number: Int
    let revision: Date
    @State private var paths: [String] = []
    @State private var inspecting = false

    var body: some View {
        VStack(alignment: .leading) {
            if !paths.isEmpty {
                Button { inspecting = true } label: {
                    HStack {
                        ForEach(paths, id: \.self) { path in
                            StudioImage(path: path, pixels: 480).frame(maxWidth: .infinity).frame(height: 144).id(revision)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(paths.count == 2 ? "Compare task screenshots" : "Inspect task screenshot")
                .sheet(isPresented: $inspecting) {
                    CaptureReview(shots: paths.map { path in
                        StoreShot(id: path, locale: "Worker capture", device: "Task #\(number)",
                                  name: (path as NSString).lastPathComponent, path: path, caption: nil)
                    }).id(revision)
                }
            }
        }
        .task(id: "\(root)|\(note)|\(revision.timeIntervalSinceReferenceDate)") {
            paths = []
            let result = await Task.detached(priority: .utility) { [root, note] in
                BoardEvidence.captures(root: root, note: note)
            }.value
            if !Task.isCancelled { paths = result }
        }
    }
}
