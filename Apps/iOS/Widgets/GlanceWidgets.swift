import SwiftUI
import WidgetKit
import JoinerProtocol

/// Widgets read the App Group file the app (or the notification extension) wrote. The timeline has
/// one entry and never expires: the app asks for a reload when something a widget shows changes, so
/// there is no clock-driven refresh.
struct GlanceEntry: TimelineEntry {
    let date: Date
    let snapshot: GlanceSnapshot
}

struct GlanceProvider: TimelineProvider {
    func placeholder(in context: Context) -> GlanceEntry { GlanceEntry(date: .now, snapshot: .sample) }

    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        completion(GlanceEntry(date: .now, snapshot: context.isPreview ? .sample : GlanceStore.load().asOf(.now)))
    }

    /// One entry now, plus one for the moment a live snapshot gets old enough to show its age. Not a
    /// clock: at most one extra entry per write.
    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let now = Date()
        let s = GlanceStore.load()
        var entries = [GlanceEntry(date: now, snapshot: s.asOf(now))]
        let ages = s.savedAt.addingTimeInterval(GlanceSnapshot.freshFor)
        if s.live, ages > now { entries.append(GlanceEntry(date: ages, snapshot: s.asOf(ages))) }
        completion(Timeline(entries: entries, policy: .never))
    }
}

extension GlanceSnapshot {
    /// A "live" snapshot older than this shows its age like any saved one.
    static let freshFor: TimeInterval = 5 * 60

    func asOf(_ date: Date) -> GlanceSnapshot {
        guard live, date.timeIntervalSince(savedAt) >= Self.freshFor else { return self }
        var s = self
        s.live = false
        return s
    }
}

extension GlanceSnapshot {
    static var sample: GlanceSnapshot {
        let now = Date()
        let a = GlanceAgent(id: "a", attentionID: "x", project: "JoinerCode", title: "Fix reader", harnessID: "claude",
                            state: .needsInput, line: "Run swift test?", since: now)
        let b = GlanceAgent(id: "b", project: "Ledger", title: "Release 1.2", harnessID: "codex", state: .working,
                            line: "Writing release notes", since: now)
        return GlanceSnapshot(paired: true, macName: "Mac mini", live: true, needsYou: [a], running: [b, b],
                              mac: nil)
    }
}

// MARK: Pieces

private struct NotPaired: View {
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "iphone.and.arrow.forward").font(.title2)
            Text("Open JoinerCode to pair a computer").font(.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(WT.text2)
    }
}

/// "Saved 5 min ago" unless the app was connected and in use at the last save and that was only
/// minutes ago, so a stale count is never mistaken for live.
private struct Freshness: View {
    var snapshot: GlanceSnapshot
    var body: some View {
        if !snapshot.live {
            Text("Saved \(snapshot.savedAt, style: .relative) ago")
                .font(.caption2).foregroundStyle(WT.text2)
        }
    }
}

private struct AgentLine: View {
    var agent: GlanceAgent
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(WT.color(agent.state)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.project.isEmpty ? agent.title : "\(agent.project) · \(agent.title)")
                    .font(.footnote.weight(.semibold)).foregroundStyle(WT.text).lineLimit(1)
                if let line = agent.line {
                    Text(line).font(.caption).foregroundStyle(WT.text2).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct CountTile: View {
    var title: String
    var count: Int
    var color: Color
    var snapshot: GlanceSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(WT.text2)
            Text("\(count)").font(.system(size: 44, weight: .semibold, design: .rounded)).foregroundStyle(count > 0 ? color : WT.text)
                .contentTransition(.numericText())
            Spacer(minLength: 0)
            Freshness(snapshot: snapshot)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct AgentList: View {
    var title: String
    var color: Color
    var agents: [GlanceAgent]
    var total: Int
    var rows: Int
    var snapshot: GlanceSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.footnote.weight(.semibold)).foregroundStyle(color)
                Spacer()
                Text("\(total)").font(.footnote.weight(.semibold)).foregroundStyle(WT.text2)
            }
            if agents.isEmpty {
                Text(total == 0 ? "Nothing right now" : "\(total) more in the app").font(.caption).foregroundStyle(WT.text2)
            } else {
                ForEach(agents.prefix(rows)) { AgentLine(agent: $0) }
            }
            Spacer(minLength: 0)
            Freshness(snapshot: snapshot)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: Needs you

struct NeedsYouWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: GlanceEntry
    var body: some View {
        let s = entry.snapshot
        if !s.paired { NotPaired() } else {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 0) {
                        Image(systemName: "exclamationmark.bubble").font(.caption2)
                        Text("\(s.needsYouCount)").font(.title2.weight(.semibold)).monospacedDigit()
                    }
                }
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.needsYouCount == 0 ? "Nothing needs you" : "\(s.needsYouCount) need\(s.needsYouCount == 1 ? "s" : "") you")
                        .font(.headline)
                    if let first = s.needsYou.first {
                        Text(first.project.isEmpty ? first.title : first.project).font(.caption)
                        if let line = first.line { Text(line).font(.caption2).lineLimit(1) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemMedium:
                AgentList(title: "Needs you", color: WT.amber, agents: s.needsYou, total: s.needsYouCount, rows: 3, snapshot: s)
            default:
                CountTile(title: "Needs you", count: s.needsYouCount, color: WT.amber, snapshot: s)
            }
        }
    }
}

