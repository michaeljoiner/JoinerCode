import ActivityKit
import Foundation
import JoinerProtocol

/// Starts, updates and ends the running-agents Live Activity from what the app sees. One activity for all
/// computers. Updates only when the counts or the top request change, so it costs nothing while idle.
@MainActor
final class RunningActivityController {
    /// ActivityKit's handle isn't Sendable; it is only touched from the main actor and the calls below.
    private struct Handle: @unchecked Sendable { let activity: Activity<RunningAgentsAttributes> }

    private var activity: Activity<RunningAgentsAttributes>?
    private var last: RunningAgentsAttributes.ContentState?

    func update(_ snapshot: GlanceSnapshot) {
        let state = RunningAgentsAttributes.ContentState(
            running: snapshot.runningCount, needsYou: snapshot.needsYouCount,
            topTitle: snapshot.needsYou.first.map { $0.line ?? $0.title },
            oldestAgent: snapshot.needsYou.first?.title, oldestSince: snapshot.needsYou.first?.since,
            since: snapshot.running.map(\.since).min())
        guard state.running + state.needsYou > 0 else { end(); return }
        guard state != last else { return }
        last = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(20 * 60))
        if let activity {
            let handle = Handle(activity: activity)
            Task { await handle.activity.update(content) }
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            activity = try? Activity.request(attributes: RunningAgentsAttributes(computerName: snapshot.macName ?? ""), content: content)
        }
    }

    func end() {
        last = nil
        guard let current = activity else { return }
        activity = nil
        let handle = Handle(activity: current)
        Task { await handle.activity.end(nil, dismissalPolicy: .immediate) }
    }
}
