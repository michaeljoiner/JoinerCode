import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen and Dynamic Island view of the running agents (`RunningActivityController`).
struct RunningLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RunningAgentsAttributes.self) { context in
            let s = context.state
            HStack(spacing: 12) {
                Image(systemName: s.needsYou > 0 ? "exclamationmark.bubble.fill" : "sparkles")
                    .font(.title3).foregroundStyle(s.needsYou > 0 ? JC.amber : JC.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.headline(s)).font(.headline).foregroundStyle(JC.text)
                    Self.line(context).font(.subheadline).foregroundStyle(JC.text2).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let since = s.since, s.running > 0, s.needsYou == 0 {
                    Text(since, style: .timer).font(.subheadline.monospacedDigit()).foregroundStyle(JC.text2)
                        .frame(maxWidth: 64, alignment: .trailing)
                }
            }
            .padding(16)
            .activityBackgroundTint(JC.bg)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: s.needsYou > 0 ? "exclamationmark.bubble.fill" : "sparkles")
                        .foregroundStyle(s.needsYou > 0 ? JC.amber : JC.accent)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(Self.headline(s)).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Self.line(context).font(.subheadline).lineLimit(1)
                }
            } compactLeading: {
                Image(systemName: s.needsYou > 0 ? "exclamationmark.bubble.fill" : "sparkles")
                    .foregroundStyle(s.needsYou > 0 ? JC.amber : JC.accent)
            } compactTrailing: {
                Text("\(s.needsYou > 0 ? s.needsYou : s.running)").monospacedDigit()
            } minimal: {
                Text("\(s.needsYou > 0 ? s.needsYou : s.running)").monospacedDigit()
            }
        }
    }

    /// "1 stopped · 4 working", or how many are running when nothing waits.
    private static func headline(_ s: RunningAgentsAttributes.ContentState) -> String {
        if s.needsYou > 0 { return "\(s.needsYou) stopped" + (s.running > 0 ? " · \(s.running) working" : "") }
        return s.running == 1 ? "1 agent running" : "\(s.running) agents running"
    }

    /// "Oldest: Sync fix, 1 min": the age moves on its own.
    @ViewBuilder private static func line(_ context: ActivityViewContext<RunningAgentsAttributes>) -> some View {
        let s = context.state
        if s.needsYou > 0, let name = s.oldestAgent, let since = s.oldestSince {
            Text("Oldest: \(name), \(Text(.currentDate, format: .offset(to: since, allowedFields: [.day, .hour, .minute], maxFieldCount: 1, sign: .never)))")
        } else if let line = s.topTitle ?? detail(context) {
            Text(line)
        }
    }

    private static func detail(_ context: ActivityViewContext<RunningAgentsAttributes>) -> String? {
        context.attributes.computerName.isEmpty ? nil : "On \(context.attributes.computerName)"
    }
}
