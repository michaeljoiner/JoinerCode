import SwiftUI
import JoinerProtocol
import JoinerCore

// A chat agent's background work (`Session.backgroundTasks`): a small chip above the message box while
// a shell command or subagent runs in the background, and a popover listing each one with the end of
// its output. The output is read only while the popover is open.

struct BackgroundTasksChip: View {
    @Environment(AppModel.self) private var model
    let session: Session
    @State private var open = false

    var body: some View {
        let tasks = Self.visible(session.backgroundTasks ?? [], now: Date())
        if !tasks.isEmpty {
            let running = tasks.filter(\.isRunning).count
            let failed = running == 0 && tasks.contains { $0.status == .failed }
            Button { open.toggle() } label: {
                HStack(spacing: JC.z(6)) {
                    if running > 0 {
                        ProgressView().controlSize(.mini).frame(width: JC.z(12), height: JC.z(12))
                    } else {
                        Image(systemName: failed ? "xmark.circle" : "checkmark.circle")
                            .font(JC.ui(JC.Size.caption))
                            .foregroundStyle(failed ? QI.error : QI.textMuted)
                    }
                    Text(Self.label(tasks)).font(QI.Typo.chip).foregroundStyle(failed ? QI.errorText : QI.textMuted)
                }
                .padding(.horizontal, JC.z(8)).frame(height: JC.z(22))
                .background(Capsule().fill(open ? QI.hover : QI.control))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $open, arrowEdge: .top) {
                BackgroundTasksPanel(session: session, tasks: tasks)
            }
            .help("Work the agent started in the background. Click to see it.")
            .accessibilityLabel(Self.label(tasks))
        }
    }

    /// Running tasks, and ended ones from the last ten minutes (the daemon drops them too; this keeps an
    /// old snapshot from showing stale ones).
    nonisolated static func visible(_ tasks: [SessionBackgroundTask], now: Date) -> [SessionBackgroundTask] {
        tasks.filter { $0.isRunning || now.timeIntervalSince($0.endedAt ?? now) < 600 }
    }

    /// "1 background task", "2 background tasks" while any runs; else how they ended.
    nonisolated static func label(_ tasks: [SessionBackgroundTask]) -> String {
        func n(_ count: Int) -> String { count == 1 ? "1 background task" : "\(count) background tasks" }
        let running = tasks.filter(\.isRunning).count
        if running > 0 { return n(running) }
        let failed = tasks.filter { $0.status == .failed }.count
        if failed > 0 { return n(failed) + " failed" }
        return n(tasks.count) + " finished"
    }

    /// "Running", "Done", "Failed, exit 1", "Stopped", "Ended".
    nonisolated static func statusText(_ t: SessionBackgroundTask) -> String {
        switch t.status {
        case .running: "Running"
        case .completed: "Done"
        case .failed: t.exitCode.map { "Failed, exit \($0)" } ?? "Failed"
        case .killed: "Stopped"
        case .ended: "Ended"
        }
    }

    /// "45s", "3m 10s", "1h 4m".
    nonisolated static func elapsed(_ s: TimeInterval) -> String {
        let n = max(0, Int(s))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return "\(n / 60)m \(n % 60)s" }
        return "\(n / 3600)h \(n % 3600 / 60)m"
    }
}

