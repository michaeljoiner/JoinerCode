import SwiftUI
import JoinerProtocol
import JoinerCore

/// The build queue: the heavy jobs running now (who, what, how long, memory set aside), the line in
/// order with each one's expected start and why it waits, the booted devices (they share the same
/// memory), and the jobs that ended recently. The daemon pushes the queue when it changes; elapsed times
/// count in `ElapsedClock`, so nothing here redraws on a timer and nothing runs while it is closed.
struct BuildQueueView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let data = BuildQueueData.build(system: model.store.system, policy: model.store.policy, remote: model.store.remoteJobs,
                                        who: { id in model.store.session(id).map { model.displayTitle($0) } },
                                        project: { id in model.store.session(id).flatMap { model.store.project($0.projectID)?.name } },
                                        projectName: { model.store.project($0)?.name })
        HStack(spacing: 0) {
            BuildQueueBody(data: data, showsRemote: true,
                           act: { [model] id, action in model.send(.heavyJobAction(id: id, action: action)) }).equatable()
            BuildsLogColumn()
        }
    }
}

/// What the page shows, as plain values: equal snapshots draw nothing.
struct BuildQueueData: Equatable {
    struct Job: Equatable, Identifiable {
        var id: String
        var agent: String
        var project: String?
        var label: String
        var kind: String
        var weight: HeavyJobWeight?
        var startedAt: Date
        var typicalSeconds: Double?
        var reservedBytes: UInt64?
        var rodeAlong: Bool
        var estimatedStartAt: Date?
        var unknownAhead: Int
        var reason: String?
        var stuckMinutes: Int? = nil
    }
    struct Device: Equatable, Identifiable {
        var id: String
        var name: String
        var mode: String?
        var holder: String
        var memoryBytes: UInt64?
    }
    struct Finished: Equatable, Identifiable {
        var id: String
        var agent: String
        var label: String
        var seconds: TimeInterval
        var waited: TimeInterval?
        var endedAt: Date
    }

    var loaded = false
    var policyLine = ""
    /// "11.2 of 24 GB used, pressure normal" (to a tenth of a GB, so small moves don't redraw).
    var memoryLine = ""
    var running: [Job] = []
    var waiting: [Job] = []
    /// Jobs on the build computers, in the same two lists as this Mac's: a page that says "nothing
    /// running" while another computer builds is wrong.
    var remoteRunning: [RemoteJobRow] = []
    var remoteWaiting: [RemoteJobRow] = []
    var devices: [Device] = []
    var maxDevices = 0
    var recent: [Finished] = []

