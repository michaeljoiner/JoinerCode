import SwiftUI
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// The computer tab's "Build computers": the computers this one sends builds and tests to, what each
/// is running, and the recent jobs. Watching only: hosts are added and edited on the computer itself
/// (the phone is refused those commands).
struct BuildComputersSection: View {
    var computer: Computer

    var body: some View {
        let hosts = computer.buildHosts
        let jobs = computer.store.remoteJobs
        Section {
            if hosts.isEmpty {
                Text(computer.buildsNote ?? "No build computers. Add them in JoinerCode on \(computer.name), in Settings.")
                    .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
            }
            ForEach(hosts) { h in
                BuildHostRow(state: h, job: h.activeJobID.flatMap { id in jobs.first { $0.id == id } }, computer: computer)
                    .hairlineRow()
            }
        } header: { SectionLabel("Build computers") }
        .task(id: computer.isReachable) { await computer.refreshBuilds() }

        let recent = Array(jobs.prefix(8))
        if !recent.isEmpty {
            Section {
                ForEach(recent) { job in
                    NavigationLink {
                        RemoteJobLogView(jobID: job.id).environment(computer)
                    } label: { RemoteJobRow(job: job) }
                    .hairlineRow()
                }
            } header: { SectionLabel("Recent jobs") }
        }
    }
}

/// One build computer: glyph, name, whether it can be reached, its meters and tools, and its job.
private struct BuildHostRow: View {
    var state: BuildHostState
    var job: RemoteJob?
    var computer: Computer

    var body: some View {
        let health = state.health
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ComputerGlyph(kind: ComputerPlatform(state.host.os ?? health?.os))
                Text(state.host.name).font(.body.weight(.semibold)).foregroundStyle(JC.text).lineLimit(1)
                Spacer()
                Circle().fill(dotColor).frame(width: 8, height: 8)
                Text(statusText).font(.footnote).foregroundStyle(JC.text2)
            }
            .accessibilityElement(children: .combine)
            if let health, health.reachable {
                meters(health)
                if let tools = health.tools, !tools.isEmpty { ToolChips(tools: tools) }
            } else if let error = health?.error {
                Text(error).font(.footnote).foregroundStyle(JC.text2).lineLimit(3)
            }
            if let job, !job.phase.isFinished {
                RunningJobCard(job: job, computer: computer)
            }
        }
        .padding(.vertical, 2)
    }

    private var dotColor: Color {
        guard state.host.enabled, let health = state.health else { return JC.text2 }
        if !health.reachable { return JC.red }
        return health.healthy ? JC.green : JC.amber
    }

    private var statusText: String {
        guard state.host.enabled else { return "Off" }
        guard let health = state.health else { return "Not checked" }
        if !health.reachable { return "Unreachable" }
        if job != nil || health.busyWith != nil { return "Busy" }
        return health.healthy ? "Idle" : (health.blockers.first ?? "Idle")
    }

    private func meters(_ h: BuildHostHealth) -> some View {
        HStack(spacing: 14) {
            if let cpu = h.cpuLoadPercent { Meter(title: "CPU", fraction: Double(cpu) / 100, text: "\(cpu)%") }
            if let free = h.memoryFreePercent {
                Meter(title: "Memory", fraction: Double(100 - free) / 100, text: "\(100 - free)%", alert: free < 10)
            }
            if let disk = h.freeDiskBytes {
                let gb = Double(disk) / 1_073_741_824
                Meter(title: "Disk free", fraction: nil, text: "\(Int(gb.rounded())) GB", alert: gb < 5)
            }
        }
    }
}

/// A small labeled number with an optional bar, for a build computer's CPU, memory and disk.
private struct Meter: View {
    var title: String
    var fraction: Double?
    var text: String
    var alert = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(JC.text2)
                Text(text).foregroundStyle(alert ? JC.red : JC.text).monospacedDigit()
            }
            .font(.caption)
            if let fraction { ProgressBar(fraction: fraction).frame(width: 64) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(text)
    }
}