/// The popover: each task on one line, and the end of the chosen one's output below.
struct BackgroundTasksPanel: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let tasks: [SessionBackgroundTask]
    @State private var selected: String?
    @State private var output: BackgroundTaskOutput?
    @State private var outputError: String?

    private var ordered: [SessionBackgroundTask] {
        tasks.filter(\.isRunning).sorted { $0.startedAt < $1.startedAt }
            + tasks.filter { !$0.isRunning }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
    }

    private var chosen: SessionBackgroundTask? {
        let list = ordered
        return list.first { $0.id == selected } ?? list.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(QI.Metric.space2)) {
            Text("Background tasks").font(QI.Typo.section).textCase(.uppercase).tracking(QI.Typo.sectionTracking)
                .foregroundStyle(QI.textMuted).padding(.horizontal, JC.z(8))
            VStack(alignment: .leading, spacing: 2) {
                ForEach(ordered) { t in
                    BackgroundTaskRow(task: t, selected: chosen?.id == t.id) { selected = t.id; output = nil; outputError = nil }
                }
            }
            if let t = chosen { detail(t) }
        }
        .padding(JC.z(10))
        .frame(width: JC.z(460))
        // Read while the popover is open and a task is chosen; refreshes only while that task runs.
        .task(id: chosen.map { "\($0.id)|\($0.status.rawValue)|\($0.hasOutput == true)" }) {
            guard let t = chosen else { return }
            await follow(t)
        }
    }

    @ViewBuilder
    private func detail(_ t: SessionBackgroundTask) -> some View {
        VStack(alignment: .leading, spacing: JC.z(6)) {
            if let command = t.command, command != t.title {
                Text(command).font(QI.Typo.code).foregroundStyle(QI.textMuted).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if let summary = t.summary, !t.isRunning {
                Text(summary).font(QI.Typo.secondary).foregroundStyle(t.status == .failed ? QI.errorText : QI.textMuted).lineLimit(3)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(outputText(t))
                        .font(QI.Typo.code).foregroundStyle(output?.text.isEmpty == false ? QI.text : QI.textMuted)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(JC.z(8))
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(height: JC.z(220))
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(QI.inset))
                .onChange(of: output?.text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    private func outputText(_ t: SessionBackgroundTask) -> String {
        if let outputError { return outputError }
        guard let output else { return t.hasOutput == true ? "Reading output" : "No output to show." }
        guard output.available else { return "No output to show." }
        if output.text.isEmpty { return t.isRunning ? "No output yet." : "It wrote no output." }
        return (output.truncated ? "...\n" : "") + output.text
    }

    /// Reads the output now, then every two seconds while the task runs. Cancelled when the popover closes.
    private func follow(_ t: SessionBackgroundTask) async {
        guard model.has(DaemonFeature.backgroundTasks), t.hasOutput == true else { return }
        while !Task.isCancelled {
            do {
                let out = try await model.store.request(.backgroundTaskOutput(sessionID: session.id, taskID: t.id, maxBytes: nil),
                                                        as: BackgroundTaskOutput.self)
                if Task.isCancelled { return }
                if out != output { output = out }
                outputError = nil
            } catch {
                if Task.isCancelled { return }
                outputError = "Couldn't read the output."
            }
            guard t.isRunning else { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

private struct BackgroundTaskRow: View {
    let task: SessionBackgroundTask
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: JC.z(8)) {
                mark.frame(width: JC.z(14))
                Text(task.title).font(QI.Typo.row).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: JC.z(6))
                Text(BackgroundTasksChip.statusText(task)).font(QI.Typo.secondary)
                    .foregroundStyle(task.status == .failed ? QI.errorText : QI.textMuted)
                elapsed.font(QI.Typo.secondary).monospacedDigit().foregroundStyle(QI.textMuted)
            }
            .padding(.horizontal, JC.z(8)).frame(height: JC.z(QI.Metric.rowHeight))
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
                .fill(selected ? QI.selection : (hover ? QI.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(task.command ?? task.title)
    }

    @ViewBuilder private var mark: some View {
        switch task.status {
        case .running: ProgressView().controlSize(.mini)
        case .completed: Image(systemName: "checkmark").font(JC.ui(JC.Size.caption)).foregroundStyle(QI.textMuted)
        case .failed: Image(systemName: "xmark").font(JC.ui(JC.Size.caption)).foregroundStyle(QI.error)
        case .killed: Image(systemName: "stop").font(JC.ui(JC.Size.caption)).foregroundStyle(QI.textMuted)
        case .ended: Image(systemName: "minus").font(JC.ui(JC.Size.caption)).foregroundStyle(QI.textMuted)
        }
    }

    @ViewBuilder private var elapsed: some View {
        if task.isRunning {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(BackgroundTasksChip.elapsed(ctx.date.timeIntervalSince(task.startedAt)))
            }
        } else {
            Text(BackgroundTasksChip.elapsed((task.endedAt ?? task.startedAt).timeIntervalSince(task.startedAt)))
        }
    }
}
