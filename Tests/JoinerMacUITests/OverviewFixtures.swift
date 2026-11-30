import Foundation
import JoinerProtocol
@testable import JoinerMacUI

/// A busy afternoon: four projects with agents, one quiet project, a coordinator waiting on spawn
/// approval, a worker waiting for the owner's go, one agent at its usage limit, a permission prompt.
@MainActor
enum OverviewFixtures {
    static let now = Date()
    static func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    static let bible = Project(id: "bible", name: "bible", kind: .ios, rootPath: "/nonexistent/bible", colorHex: "#C0392B", lastActiveAt: ago(1))
    static let tennis = Project(id: "tennis", name: "tennis", kind: .ios, rootPath: "/nonexistent/tennis", colorHex: "#2F6BFF", lastActiveAt: ago(2))
    static let mow = Project(id: "mow", name: "Mow", kind: .ios, rootPath: "/nonexistent/mow", colorHex: "#27AE60", lastActiveAt: ago(30))
    static let walkie = Project(id: "walkie", name: "Relay", kind: .iosAndAndroid, rootPath: "/nonexistent/walkie", colorHex: "#E67E22", lastActiveAt: ago(5))
    static let jobs = Project(id: "jobs", name: "jobboard", kind: .web, rootPath: "/nonexistent/jobs", colorHex: "#8E44AD", lastActiveAt: ago(60 * 50))

    static func session(_ id: String, _ project: Project, _ title: String, _ state: SessionState, account: String? = "seat2",
                        coordinator: Bool = false, last: String? = nil, activity: String? = nil, updated: Double = 3,
                        started: Double = 60, context: Double? = nil) -> Session {
        var s = Session(id: id, projectID: project.id, harnessID: "claude", accountID: account, title: title, cwd: "/tmp",
                        state: state, lastMessage: last, startedAt: ago(started), updatedAt: ago(updated),
                        role: coordinator ? .coordinator : nil, activity: activity)
        if let context { s.metrics = SessionMetrics(contextPercent: context) }
        return s
    }

    static var limited: Session {
        var s = session("t-depth", tennis, "depth", .rateLimited, account: "seat1",
                        last: "You've hit your limit · resets 9:40pm", updated: 12)
        let reset = Calendar.current.date(bySettingHour: 21, minute: 40, second: 0, of: now) ?? now
        s.usageLimit = UsageLimitHold(since: ago(12), resetsAt: reset)
        return s
    }

    static var sessions: [Session] {
        [
            session("b-coord", bible, "Coordinator", .done, coordinator: true,
                    last: "4 agent spawns awaiting your approval; nothing started.", updated: 4, started: 300),
            session("b-reader", bible, "reader", .working, activity: "Running xcodebuild test (BibleReaderTests)", updated: 0.2, context: 41),
            session("b-agent1", bible, "Agent 1", .done,
                    last: "Build 41 is ready and held. Awaiting owner's go for phone install.", updated: 9),
            session("b-audio", bible, "audio", .done, last: "Added the fade on pause. Tests pass, committed on audio-fade.", updated: 22),
            session("t-coord", tennis, "Coordinator", .working, coordinator: true, activity: "Reading the digest from 3 agents", updated: 0.5, started: 400),
            session("t-sessions", tennis, "sessions", .working, account: "seat1", activity: "Editing SessionStore.swift", updated: 1, context: 88),
            session("t-gameplay", tennis, "gameplay", .working, activity: "Waiting on build lock", updated: 2, started: 50),
            limited,
            session("m-coord", mow, "Coordinator", .ready, account: nil, coordinator: true, updated: 30, started: 30),
            session("w-ring", walkie, "ring", .needsInput, updated: 1),
            session("b-old1", bible, "purchase", .exited, last: "Done.", updated: 200),
            session("b-old2", bible, "fonts", .exited, updated: 300),
            session("t-old", tennis, "court", .exited, updated: 500),
        ]
    }

    static var attention: [Attention] {
        [Attention(id: "att-ring", sessionID: "w-ring", kind: .permission, title: "Bash(rm -rf build/DerivedData)",
                   options: [AttentionOption(id: "yes", label: "Allow", keystrokes: "1", isPrimary: true, role: .allow),
                             AttentionOption(id: "no", label: "Deny", keystrokes: "\u{1b}", role: .deny)],
                   createdAt: ago(1))]
    }

    static var proposals: [Proposal] {
        ["verse-share", "plans", "widgets", "search"].enumerated().map { i, t in
            Proposal(id: "p\(i)", projectID: "bible", sessionID: "b-coord", kind: .idea, title: "Start \(t)",
                     spawn: [SpawnRequest(harnessID: "claude", title: t, prompt: "Build \(t).")], createdAt: ago(4))
        }
    }

    static var accounts: [Account] {
        [Account(id: "seat1", harnessID: "claude", label: "Seat 1",
                 usage: UsageSnapshot(windowLabel: "5h", fraction: 1.0, resetsAt: now.addingTimeInterval(3600)),
                 weeklyUsage: UsageSnapshot(windowLabel: "weekly", fraction: 0.61)),
         Account(id: "seat2", harnessID: "claude", label: "Seat 2",
                 usage: UsageSnapshot(windowLabel: "5h", fraction: 0.42, resetsAt: now.addingTimeInterval(9000)),
                 weeklyUsage: UsageSnapshot(windowLabel: "weekly", fraction: 0.33)),
         Account(id: "codex", harnessID: "codex", label: "Default"),
         Account(id: "oc", harnessID: "opencode", label: "Default"),
         Account(id: "agy", harnessID: "agy", label: "Default"),
         Account(id: "pi", harnessID: "pi", label: "Default")]
    }

    static func snapshot(projects: [Project]? = nil, sessions: [Session]? = nil, attention: [Attention]? = nil,
                         proposals: [Proposal]? = nil, accounts: [Account]? = nil,
                         waitingDismissed: [SessionID: String] = [:]) -> OverviewSnapshot {
        let list = sessions ?? Self.sessions
        return OverviewSnapshot.build(
            projects: projects ?? [bible, tennis, mow, walkie, jobs], sessions: list,
            attention: attention ?? Self.attention, proposals: proposals ?? Self.proposals,
            accounts: accounts ?? Self.accounts, harnesses: [],
            title: { $0.title }, lastMessage: { $0.lastMessage },
            dismissable: { a, s in AppModel.attentionDismissable(a, session: s) },
            waitingDismissed: waitingDismissed, now: now)
    }

    static func live(_ sessions: [Session]) -> @MainActor (SessionID) -> OverviewLive {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return { id in
            let s = byID[id]
            return OverviewLive(activity: s?.activity, lastMessage: s?.lastMessage, updatedAt: s?.updatedAt ?? now,
                                contextPercent: s?.metrics?.contextPercent)
        }
    }
}
