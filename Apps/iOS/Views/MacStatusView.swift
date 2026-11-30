import SwiftUI
import JoinerProtocol
import JoinerCore

/// The computer tab: one page per paired computer, following the same current page as the Agents
/// tab. With a single computer it looks as it always has, titled with that computer's name.
struct MacStatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            if model.computers.count > 1 {
                ComputerPager(includeAdd: false) { _ in ComputerStatusPage() }
                    .computerScreenTitle(includeAdd: false)
            } else {
                ComputerStatusPage()
                    .environment(model.current)
                    .screenTitle(model.current.map(Self.title) ?? "Computer")
            }
        }
    }

    /// The computer's name (the owner's, the pairing record's, then `FullState.host`), falling back
    /// to "Mac mini" or "PC" before any is known.
    static func title(_ c: Computer) -> String {
        let name = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return c.kind == .mac ? "Mac mini" : c.kindWord
    }
}

/// One computer's health, simulators and usage.
struct ComputerStatusPage: View {
    @Environment(Computer.self) private var computer: Computer?

    var body: some View {
        List {
            if let computer {
                let store = computer.store
                hero(store, computer: computer).hairlineRow()
                if let s = store.system {
                    gauges(s, store: store).hairlineRow()
                    spark(computer.history).hairlineRow()
                    runningLine(s, store: store).hairlineRow()
                    Section {
                        ForEach(s.devices) { d in deviceRow(d, store: store).hairlineRow() }
                        if s.devices.isEmpty { Text("None booted").foregroundStyle(JC.text2).hairlineRow() }
                    } header: { SectionLabel("Simulators · \(s.devices.count) of \(s.maxDevices)") }
                }
                Section {
                    ForEach(store.accounts.filter { $0.usage != nil }) { a in usageRow(a).hairlineRow() }
                } header: { SectionLabel("Usage") }
                BuildComputersSection(computer: computer)
            }
        }
        .hairlineList()
        .refreshable { await computer?.reconnect() }
    }

    private func hero(_ store: ClientStore, computer: Computer) -> some View {
        let v = store.system?.verdict.level
        let (text, color): (String, Color) = switch v {
        case .go?: ("Healthy", JC.green)
        case .caution?: ("Busy", JC.text)
        case .hold?: ("Holding new work", JC.red)
        case nil: ("Unknown", JC.text2)
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(computer.isReachable ? color : JC.text2).frame(width: 8, height: 8)
                Text(computer.isReachable ? text : "Unreachable").font(.subheadline.weight(.semibold)).foregroundStyle(JC.text)
                Text("· via Tailscale\(computer.link.roundTripMS.map { " · \($0) ms" } ?? "")")
                    .font(.subheadline).foregroundStyle(JC.text2)
            }
            if let reasons = store.system?.verdict.reasons, !reasons.isEmpty {
                Text(reasons.joined(separator: ". ")).font(.footnote).foregroundStyle(JC.text2)
            }
            if let booted = store.system?.bootedAt {
                Text("Up \(Self.uptime(since: booted))").font(.footnote).foregroundStyle(JC.text2)
            }
            if !computer.isReachable, let seen = computer.lastSeen {
                Text("Last seen \(seen.timeText). Showing saved data.").font(.footnote).foregroundStyle(JC.text2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "3 days 5 hours", "5 hours 12 minutes", "12 minutes". Computed when the page draws, from the boot time.
    static func uptime(since booted: Date, now: Date = .now) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.maximumUnitCount = 2
        f.allowedUnits = [.day, .hour, .minute]
        return f.string(from: max(now.timeIntervalSince(booted), 60)) ?? ""
    }

    private func gauges(_ s: SystemSnapshot, store: ClientStore) -> some View {
        let mem = Double(s.memoryUsedBytes) / Double(max(s.memoryTotalBytes, 1))
        let gb = Double(s.diskFreeBytes) / 1e9
        let minDisk = Double(store.policy.minFreeDiskBytes) / 1e9
        // The computer reports its disk size; an older daemon doesn't, so the ring keeps its 200 GB scale.
        let total = s.diskTotalBytes.map { Double($0) / 1e9 } ?? 200
        return HStack(spacing: 6) {
            RingGauge(title: "Memory", fraction: mem, number: "\(Int((mem * 100).rounded()))", unit: "%", alert: s.memoryPressure == .critical)
            RingGauge(title: "CPU", fraction: s.cpuUsage, number: "\(Int((s.cpuUsage * 100).rounded()))", unit: "%", alert: false)
            RingGauge(title: "Disk free", fraction: min(gb / max(total, 1), 1), number: "\(Int(gb.rounded()))", unit: "GB", alert: gb < minDisk)
        }
    }

    private func spark(_ history: [SystemSnapshot]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Last 15 min").foregroundStyle(JC.text2)
                Spacer()
                Text("memory").foregroundStyle(JC.text)
                Text("· cpu").foregroundStyle(JC.text2)
            }
            .font(.footnote)
            Sparkline(memory: history.map { Double($0.memoryUsedBytes) / Double(max($0.memoryTotalBytes, 1)) },
                      cpu: history.map(\.cpuUsage))
                .frame(height: 56)
                .accessibilityHidden(true)
        }
    }