    static func build(system: SystemSnapshot?, policy: AdmissionPolicy, remote: [RemoteJob] = [],
                      who: (SessionID) -> String?, project: (SessionID) -> String?,
                      projectName: (ProjectID) -> String? = { _ in nil }) -> BuildQueueData {
        var d = BuildQueueData()
        d.policyLine = switch policy.heavyJobMode {
        case .strict: "One heavy job at a time (strict)"
        case .shared: "Up to \(policy.heavyJobLimit) heavy jobs at once while memory allows; exclusive jobs run alone"
        case nil: "Up to \(policy.heavyJobLimit) heavy \(policy.heavyJobLimit == 1 ? "job" : "jobs") at once"
        }
        let live = RemoteJobLists.build(jobs: remote, project: projectName, agent: who).live
        d.remoteRunning = live.filter { $0.job.phase != .queued }
        d.remoteWaiting = live.filter { $0.job.phase == .queued }
        guard let s = system else { return d }
        d.loaded = true
        let gb = { (b: UInt64) in String(format: "%.1f", Double(b) / 1_073_741_824) }
        let pressure = switch s.memoryPressure { case .normal: "pressure normal"; case .warning: "memory tight"; case .critical: "memory critical" }
        d.memoryLine = "This Mac: \(gb(s.memoryUsedBytes)) of \(Int((Double(s.memoryTotalBytes) / 1_073_741_824).rounded())) GB used, \(pressure)"
        func job(_ j: HeavyJob) -> Job {
            Job(id: j.id, agent: j.sessionID.flatMap(who) ?? (j.sessionID == nil ? "Outside JoinerCode" : "Agent"),
                project: j.sessionID.flatMap(project), label: j.command, kind: j.kind.rawValue, weight: j.weight,
                startedAt: j.startedAt, typicalSeconds: j.typicalSeconds ?? j.expectedMinutes.map { Double($0) * 60 },
                reservedBytes: j.reservedBytes, rodeAlong: j.rodeAlong == true, estimatedStartAt: j.estimatedStartAt,
                unknownAhead: j.estimateUnknownJobs ?? 0, reason: j.waitReason, stuckMinutes: j.stuckMinutes)
        }
        d.running = s.heavyJobs.filter { $0.phase == .running }.map(job)
        d.waiting = s.heavyJobs.filter { $0.phase == .queued }.map(job)
        d.devices = s.devices.map { l in
            Device(id: l.id, name: l.name, mode: l.simMode ?? (l.platform == .android ? "emulator" : nil),
                   holder: l.holderSessionID.flatMap(who) ?? "nobody", memoryBytes: l.memoryBytes)
        }
        d.maxDevices = s.maxDevices
        d.recent = (s.recentHeavyJobs ?? []).map { f in
            Finished(id: f.id, agent: f.sessionID.flatMap(who) ?? "Agent", label: f.command, seconds: f.seconds,
                     waited: f.waitedSeconds, endedAt: f.endedAt)
        }
        return d
    }
}

struct BuildQueueBody: View, Equatable {
    let data: BuildQueueData
    /// Adds the build computers, remote jobs and routing sections (they read the app model themselves).
    var showsRemote = false
    /// The owner's stop, remove or reorder for a job id.
    var act: @MainActor (String, HeavyJobAction) -> Void = { _, _ in }

    nonisolated static func == (a: Self, b: Self) -> Bool { a.data == b.data }

    private static let gutter: CGFloat = 28

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                header
                if !data.loaded {
                    Text("Waiting for the daemon").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                } else {
                    section("Running", count: data.running.count + data.remoteRunning.count) {
                        if data.running.isEmpty, data.remoteRunning.isEmpty { empty("Nothing running.") }
                        ForEach(data.running) { j in RunningRow(job: j, stop: { act(j.id, .stop) }) }
                        ForEach(data.remoteRunning) { RemoteQueueRow(row: $0) }
                    }
                    section("Waiting", count: data.waiting.count + data.remoteWaiting.count) {
                        if data.waiting.isEmpty, data.remoteWaiting.isEmpty { empty("Nobody is waiting.") }
                        ForEach(Array(data.waiting.enumerated()), id: \.element.id) { i, j in
                            WaitingRow(place: i + 1, count: data.waiting.count, job: j, act: { act(j.id, $0) })
                        }
                        ForEach(data.remoteWaiting) { RemoteQueueRow(row: $0) }
                    }
                    if !data.devices.isEmpty {
                        section("Devices", count: nil, trailing: "\(data.devices.count) of \(data.maxDevices)") {
                            ForEach(data.devices) { DeviceRow(device: $0) }
                        }
                    }
                    if !data.recent.isEmpty {
                        section("Recently finished", count: nil) {
                            ForEach(data.recent) { FinishedRow(job: $0) }
                        }
                    }
                    if showsRemote { BuildsSections() }
                }
            }
            .frame(maxWidth: JC.Width.reading, alignment: .leading)
            .padding(EdgeInsets(top: 26, leading: Self.gutter, bottom: 28, trailing: Self.gutter))
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Build queue").pageTitle()
            Text(data.policyLine).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong)
            if !data.memoryLine.isEmpty {
                Text(data.memoryLine + ". Change the limit in Settings, Advanced.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            }
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary).padding(.horizontal, JC.Space.m).padding(.vertical, JC.Space.xs)
    }

    private func section(_ title: String, count: Int?, trailing: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            HStack(spacing: 6) {
                SectionLabel(title)
                if let count { Text("\(count)").font(JC.ui(JC.Size.caption, weight: .semibold)).monospacedDigit().foregroundStyle(JC.secondary) }
                Spacer()
                if let trailing { Text(trailing).font(JC.ui(JC.Size.label)).monospacedDigit().foregroundStyle(JC.secondary) }
            }
            .padding(.horizontal, JC.Space.m)
            VStack(alignment: .leading, spacing: 2) { content() }
                .padding(.vertical, JC.Space.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .jcCard()
        }
    }
}

