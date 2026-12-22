import ActivityKit
import Foundation

/// The Live Activity for running agents. The app starts and updates it locally while it is in front;
/// no push server is involved. `staleDate` marks it out of date when the app can no longer refresh it.
struct RunningAgentsAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var running: Int
        var needsYou: Int
        /// The oldest request waiting on the owner, when there is one.
        var topTitle: String?
        /// The agent that has waited longest, and since when.
        var oldestAgent: String?
        var oldestSince: Date?
        /// When the longest-running agent started working.
        var since: Date?
    }
    var computerName: String
}