/// What was found on a build computer ("cargo 1.91.0", "Xcode 27.1").
private struct ToolChips: View {
    var tools: [String: String]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(tools.keys.sorted(), id: \.self) { name in
                    Text("\(Self.label(name)) \(tools[name] ?? "")")
                        .font(.caption2.weight(.medium)).foregroundStyle(JC.text2)
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(Capsule().fill(JC.surface))
                }
            }
        }
        .scrollIndicators(.hidden)
        .accessibilityLabel("Tools: " + tools.keys.sorted().map(Self.label).joined(separator: ", "))
    }

    static func label(_ key: String) -> String {
        switch key {
        case "xcode": "Xcode"
        case "msvc": "MSVC"
        case "dotnet": ".NET"
        case "node": "Node"
        case "go": "Go"
        default: key
        }
    }
}

/// The job a build computer is running: what, how far along, for how long, with Cancel and its log.
private struct RunningJobCard: View {
    var job: RemoteJob
    var computer: Computer
    @State private var cancelling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink {
                RemoteJobLogView(jobID: job.id).environment(computer)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.label).font(.subheadline.weight(.medium)).foregroundStyle(JC.text).lineLimit(1)
                    HStack(spacing: 4) {
                        Text(job.phase.word)
                        Text("·")
                        Text(timerInterval: (job.startedAt ?? job.queuedAt)...Date.distantFuture, countsDown: false)
                            .monospacedDigit()
                        if let who = job.sessionTitle { Text("· \(who)").lineLimit(1) }
                    }
                    .font(.caption).foregroundStyle(JC.text2)
                }
            }
            Button(role: .destructive) {
                cancelling = true
                Task { await computer.cancelRemoteJob(job); cancelling = false }
            } label: {
                Label(cancelling ? "Cancelling" : "Cancel", systemImage: "xmark.circle")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .disabled(cancelling || !computer.isReachable)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(JC.surface))
    }
}

/// A job in the recent list.
private struct RemoteJobRow: View {
    var job: RemoteJob

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: job.phase.symbol).foregroundStyle(job.phase.color).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.label).foregroundStyle(JC.text).lineLimit(1)
                Text("\(job.host) · \(job.phase.word) · \((job.endedAt ?? job.startedAt ?? job.queuedAt).timeText)")
                    .font(.caption).foregroundStyle(JC.text2).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Building on mini · 2:14" under an agent's header while a build it started runs on a build computer.
/// Opens the job's log.
struct RemoteJobStrip: View {
    @Environment(Computer.self) private var computer: Computer?
    var sessionID: SessionID

    var body: some View {
        if let computer, let job = RemoteJobNotices.live(for: sessionID, in: computer.store.remoteJobs) {
            let words = RemoteJobNotices.stripText(job)
            NavigationLink {
                RemoteJobLogView(jobID: job.id).environment(computer)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "hammer").font(.footnote.weight(.semibold))
                    Text(words).font(.footnote.weight(.medium)).lineLimit(1)
                    if job.phase != .queued {
                        Text("·").font(.footnote)
                        Text(timerInterval: (job.startedAt ?? job.queuedAt)...Date.distantFuture, countsDown: false)
                            .font(.footnote).monospacedDigit()
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(JC.text2)
                }
                .foregroundStyle(JC.accent)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(JC.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(words), \(job.label). Open the log")
        }
    }
}

extension RemoteJob.Phase {
    var word: String {
        switch self {
        case .queued: "Waiting"
        case .syncing: "Sending files"
        case .running: "Running"
        case .pulling: "Bringing results back"
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .timedOut: "Timed out"
        }
    }

    var symbol: String {
        switch self {
        case .queued: "clock"
        case .syncing, .pulling: "arrow.left.arrow.right"
        case .running: "hammer"
        case .succeeded: "checkmark.circle.fill"
        case .failed, .timedOut: "xmark.octagon.fill"
        case .cancelled: "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .succeeded: JC.green
        case .failed, .timedOut: JC.red
        default: JC.text2
        }
    }
}

// MARK: Log

/// A remote job's output: what is logged so far, then followed live while the screen is open. Output
/// events only say there is more; the text always comes from the log by byte offset, so nothing is
/// shown twice or skipped.
@MainActor
@Observable
final class RemoteJobLogModel {
    private(set) var text = ""
    private(set) var done = false
    private(set) var loaded = false
    private(set) var problem: String?

    @ObservationIgnored private var nextByte = 0
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var watching = false
    @ObservationIgnored private weak var store: ClientStore?
    @ObservationIgnored private var jobID = ""

