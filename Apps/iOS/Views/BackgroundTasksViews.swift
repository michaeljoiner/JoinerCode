import SwiftUI
import JoinerProtocol
import JoinerCore

// A chat agent's background work (`Session.backgroundTasks`): a small chip above the message box while a
// shell command or subagent runs in the background, opening a sheet that lists each one with the end of
// its output. The output is read only while the sheet is open (`Command.backgroundTaskOutput`).

enum BackgroundTasksText {
    /// Running tasks, and ended ones from the last ten minutes (the daemon drops them too; this keeps an
    /// old snapshot from showing stale ones).
    static func visible(_ tasks: [SessionBackgroundTask], now: Date) -> [SessionBackgroundTask] {
        tasks.filter { $0.isRunning || now.timeIntervalSince($0.endedAt ?? now) < 600 }
    }

    /// "1 background task", "2 background tasks" while any runs; else how they ended.
    static func label(_ tasks: [SessionBackgroundTask]) -> String {
        func n(_ count: Int) -> String { count == 1 ? "1 background task" : "\(count) background tasks" }
        let running = tasks.filter(\.isRunning).count
        if running > 0 { return n(running) }
        let failed = tasks.filter { $0.status == .failed }.count
        if failed > 0 { return n(failed) + " failed" }
        return n(tasks.count) + " finished"
    }

    /// "Running", "Done", "Failed, exit 1", "Stopped", "Ended".
    static func status(_ t: SessionBackgroundTask) -> String {
        switch t.status {
        case .running: "Running"
        case .completed: "Done"
        case .failed: t.exitCode.map { "Failed, exit \($0)" } ?? "Failed"
        case .killed: "Stopped"
        case .ended: "Ended"
        }
    }

    /// "45s", "3m 10s", "1h 4m".
    static func elapsed(_ s: TimeInterval) -> String {
        let n = max(0, Int(s))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return "\(n / 60)m \(n % 60)s" }
        return "\(n / 3600)h \(n % 3600 / 60)m"
    }

    /// Running ones first (oldest first), then the ended ones, newest first.
    static func ordered(_ tasks: [SessionBackgroundTask]) -> [SessionBackgroundTask] {
        tasks.filter(\.isRunning).sorted { $0.startedAt < $1.startedAt }
            + tasks.filter { !$0.isRunning }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }
    }

    /// What the output box says for a task before or instead of text.
    static func outputText(_ t: SessionBackgroundTask, output: BackgroundTaskOutput?, error: String?) -> String {
        if let error { return error }
        guard let output else { return t.hasOutput == true ? "Reading the output…" : "No output to show." }
        guard output.available else { return "No output to show." }
        if output.text.isEmpty { return t.isRunning ? "No output yet." : "It wrote no output." }
        return (output.truncated ? "…\n" : "") + output.text
    }
}

struct BackgroundTasksChip: View {
    let session: Session
    @State private var open = false

    var body: some View {
        let tasks = BackgroundTasksText.visible(session.backgroundTasks ?? [], now: Date())
        if !tasks.isEmpty {
            let running = tasks.filter(\.isRunning).count
            let failed = running == 0 && tasks.contains { $0.status == .failed }
            let label = BackgroundTasksText.label(tasks)
            Button { open = true } label: {
                HStack(spacing: 6) {
                    if running > 0 {
                        SpinningRing(color: JC.accent, size: 12)
                    } else {
                        Image(systemName: failed ? "xmark.circle" : "checkmark.circle").font(.caption)
                            .foregroundStyle(failed ? JC.red : JC.text2)
                    }
                    Text(label).font(.footnote).foregroundStyle(failed ? JC.red : JC.text2)
                    Image(systemName: "chevron.up").font(.caption2.weight(.semibold)).foregroundStyle(JC.text2.opacity(0.7))
                }
                .padding(.horizontal, 12).frame(height: 30)
                .background(Capsule().fill(JC.surface))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .accessibilityLabel(label)
            .accessibilityHint("Shows what the agent started in the background")
            .sheet(isPresented: $open) { BackgroundTasksSheet(session: session) }
        }
    }
}

/// Each task on one line, and the end of the chosen one's output below.
struct BackgroundTasksSheet: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    let session: Session
    @State private var selected: String?
    @State private var output: BackgroundTaskOutput?
    @State private var outputError: String?