struct NeedsYouWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "JoinerNeedsYou", provider: GlanceProvider()) { entry in
            NeedsYouWidgetView(entry: entry).containerBackground(WT.bg, for: .widget)
        }
        .configurationDisplayName("Needs you")
        .description("Agents waiting for a permission or an answer.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

// MARK: Running

struct RunningWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: GlanceEntry
    var body: some View {
        let s = entry.snapshot
        if !s.paired { NotPaired() } else {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 0) {
                        Image(systemName: "terminal").font(.caption2)
                        Text("\(s.runningCount)").font(.title2.weight(.semibold)).monospacedDigit()
                    }
                }
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(s.runningCount) agent\(s.runningCount == 1 ? "" : "s") running").font(.headline)
                    if s.needsYouCount > 0 { Text("\(s.needsYouCount) waiting on you").font(.caption) }
                    if let first = s.running.first { Text(first.title).font(.caption2).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemMedium:
                AgentList(title: "Running", color: WT.accent, agents: s.running, total: s.runningCount, rows: 3, snapshot: s)
            default:
                CountTile(title: "Running", count: s.runningCount, color: WT.accent, snapshot: s)
            }
        }
    }
}

struct RunningWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "JoinerRunning", provider: GlanceProvider()) { entry in
            RunningWidgetView(entry: entry).containerBackground(WT.bg, for: .widget)
        }
        .configurationDisplayName("Running agents")
        .description("How many agents are working, and on what.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

// MARK: Mac status

struct MacStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: GlanceEntry

    private func ring(_ title: String, _ fraction: Double, _ value: String) -> some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.14), lineWidth: 5)
                Circle().trim(from: 0, to: min(max(fraction, 0.005), 1))
                    .stroke(WT.text, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90))
                Text(value).font(.caption.weight(.semibold)).foregroundStyle(WT.text).monospacedDigit()
            }
            .frame(width: 52, height: 52)
            Text(title).font(.caption2).foregroundStyle(WT.text2)
        }
    }

    var body: some View {
        let s = entry.snapshot
        if !s.paired { NotPaired() } else if let mac = s.mac {
            let (text, color): (String, Color) = switch mac.level {
            case .go: ("Healthy", WT.green)
            case .caution: ("Busy", WT.text)
            case .hold: ("Holding new work", WT.red)
            }
            let gb = Double(mac.diskFreeBytes) / 1e9
            let total = mac.diskTotalBytes.map { Double($0) / 1e9 } ?? 200
            switch family {
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(s.macName ?? "Computer"): \(text)").font(.headline)
                    Text("Memory \(Int((mac.memoryFraction * 100).rounded()))%  CPU \(Int((mac.cpuFraction * 100).rounded()))%")
                        .font(.caption)
                    Text("\(Int(gb.rounded())) GB free").font(.caption2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemMedium:
                VStack(alignment: .leading, spacing: 8) {
                    header(s, text, color, mac)
                    HStack {
                        ring("Memory", mac.memoryFraction, "\(Int((mac.memoryFraction * 100).rounded()))%")
                        ring("CPU", mac.cpuFraction, "\(Int((mac.cpuFraction * 100).rounded()))%")
                        ring("Disk free", min(gb / max(total, 1), 1), "\(Int(gb.rounded()))")
                    }
                    .frame(maxWidth: .infinity)
                }
            default:
                VStack(alignment: .leading, spacing: 6) {
                    header(s, text, color, mac)
                    HStack(spacing: 10) {
                        ring("Mem", mac.memoryFraction, "\(Int((mac.memoryFraction * 100).rounded()))")
                        ring("CPU", mac.cpuFraction, "\(Int((mac.cpuFraction * 100).rounded()))")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            VStack(spacing: 4) {
                Image(systemName: "desktopcomputer").font(.title2)
                Text("No computer status yet").font(.caption)
            }
            .foregroundStyle(WT.text2)
        }
    }

    private func header(_ s: GlanceSnapshot, _ text: String, _ color: Color, _ mac: GlanceMac) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Circle().fill(s.live ? color : WT.text2).frame(width: 8, height: 8)
                Text(text).font(.footnote.weight(.semibold)).foregroundStyle(WT.text).lineLimit(1)
            }
            if !s.live { Freshness(snapshot: s) }
            else if let booted = mac.bootedAt {
                Text("Up \(booted, style: .relative)").font(.caption2).foregroundStyle(WT.text2)
            }
        }
    }
}

struct MacStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "JoinerMacStatus", provider: GlanceProvider()) { entry in
            MacStatusWidgetView(entry: entry).containerBackground(WT.bg, for: .widget)
        }
        .configurationDisplayName("Computer status")
        .description("Memory, CPU and free disk on your first computer, as of the last time the app saw it.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}