// MARK: Rows

/// "light", "standard", "runs alone" chip.
private struct WeightChip: View {
    let weight: HeavyJobWeight?
    var body: some View {
        if let weight {
            Text(weight == .exclusive ? "runs alone" : weight.rawValue)
                .font(JC.ui(JC.Size.footnote, weight: .medium))
                .foregroundStyle(weight == .exclusive ? JC.amberText : JC.secondaryStrong)
                .padding(.horizontal, 6).frame(height: 16)
                .background(Capsule().fill(weight == .exclusive ? JC.amber.opacity(0.14) : JC.Fill.selected))
        }
    }
}

private func gbText(_ b: UInt64) -> String {
    let g = Double(b) / 1_073_741_824
    return g >= 10 || g == g.rounded() ? "\(Int(g.rounded())) GB" : String(format: "%.1f GB", g)
}

private func minutes(_ s: TimeInterval) -> String {
    s < 60 ? "\(max(1, Int(s.rounded()))) s" : s < 3600 ? "\(Int((s / 60).rounded())) min" : String(format: "%.1f h", s / 3600)
}

private func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

private struct JobTitle: View {
    let job: BuildQueueData.Job
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(job.agent).font(JC.ui(JC.Size.body, weight: .medium)).lineLimit(1)
                if let p = job.project { Text(p).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1) }
                WeightChip(weight: job.weight)
                if job.rodeAlong {
                    Text("short, alongside").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
                }
            }
            Text(job.label).font(JC.mono(JC.Size.label)).foregroundStyle(JC.secondaryStrong).lineLimit(1).truncationMode(.middle)
                .help(job.label)
        }
    }
}

private struct RunningRow: View {
    let job: BuildQueueData.Job
    let stop: @MainActor () -> Void
    @State private var confirm = false

    var body: some View {
        HStack(alignment: .top, spacing: JC.Space.m) {
            JCSpinner(size: 11, color: JC.blue).padding(.top, 3)
            JobTitle(job: job)
            Spacer(minLength: JC.Space.m)
            VStack(alignment: .trailing, spacing: 2) {
                ElapsedClock(since: job.startedAt, size: JC.Size.small, color: JC.secondaryStrong).fixedSize()
                Text(detail).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                if let m = job.stuckMinutes {
                    Text("Looks stuck: no CPU for \(m) min").font(JC.ui(JC.Size.label)).foregroundStyle(JC.red).lineLimit(1)
                }
            }
            QueueIconButton(symbol: "stop.fill", help: "Stop this job", tint: JC.red) { confirm = true }
                .padding(.top, 1)
        }
        .padding(.horizontal, JC.Space.m).padding(.vertical, JC.Space.s)
        .contentShape(Rectangle())
        .contextMenu { Button("Stop…", role: .destructive) { confirm = true } }
        .confirmationDialog("Stop this job?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Stop", role: .destructive, action: stop)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ends \(job.label.prefix(80)) and everything it started, and frees its slot. \(job.agent) is told not to run it again on its own.")
        }
    }

    /// "usually 6 min, ends about 2:41 PM · 4 GB": a clock time rather than a countdown, so it never ticks.
    private var detail: String {
        var parts: [String] = []
        if let t = job.typicalSeconds {
            parts.append("usually \(minutes(t)), ends about \(clock(job.startedAt.addingTimeInterval(t)))")
        } else {
            parts.append(job.kind)
        }
        if let r = job.reservedBytes { parts.append(gbText(r)) }
        return parts.joined(separator: " · ")
    }
}