    /// The live session's tasks, so the list keeps up while the sheet is open.
    private var live: Session { computer?.store.sessions.first { $0.id == session.id } ?? session }
    private var tasks: [SessionBackgroundTask] {
        BackgroundTasksText.ordered(BackgroundTasksText.visible(live.backgroundTasks ?? [], now: Date()))
    }
    private var chosen: SessionBackgroundTask? { tasks.first { $0.id == selected } ?? tasks.first }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(spacing: 0) {
                        ForEach(tasks) { t in
                            Button { selected = t.id; output = nil; outputError = nil } label: { row(t, selected: chosen?.id == t.id) }
                                .buttonStyle(.plain)
                        }
                    }
                    if let t = chosen { detail(t) }
                    if tasks.isEmpty { Text("Nothing is running in the background.").font(.subheadline).foregroundStyle(JC.text2) }
                }
                .padding(20)
            }
            .navigationTitle("Background tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            // Read while a task is chosen; refreshes only while that task runs.
            .task(id: chosen.map { "\($0.id)|\($0.status.rawValue)|\($0.hasOutput == true)" }) {
                guard let t = chosen else { return }
                await follow(t)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ t: SessionBackgroundTask, selected: Bool) -> some View {
        HStack(spacing: 10) {
            mark(t).frame(width: 16)
            Text(t.title).font(.subheadline).foregroundStyle(JC.text).lineLimit(1)
            Spacer(minLength: 6)
            Text(BackgroundTasksText.status(t)).font(.footnote).foregroundStyle(t.status == .failed ? JC.red : JC.text2)
            elapsed(t).font(.footnote).monospacedDigit().foregroundStyle(JC.text2)
        }
        .padding(.horizontal, 12).frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? JC.surface : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func mark(_ t: SessionBackgroundTask) -> some View {
        switch t.status {
        case .running: SpinningRing(color: JC.accent, size: 12)
        case .completed: Image(systemName: "checkmark").font(.caption).foregroundStyle(JC.green)
        case .failed: Image(systemName: "xmark").font(.caption).foregroundStyle(JC.red)
        case .killed: Image(systemName: "stop").font(.caption).foregroundStyle(JC.text2)
        case .ended: Image(systemName: "minus").font(.caption).foregroundStyle(JC.text2)
        }
    }

    @ViewBuilder private func elapsed(_ t: SessionBackgroundTask) -> some View {
        if t.isRunning {
            RunningElapsed(since: t.startedAt)
        } else {
            Text(BackgroundTasksText.elapsed((t.endedAt ?? t.startedAt).timeIntervalSince(t.startedAt)))
        }
    }

    private func detail(_ t: SessionBackgroundTask) -> some View {
        let text = BackgroundTasksText.outputText(t, output: output, error: outputError)
        let hasText = output?.text.isEmpty == false
        return VStack(alignment: .leading, spacing: 8) {
            if let command = t.command, command != t.title {
                Text(command).font(.system(.caption, design: .monospaced)).foregroundStyle(JC.text2)
                    .lineLimit(3).truncationMode(.middle).textSelection(.enabled)
            }
            if let summary = t.summary, !t.isRunning {
                Text(summary).font(.footnote).foregroundStyle(t.status == .failed ? JC.red : JC.text2).lineLimit(4)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(hasText ? JC.text : JC.text2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(height: 260)
                .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onChange(of: output?.text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    /// Reads the output now, then every two seconds while the task runs. Cancelled when the sheet closes.
    private func follow(_ t: SessionBackgroundTask) async {
        guard let store = computer?.store, t.hasOutput == true,
              store.supports(DaemonFeature.backgroundTasks, evidence: true) else { return }
        while !Task.isCancelled {
            do {
                let out = try await store.request(.backgroundTaskOutput(sessionID: session.id, taskID: t.id, maxBytes: nil),
                                                  as: BackgroundTaskOutput.self)
                if Task.isCancelled { return }
                if out != output { output = out }
                outputError = nil
            } catch {
                if Task.isCancelled { return }
                outputError = "Couldn't read the output."
            }
            // The task as it is now: stop once it has ended (this read was the last).
            guard live.backgroundTasks?.first(where: { $0.id == t.id })?.isRunning == true else { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