    private func runningLine(_ s: SystemSnapshot, store: ClientStore) -> some View {
        let running = store.sessions.filter { $0.state == .working || $0.state == .starting }.count
        var text = "\(running) agent\(running == 1 ? "" : "s") running"
        if let job = s.heavyJobs.first(where: { $0.phase == .running }) {
            let holder = job.sessionID.flatMap { store.session($0) }
            let project = holder.flatMap { store.project($0.projectID)?.name }
            text += " · build lock held by \(project ?? job.kind.rawValue)"
        }
        return Text(text).font(.subheadline).foregroundStyle(JC.text)
    }

    private func deviceRow(_ d: DeviceLease, store: ClientStore) -> some View {
        HStack(spacing: 12) {
            Image(systemName: d.platform == .ios ? "iphone" : "smartphone")
                .frame(width: 22).foregroundStyle(JC.text2)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.name).foregroundStyle(JC.text)
                if let sid = d.holderSessionID, let s = store.session(sid) {
                    Text("Held by \(s.title)").font(.footnote).foregroundStyle(JC.text2)
                }
            }
            Spacer()
            Text(d.platform == .ios ? "iOS" : "Android").font(.footnote).foregroundStyle(JC.text2)
        }
        .accessibilityElement(children: .combine)
    }

    private func usageRow(_ a: Account) -> some View {
        let u = a.usage
        let f = u?.fraction ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(a.label).foregroundStyle(JC.text)
                Spacer()
                if f >= 1 {
                    Text("Limit reached").foregroundStyle(JC.orange).fontWeight(.semibold)
                } else if let r = u?.resetsAt {
                    Text("resets \(r.timeText)").font(.footnote).foregroundStyle(JC.text2)
                }
            }
            .font(.body)
            ProgressBar(fraction: f)
            if let w = a.weeklyUsage?.fraction {
                Text("Weekly \(Int((w * 100).rounded()))%").font(.footnote).foregroundStyle(JC.text2)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(Int((f * 100).rounded())) percent")
    }
}

struct ProgressBar: View {
    var fraction: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.14))
                Capsule().fill(JC.text).frame(width: g.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 4)
    }
}

struct RingGauge: View {
    var title: String
    var fraction: Double
    var number: String
    var unit: String
    var alert: Bool
    @ScaledMetric(relativeTo: .title) private var diameter: CGFloat = 86

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.12), lineWidth: 7)
                Circle().trim(from: 0, to: min(max(fraction, 0.003), 1))
                    .stroke(alert ? JC.red : JC.text, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    Text(number).font(.system(.title2, design: .rounded, weight: .semibold)).monospacedDigit()
                    Text(unit).font(.caption2).foregroundStyle(JC.text2)
                }
            }
            .frame(width: diameter, height: diameter)
            Text(title).font(.footnote).foregroundStyle(JC.text2)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(number) \(unit)")
    }
}

struct Sparkline: View {
    var memory: [Double]
    var cpu: [Double]

    var body: some View {
        Canvas { ctx, size in
            func path(_ values: [Double]) -> Path {
                var p = Path()
                guard values.count > 1 else { return p }
                for (i, v) in values.enumerated() {
                    let pt = CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1),
                                     y: size.height * (1 - CGFloat(min(max(v, 0), 1))))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                return p
            }
            ctx.stroke(path(cpu), with: .color(JC.text.opacity(0.4)), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            ctx.stroke(path(memory), with: .color(JC.text), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
    }
}