/// A job running on, or waiting for, a build computer. A click opens its log beside the page.
private struct RemoteQueueRow: View {
    @Environment(AppModel.self) private var model
    let row: RemoteJobRow
    @State private var confirm = false

    var body: some View {
        let job = row.job
        let waiting = job.phase == .queued
        let cancelling = model.builds.cancelling.contains(job.id)
        HStack(alignment: .top, spacing: JC.Space.m) {
            Button { Task { await model.builds.openLog(job.id) } } label: {
                HStack(alignment: .top, spacing: JC.Space.m) {
                    if waiting {
                        Image(systemName: "hourglass").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                            .frame(width: 11).padding(.top, 3)
                    } else {
                        JCSpinner(size: 11, color: JC.blue).padding(.top, 3)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.agent ?? "Agent").font(JC.ui(JC.Size.body, weight: .medium)).lineLimit(1)
                            if let p = row.project { Text(p).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1) }
                            if !job.host.isEmpty { BuildsChip(text: waiting ? "for \(job.host)" : "on \(job.host)", tint: JC.blueText) }
                        }
                        Text(job.label).font(JC.mono(JC.Size.label)).foregroundStyle(JC.secondaryStrong).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: JC.Space.m)
                    VStack(alignment: .trailing, spacing: 2) {
                        ElapsedClock(since: waiting ? job.queuedAt : job.startedAt ?? job.queuedAt, size: JC.Size.small, color: JC.secondaryStrong).fixedSize()
                        Text(cancelling ? "Cancelling" : waiting ? "waiting" : BuildsFormat.phase(job.phase))
                            .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(job.command)
            .accessibilityHint("Opens the log")
            QueueIconButton(symbol: waiting ? "xmark" : "stop.fill", help: waiting ? "Cancel this job" : "Stop this job",
                            tint: waiting ? JC.secondaryStrong : JC.red) { confirm = true }
                .disabled(cancelling)
                .padding(.top, 1)
        }
        .padding(.horizontal, JC.Space.m).padding(.vertical, JC.Space.s)
        .contextMenu {
            Button("Open log") { Task { await model.builds.openLog(job.id) } }
            Button("Copy command") { copyToPasteboard(job.command) }
            Button(waiting ? "Cancel…" : "Stop…", role: .destructive) { confirm = true }.disabled(cancelling)
        }
        .confirmationDialog(waiting ? "Cancel this job?" : "Stop this job?", isPresented: $confirm, titleVisibility: .visible) {
            Button(waiting ? "Cancel job" : "Stop", role: .destructive) { Task { await model.builds.cancel(job.id) } }
            Button(waiting ? "Keep waiting" : "Keep running", role: .cancel) {}
        } message: {
            Text("\(job.label.prefix(80)) on \(job.host.isEmpty ? "a build computer" : job.host). The agent that started it sees it as cancelled.")
        }
    }
}