    /// Kept on screen; the start of a very long log is dropped.
    static let maxCharacters = 200_000

    func start(store: ClientStore, jobID: String) {
        self.store = store
        self.jobID = jobID
        store.onRemoteJobOutput = { [weak self] id, _ in
            guard let self, id == self.jobID else { return }
            Task { await self.fetch() }
        }
        Task {
            await fetch()
            guard !done, let store = self.store, self.store?.onRemoteJobOutput != nil else { return }
            watching = (try? await store.request(.watchRemoteJob(jobID: jobID, on: true), timeout: .seconds(10))) != nil
        }
    }

    func stop() {
        guard let store else { return }
        store.onRemoteJobOutput = nil
        if watching {
            watching = false
            let id = jobID
            Task { _ = try? await store.request(.watchRemoteJob(jobID: id, on: false), timeout: .seconds(10)) }
        }
        self.store = nil
    }

    /// Reads from where the text ends until there is no more. A call while one runs asks for one
    /// more pass afterwards.
    func fetch() async {
        guard let store else { return }
        if fetching { again = true; return }
        fetching = true
        defer { fetching = false }
        repeat {
            again = false
            do {
                var pages = 0
                while pages < 50 {
                    pages += 1
                    let chunk = try await store.request(.remoteJobLog(jobID: jobID, fromByte: nextByte),
                                                        as: RemoteJobLogChunk.self, timeout: .seconds(15))
                    let moved = chunk.nextByte > nextByte
                    if moved { append(chunk.text) }
                    nextByte = max(nextByte, chunk.nextByte)
                    done = chunk.done
                    if chunk.done || !moved || chunk.text.isEmpty { break }
                }
                problem = nil
            } catch {
                problem = Computer.buildsNote(error.localizedDescription)
            }
            loaded = true
        } while again && self.store != nil
    }

    private func append(_ more: String) {
        text += more
        if text.count > Self.maxCharacters {
            var cut = text.suffix(Self.maxCharacters)
            if let nl = cut.firstIndex(of: "\n") { cut = cut[cut.index(after: nl)...] }
            text = String(cut)
        }
    }
}

struct RemoteJobLogView: View {
    @Environment(Computer.self) private var computer: Computer?
    var jobID: String
    @State private var model = RemoteJobLogModel()

    var body: some View {
        let job = computer?.store.remoteJobs.first { $0.id == jobID }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let job { header(job) }
                if let problem = model.problem {
                    Text(problem).font(.footnote).foregroundStyle(JC.text2)
                }
                if model.loaded && model.text.isEmpty && model.problem == nil {
                    Text(model.done ? "No output." : "No output yet.").font(.footnote).foregroundStyle(JC.text2)
                } else if !model.loaded {
                    ProgressView().frame(maxWidth: .infinity)
                }
                Text(model.text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(JC.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
        .defaultScrollAnchor(.bottom)
        .background(JC.bg)
        .navigationTitle(job?.label ?? "Build log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let job, !job.phase.isFinished, let computer {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel", role: .destructive) { Task { await computer.cancelRemoteJob(job) } }
                        .disabled(!computer.isReachable)
                }
            }
        }
        .onAppear { if let store = computer?.store { model.start(store: store, jobID: jobID) } }
        .onDisappear { model.stop() }
        // The last lines may land just before the job reports it finished.
        .onChange(of: job?.phase.isFinished) { _, finished in if finished == true { Task { await model.fetch() } } }
    }

    private func header(_ job: RemoteJob) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: job.phase.symbol).foregroundStyle(job.phase.color)
                Text(job.phase.word).font(.subheadline.weight(.semibold)).foregroundStyle(JC.text)
                if let code = job.exitCode, job.phase.isFinished { Text("· exit \(code)").font(.subheadline).foregroundStyle(JC.text2) }
                Text("· \(job.host)").font(.subheadline).foregroundStyle(JC.text2)
            }
            Text(job.command).font(.system(size: 12, design: .monospaced)).foregroundStyle(JC.text2).lineLimit(3)
            if let error = job.error { Text(error).font(.footnote).foregroundStyle(JC.red) }
        }
        .accessibilityElement(children: .combine)
    }
}