private struct WaitingRow: View {
    let place: Int
    let count: Int
    let job: BuildQueueData.Job
    let act: @MainActor (HeavyJobAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: JC.Space.m) {
            Text("\(place)").font(JC.ui(JC.Size.small, weight: .semibold)).monospacedDigit().foregroundStyle(JC.secondary)
                .frame(width: 14, alignment: .trailing).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                JobTitle(job: job)
                if let r = job.reason { Text(r).font(JC.ui(JC.Size.label)).foregroundStyle(JC.amberText.opacity(0.9)).lineLimit(2) }
            }
            Spacer(minLength: JC.Space.m)
            VStack(alignment: .trailing, spacing: 2) {
                Text(start).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).lineLimit(1)
                HStack(spacing: 4) {
                    Text("waiting").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    ElapsedClock(since: job.startedAt, size: JC.Size.label, color: JC.secondary).fixedSize()
                }
                if let r = job.reservedBytes { Text("needs \(gbText(r))").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary) }
            }
            HStack(spacing: 0) {
                QueueIconButton(symbol: "arrow.up.to.line", help: "Run next: nothing else goes ahead of it") { act(.moveTop) }
                    .disabled(place == 1)
                QueueIconButton(symbol: "chevron.up", help: "Move up one place") { act(.moveUp) }.disabled(place == 1)
                QueueIconButton(symbol: "chevron.down", help: "Move down one place") { act(.moveDown) }.disabled(place == count)
                QueueIconButton(symbol: "xmark", help: "Remove from the line (the agent is told)") { act(.remove) }
            }
            .padding(.top, 1)
        }
        .padding(.horizontal, JC.Space.m).padding(.vertical, JC.Space.s)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Run next") { act(.moveTop) }.disabled(place == 1)
            Button("Move up") { act(.moveUp) }.disabled(place == 1)
            Button("Move down") { act(.moveDown) }.disabled(place == count)
            Button("Move to End") { act(.moveBottom) }.disabled(place == count)
            Divider()
            Button("Remove from Line", role: .destructive) { act(.remove) }
        }
    }

    private var start: String {
        guard let at = job.estimatedStartAt else { return "start unknown" }
        let prefix = job.unknownAhead > 0 ? "not before" : "starts about"
        return "\(prefix) \(clock(at))"
    }
}

/// A small borderless icon button for a queue row.
private struct QueueIconButton: View {
    let symbol: String
    let help: String
    var tint: Color = JC.secondaryStrong
    let action: @MainActor () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(JC.ui(JC.Size.caption, weight: .semibold))
                .foregroundStyle(enabled ? tint : JC.secondary.opacity(0.4))
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hover && enabled ? JC.Fill.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct DeviceRow: View {
    let device: BuildQueueData.Device
    var body: some View {
        HStack(spacing: JC.Space.s) {
            Image(systemName: device.mode == "emulator" ? "candybarphone" : "iphone").font(JC.ui(JC.Size.small))
                .foregroundStyle(JC.secondary).frame(width: 16)
            Text(device.name).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
            if let m = device.mode {
                Text(m).font(JC.ui(JC.Size.footnote, weight: .medium))
                    .foregroundStyle(m == "stock" ? JC.amberText : JC.secondaryStrong)
                    .padding(.horizontal, 6).frame(height: 16)
                    .background(Capsule().fill(m == "stock" ? JC.amber.opacity(0.14) : JC.Fill.selected))
            }
            Spacer(minLength: JC.Space.s)
            Text(device.holder).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
            Text(device.memoryBytes.map(gbText) ?? "not measured").font(JC.ui(JC.Size.label)).monospacedDigit()
                .foregroundStyle(JC.secondary).frame(minWidth: 70, alignment: .trailing)
        }
        .padding(.horizontal, JC.Space.m).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

private struct FinishedRow: View {
    let job: BuildQueueData.Finished
    var body: some View {
        HStack(spacing: JC.Space.s) {
            Image(systemName: "checkmark").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).frame(width: 16)
            Text(job.agent).font(JC.ui(JC.Size.bodySmall, weight: .medium)).lineLimit(1)
            Text(job.label).font(JC.mono(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: JC.Space.s)
            Text(line).font(JC.ui(JC.Size.label)).monospacedDigit().foregroundStyle(JC.secondary).lineLimit(1)
        }
        .padding(.horizontal, JC.Space.m).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var line: String {
        "ran \(minutes(job.seconds))" + (job.waited.map { $0 >= 5 ? ", waited \(minutes($0))" : "" } ?? "") + " · \(clock(job.endedAt))"
    }
}

