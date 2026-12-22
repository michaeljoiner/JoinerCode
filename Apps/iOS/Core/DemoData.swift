import Foundation
import JoinerProtocol

/// Sample state that matches the approved mockups. Used by `-demo` and previews only.
enum DemoData {
    static let now = Date()

    static func fullState() -> FullState {
        let t = Date()
        let pAtlas = Project(id: "p-atlas", name: "atlas", kind: .ios, rootPath: "/Users/dev/src/atlas",
                           colorHex: "#64D2FF", defaultAccounts: ["claude": "a-max"], defaultTools: [.iosSimulator], lastActiveAt: t)
        let pLedger = Project(id: "p-ledger", name: "Ledger", kind: .web, rootPath: "/Users/dev/src/Ledger",
                              colorHex: "#30D158", defaultAccounts: ["claude": "a-seat1"], defaultTools: [.browser], lastActiveAt: t.addingTimeInterval(-60))
        let pJoiner = Project(id: "p-joinercode", name: "JoinerCode", kind: .mac, rootPath: "/Users/dev/src/JoinerCode",
                              colorHex: "#FFB340", defaultAccounts: ["claude": "a-max", "opencode": "a-ocgo"], lastActiveAt: t.addingTimeInterval(-120))
        let pFit = Project(id: "p-fitness", name: "Fitness app", kind: .iosAndAndroid, rootPath: "/Users/dev/src/fitness",
                           colorHex: "#BF5AF2", defaultAccounts: ["pi": "a-pi"], defaultTools: [.iosSimulator, .androidEmulator], lastActiveAt: t.addingTimeInterval(-3600))

        func usage(_ f: Double, _ label: String = "5h", resets: TimeInterval = 7200) -> UsageSnapshot {
            UsageSnapshot(windowLabel: label, fraction: f, resetsAt: t.addingTimeInterval(resets), updatedAt: t)
        }
        var accounts = [
            Account(id: "a-max", harnessID: "claude", label: "Claude Max", usage: usage(0.62), weeklyUsage: usage(0.38, "weekly", resets: 3 * 86400)),
            Account(id: "a-seat1", harnessID: "claude", label: "Seat 1", usage: usage(0.28, resets: 9000), weeklyUsage: usage(0.2, "weekly", resets: 4 * 86400)),
            Account(id: "a-seat2", harnessID: "claude", label: "Seat 2", usage: usage(0.45, resets: 5400), weeklyUsage: usage(0.51, "weekly", resets: 4 * 86400)),
            Account(id: "a-seat3", harnessID: "claude", label: "Seat 3", usage: usage(1.0, resets: 2400), weeklyUsage: usage(0.83, "weekly", resets: 2 * 86400)),
            Account(id: "a-seat4", harnessID: "claude", label: "Seat 4", usage: usage(0.1, resets: 15000), weeklyUsage: usage(0.12, "weekly", resets: 5 * 86400)),
            Account(id: "a-ocgo", harnessID: "opencode", label: "OpenCode Go", usage: usage(0.33, "monthly", resets: 12 * 86400)),
            Account(id: "a-pi", harnessID: "pi", label: "Pi", usage: nil),
        ]
        accounts[0].colorHex = "#D97757"

        let harnesses = [
            HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "sparkle", colorHex: "#D97757", installed: true,
                        installedVersion: "2.1.40", statusStrategy: .hooks, supportsAccounts: true),
            HarnessInfo(id: "opencode", displayName: "OpenCode", glyph: "square", colorHex: "#F5F5F7", installed: true,
                        installedVersion: "1.4.2", statusStrategy: .eventStream, supportsAccounts: true),
            HarnessInfo(id: "agy", displayName: "Antigravity", glyph: "triangle", colorHex: "#4285F4", installed: true,
                        installedVersion: "0.9.1", statusStrategy: .heuristic, supportsAccounts: false),
            HarnessInfo(id: "pi", displayName: "Pi", glyph: "function", colorHex: "#E5A00D", installed: true,
                        installedVersion: "0.6.0", statusStrategy: .eventStream, supportsAccounts: true),
        ]

        var s1 = Session(id: "s-release", projectID: pAtlas.id, harnessID: "claude", accountID: "a-max", title: "Release build",
                         cwd: pAtlas.rootPath, state: .needsInput, startedAt: t.addingTimeInterval(-2400), updatedAt: t,
                         tools: [.iosSimulator], activity: "Waiting for approval")
        s1.metrics = SessionMetrics(model: "Opus", effort: "high", contextPercent: 61, contextTokens: 122_000, contextWindow: 200_000,
                                    cacheHitPercent: 88, lastRequestAt: t.addingTimeInterval(-20), cacheTTLSeconds: 3600)
        s1.changes = ChangeSummary(filesChanged: 6, insertions: 142, deletions: 31)
        s1.worktree = WorktreeInfo(path: pAtlas.rootPath + "/.worktrees/release", branch: "agent/release-build", baseRef: "origin/main")
        var s2 = Session(id: "s-webhook", projectID: pLedger.id, harnessID: "claude", accountID: "a-seat1", title: "Webhook retries",
                         cwd: pLedger.rootPath, state: .needsInput, startedAt: t.addingTimeInterval(-1500), updatedAt: t,
                         activity: "Which table: jobs or events?")
        s2.metrics = SessionMetrics(model: "Sonnet", contextPercent: 34, cacheHitPercent: 91, lastRequestAt: t.addingTimeInterval(-60), cacheTTLSeconds: 3600)
        let s3 = Session(id: "s-shots", projectID: pAtlas.id, harnessID: "agy", title: "Screenshot studio", cwd: pAtlas.rootPath,
                         state: .waitingForResources, startedAt: t.addingTimeInterval(-900), updatedAt: t,
                         activity: "Waiting for simulator lease")
        var s4 = Session(id: "s-gateway", projectID: pJoiner.id, harnessID: "claude", accountID: "a-max", title: "Remote gateway",
                         cwd: pJoiner.rootPath, state: .working, startedAt: t.addingTimeInterval(-3000), updatedAt: t,
                         activity: "Editing Gateway.swift")
        s4.metrics = SessionMetrics(model: "Opus", effort: "high", contextPercent: 61, contextTokens: 122_000, contextWindow: 200_000,
                                    cacheHitPercent: 88, lastRequestAt: t.addingTimeInterval(-5), cacheTTLSeconds: 3600)
        s4.changes = ChangeSummary(filesChanged: 4, insertions: 211, deletions: 18)
        s4.pr = PRStatus(number: 42, url: "https://github.com/example/joinercode/pull/42", state: .open, checksPassed: 5, checksTotal: 6)
        var s5 = Session(id: "s-mac-ui", projectID: pJoiner.id, harnessID: "opencode", accountID: "a-ocgo", title: "Mac status ring",
                         cwd: pJoiner.rootPath, state: .working, startedAt: t.addingTimeInterval(-700), updatedAt: t,
                         activity: "Running swift build --target JoinerMacUI")
        s5.canResumeConversation = true
        var s6 = Session(id: "s-timer", projectID: pFit.id, harnessID: "pi", accountID: "a-pi", title: "Workout timer bug",
                         cwd: pFit.rootPath, state: .done, lastMessage: "Fixed the drift; tests pass.", startedAt: t.addingTimeInterval(-7200),
                         updatedAt: t.addingTimeInterval(-1800), activity: "Search found the cause, fixed in Timer.swift")
        s6.canResumeConversation = true
        var s7 = Session(id: "s-old", projectID: pLedger.id, harnessID: "claude", accountID: "a-seat1", title: "Billing export",
                         cwd: pLedger.rootPath, state: .exited, startedAt: t.addingTimeInterval(-86400), updatedAt: t.addingTimeInterval(-40000))
        s7.endReason = .stopped; s7.canResumeConversation = true

        var a1 = Attention(id: "att-perm", sessionID: s1.id, kind: .permission, title: "Run a shell command",
                           detail: "xcodebuild -scheme Tenet -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build",
                           options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "1", isPrimary: true),
                                     AttentionOption(id: "deny", label: "Deny", keystrokes: "3")],
                           createdAt: t.addingTimeInterval(-90), version: 1)
        a1.risk = .high
        a1.request = AttentionRequest(tool: "Bash", command: a1.detail)
        a1.request?.summary = "Build Tenet for the iPhone 17 Pro simulator"
        a1.request?.reason = "To check that the new settings screen compiles."
        var a2 = Attention(id: "att-q", sessionID: s2.id, kind: .question, title: "Which table should store the retry count?",
                           detail: "jobs already has an attempts column. events is append-only.",
                           options: [AttentionOption(id: "q1", label: "jobs", keystrokes: "1"), AttentionOption(id: "q2", label: "events", keystrokes: "2")],
                           acceptsText: true, createdAt: t.addingTimeInterval(-300), version: 1)
        a2.pageID = "demo-page-2"
        a2.pageTitle = "Paywall options, side by side"

        let system = systemSnapshot(at: t, phase: 0)
        return FullState(projects: [pAtlas, pLedger, pJoiner, pFit], accounts: accounts, sessions: [s1, s2, s3, s4, s5, s6, s7],
                         attention: [a1, a2], harnesses: harnesses, system: system,
                         subagents: [s1.id: demoSubagents(for: s1.id, at: t)],
                         host: HostInfo(os: HostInfo.mac, osVersion: "26.1", name: "Mac mini", arch: "arm64"),
                         buildHosts: macBuildHosts(at: t), remoteJobs: macRemoteJobs(at: t))
    }

    /// The second demo computer, a Windows PC: two projects, three agents and one request, so paging,
    /// the grouped Inbox and the badge total all have something to show.
    static func pcState() -> FullState {
        let t = Date()
        let pWeb = Project(id: "p-storefront", name: "Storefront", kind: .web, rootPath: "C:\\Users\\sam\\src\\storefront",
                           colorHex: "#0A84FF", defaultAccounts: ["claude": "a-pc"], defaultTools: [.browser], lastActiveAt: t)
        let pTool = Project(id: "p-installer", name: "Installer", kind: .other, rootPath: "C:\\Users\\sam\\src\\installer",
                            colorHex: "#FF9F0A", defaultAccounts: ["claude": "a-pc"], lastActiveAt: t.addingTimeInterval(-900))
        let accounts = [
            Account(id: "a-pc", harnessID: "claude", label: "Claude Max",
                    usage: UsageSnapshot(windowLabel: "5h", fraction: 0.41, resetsAt: t.addingTimeInterval(6000), updatedAt: t)),
        ]
        let harnesses = [
            HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "sparkle", colorHex: "#D97757", installed: true,
                        installedVersion: "2.1.40", statusStrategy: .hooks, supportsAccounts: true),
        ]
        var w1 = Session(id: "pc-checkout", projectID: pWeb.id, harnessID: "claude", accountID: "a-pc", title: "Checkout flow",
                         cwd: pWeb.rootPath, state: .needsInput, startedAt: t.addingTimeInterval(-1800), updatedAt: t,
                         activity: "Waiting for approval")
        w1.metrics = SessionMetrics(model: "Opus", effort: "high", contextPercent: 42, cacheHitPercent: 90,
                                    lastRequestAt: t.addingTimeInterval(-30), cacheTTLSeconds: 3600)
        let w2 = Session(id: "pc-msi", projectID: pTool.id, harnessID: "claude", accountID: "a-pc", title: "MSI signing",
                         cwd: pTool.rootPath, state: .working, startedAt: t.addingTimeInterval(-600), updatedAt: t,
                         activity: "Running cargo build --release")
        var w3 = Session(id: "pc-lint", projectID: pWeb.id, harnessID: "claude", accountID: "a-pc", title: "Lint cleanup",
                         cwd: pWeb.rootPath, state: .done, lastMessage: "Fixed 14 warnings.", startedAt: t.addingTimeInterval(-5400),
                         updatedAt: t.addingTimeInterval(-2400))
        w3.canResumeConversation = true
        var a1 = Attention(id: "pc-att-perm", sessionID: w1.id, kind: .permission, title: "Run a shell command",
                           detail: "npm run test:e2e -- --project=edge",
                           options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "1", isPrimary: true),
                                     AttentionOption(id: "deny", label: "Deny", keystrokes: "3")],
                           createdAt: t.addingTimeInterval(-45), version: 1)
        a1.risk = .low
        return FullState(projects: [pWeb, pTool], accounts: accounts, sessions: [w1, w2, w3], attention: [a1],
                         harnesses: harnesses, system: pcSystemSnapshot(at: t, phase: 0),
                         host: HostInfo(os: HostInfo.windows, osVersion: "10.0.26100", name: "Studio PC", arch: "x86_64"),
                         buildHosts: pcBuildHosts(at: t), remoteJobs: pcRemoteJobs(at: t))
    }

    static func pcSystemSnapshot(at t: Date, phase: Double) -> SystemSnapshot {
        let gb: UInt64 = 1_000_000_000
        return SystemSnapshot(
            timestamp: t, memoryTotalBytes: 64 * gb, memoryUsedBytes: UInt64((21.5 + 2 * sin(phase / 4)) * 1e9), memoryPressure: .normal,
            swapUsedBytes: 0, cpuUsage: 0.22 + 0.1 * cos(phase / 3), loadAverage1m: 1.4, thermal: .nominal, diskFreeBytes: 690 * gb,
            devices: [], maxDevices: 2,
            heavyJobs: [HeavyJob(id: "pc-j1", kind: .other, command: "cargo build --release", sessionID: "pc-msi", phase: .running,
                                 startedAt: t.addingTimeInterval(-25))],
            verdict: AdmissionVerdict(level: .go),
            bootedAt: Date().addingTimeInterval(-(26 * 3600)), diskTotalBytes: 2000 * gb)
    }

    /// One running, one done and one stopped subagent under the release agent.
    static func demoSubagents(for sid: SessionID, at t: Date) -> [Subagent] {
        [
            Subagent(id: "sub-strings", sessionID: sid, title: "Find every paywall string", kind: "Explore", state: .done,
                     startedAt: t.addingTimeInterval(-540), endedAt: t.addingTimeInterval(-470), toolCount: 6),
            Subagent(id: "sub-sizes", sessionID: sid, title: "Check headline sizes on small phones", kind: "general-purpose",
                     state: .failed, startedAt: t.addingTimeInterval(-400), endedAt: t.addingTimeInterval(-330), toolCount: 3),
            Subagent(id: "sub-snapshots", sessionID: sid, title: "Update snapshot references", kind: "general-purpose",
                     state: .running, startedAt: t.addingTimeInterval(-95), activity: "Ran xcodebuild test", toolCount: 4),
        ]
    }

    static func systemSnapshot(at t: Date, phase: Double) -> SystemSnapshot {
        let gb: UInt64 = 1_000_000_000
        let wobble = sin(phase / 3)
        return SystemSnapshot(
            timestamp: t, memoryTotalBytes: 24 * gb, memoryUsedBytes: UInt64((16.8 + 1.4 * wobble) * 1e9), memoryPressure: .normal,
            swapUsedBytes: 0, cpuUsage: 0.34 + 0.12 * cos(phase / 2), loadAverage1m: 3.1, thermal: .nominal, diskFreeBytes: 412 * gb,
            devices: [DeviceLease(id: "sim-1", platform: .ios, name: "iPhone 17 Pro", holderSessionID: "s-release", since: t.addingTimeInterval(-600)),
                      DeviceLease(id: "emu-1", platform: .android, name: "Pixel 9", holderSessionID: "s-timer", since: t.addingTimeInterval(-1200))],
            maxDevices: 2,
            heavyJobs: [HeavyJob(id: "j1", kind: .swiftBuild, command: "swift build --target JoinerMacUI", sessionID: "s-mac-ui", phase: .running, startedAt: t.addingTimeInterval(-40))],
            verdict: AdmissionVerdict(level: .go),
            bootedAt: Date().addingTimeInterval(-(3 * 86400 + 5 * 3600)), diskTotalBytes: 1000 * gb)
    }

    /// Fifteen minutes of history, one point every 15 seconds, from the same readings the computer's live ticks use.
    static func history(pc: Bool = false) -> [SystemSnapshot] {
        let end = Date()
        return (0..<60).map { i in
            let t = end.addingTimeInterval(Double(i - 59) * 15)
            return pc ? pcSystemSnapshot(at: t, phase: Double(i)) : systemSnapshot(at: t, phase: Double(i))
        }
    }

    // MARK: Terminal sample

    private static let esc = "\u{1b}["
    static func terminalText(for session: Session) -> String {
        let c = esc + "38;2;217;119;87m●" + esc + "0m"
        let g = esc + "32m", r = esc + "31m", d = esc + "2m", z = esc + "0m", b = esc + "1m"
        let lines = [
            "\(b)\(session.title)\(z)  \(d)\(session.cwd)\(z)",
            "",
            "\(c) Reading Paywall.swift",
            "\(c) Edit(Sources/Paywall/Paywall.swift)",
            "  \(g)+ Text(\"Start your free week\")\(z)",
            "  \(r)- Text(\"Subscribe now\")\(z)",
            "\(c) Bash(swift build --target Paywall)",
            "  Compiling Paywall (4 files)",
            "  \(g)Build complete! (8.2s)\(z)",
            "\(c) Updating the localized strings",
            "\(d)Working (42s) · esc to interrupt\(z)",
        ]
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}

// MARK: Build computers (demo)

extension DemoData {
    static let gib: UInt64 = 1_073_741_824

    /// The Mac sends builds to a MacBook (busy with a test run) and a Linux box that is asleep.
    static func macBuildHosts(at t: Date) -> [BuildHostState] {
        [
            BuildHostState(
                host: BuildHost(name: "mini", hostname: "Sams-Mac-mini.local", os: HostInfo.mac, shell: "zsh"),
                health: BuildHostHealth(name: "mini", reachable: true, checkedAt: t, xcodeVersion: "27.1", xcodeBuild: "27A9275",
                                        freeDiskBytes: 212 * gib, memoryFreePercent: 41, memoryTotalBytes: 32 * gib, onACPower: true,
                                        thermal: "nominal", busyWith: "xcodebuild test", busySince: t.addingTimeInterval(-134),
                                        os: HostInfo.mac, osVersion: "26.1", cpuCount: 12, cpuLoadPercent: 78,
                                        tools: ["xcode": "27.1", "swift": "6.3", "node": "24.1.0"]),
                activeJobID: "job-mini-test"),
            BuildHostState(
                host: BuildHost(name: "linux-box", hostname: "linux-box.local", os: HostInfo.linux, shell: "bash"),
                health: BuildHostHealth(name: "linux-box", reachable: false, checkedAt: t.addingTimeInterval(-600),
                                        error: "No answer on port 22 (it may be asleep)."))
        ]
    }

    static func macRemoteJobs(at t: Date) -> [RemoteJob] {
        [
            RemoteJob(id: "job-mini-test", host: "mini", projectID: "p-atlas", sessionID: "s-release", sessionTitle: "Release build",
                      label: "xcodebuild test", command: "xcodebuild test -scheme Atlas -destination 'platform=iOS Simulator,name=iPhone 17'",
                      cwd: "/Users/dev/src/atlas", phase: .running, queuedAt: t.addingTimeInterval(-140),
                      startedAt: t.addingTimeInterval(-134), syncFiles: 214, syncBytes: 3_400_000),
            RemoteJob(id: "job-mini-build", host: "mini", projectID: "p-joinercode", label: "swift build", command: "swift build",
                      cwd: "/Users/dev/src/JoinerCode", phase: .succeeded, queuedAt: t.addingTimeInterval(-3000),
                      startedAt: t.addingTimeInterval(-2990), endedAt: t.addingTimeInterval(-2800), exitCode: 0,
                      tail: "Build complete! (183.2s)"),
            RemoteJob(id: "job-mini-fail", host: "mini", projectID: "p-ledger", label: "xcodebuild archive", command: "xcodebuild archive -scheme Ledger",
                      cwd: "/Users/dev/src/Ledger", phase: .failed, queuedAt: t.addingTimeInterval(-7200),
                      startedAt: t.addingTimeInterval(-7190), endedAt: t.addingTimeInterval(-7000), exitCode: 65,
                      error: "The build failed (exit 65).", tail: "error: No signing certificate found"),
        ]
    }

    /// The PC sends builds to the Mac mini (idle) for its iOS work.
    static func pcBuildHosts(at t: Date) -> [BuildHostState] {
        [
            BuildHostState(
                host: BuildHost(name: "mini", hostname: "Mac-mini.local", os: HostInfo.mac, shell: "zsh"),
                health: BuildHostHealth(name: "mini", reachable: true, checkedAt: t, xcodeVersion: "27.1", freeDiskBytes: 55 * gib,
                                        memoryFreePercent: 58, memoryTotalBytes: 24 * gib, onACPower: true, thermal: "nominal",
                                        os: HostInfo.mac, osVersion: "26.1", cpuCount: 10, cpuLoadPercent: 12,
                                        tools: ["xcode": "27.1", "swift": "6.3", "cargo": "1.91.0"])),
        ]
    }

    static func pcRemoteJobs(at t: Date) -> [RemoteJob] {
        [
            RemoteJob(id: "job-mini-ios", host: "mini", projectID: "p-storefront", sessionTitle: "Checkout flow",
                      label: "xcodebuild build", command: "xcodebuild build -scheme StorefrontiOS",
                      cwd: "C:\\Users\\sam\\src\\storefront", phase: .succeeded, queuedAt: t.addingTimeInterval(-1500),
                      startedAt: t.addingTimeInterval(-1490), endedAt: t.addingTimeInterval(-1310), exitCode: 0,
                      tail: "** BUILD SUCCEEDED **"),
        ]
    }

    /// What each demo job has logged so far.
    static func remoteJobLogs() -> [String: String] {
        [
            "job-mini-test": """
            Sending 214 files (3.4 MB) to mini
            Running on mini: xcodebuild test -scheme Atlas
            Test Suite 'All tests' started
            Test Suite 'AtlasTests' started
            Test Case 'PushTests.testPermissionPrompt' passed (0.412 seconds)
            Test Case 'PushTests.testDeniedState' passed (0.208 seconds)

            """,
            "job-mini-build": "Sending 96 files (1.1 MB) to mini\nBuilding for debugging...\nBuild complete! (183.2s)\n",
            "job-mini-fail": "Running on mini: xcodebuild archive -scheme Ledger\nerror: No signing certificate found\n** ARCHIVE FAILED **\n",
            "job-mini-ios": "Sending 412 files (8.0 MB) to mini\nRunning on mini: xcodebuild build -scheme StorefrontiOS\n** BUILD SUCCEEDED **\n",
        ]
    }

    /// More test lines for a watched demo job.
    static let moreTestLines = [
        "Test Case 'SyncTests.testOfflineQueue' passed (1.031 seconds)",
        "Test Case 'SyncTests.testConflict' passed (0.774 seconds)",
        "Test Case 'WidgetTests.testSnapshot' passed (0.390 seconds)",
        "Test Case 'StoreTests.testRestore' passed (0.122 seconds)",
        "Test Suite 'AtlasTests' passed",
    ]
}

// MARK: Pages

extension DemoData {
    static func pages(now: Date = .now) -> [SavedPage] {
        [SavedPage(id: "demo-page-1", title: "Launch readiness report", path: "/Users/o/Code/app/report.html", kind: .html, size: 18_432,
                   createdAt: now.addingTimeInterval(-7_200), updatedAt: now.addingTimeInterval(-900), projectName: "Trail Notes", agentTitle: "Release",
                   type: "report", summary: "Two checks are left before 1.2 ships.", version: 2,
                   versions: [.init(number: 2, at: now.addingTimeInterval(-900), size: 18_432),
                              .init(number: 1, at: now.addingTimeInterval(-7_200), size: 15_870)]),
         SavedPage(id: "demo-page-2", title: "Paywall options, side by side", path: "/Users/o/Code/app/paywall.html", kind: .html, size: 48_120,
                   createdAt: now.addingTimeInterval(-90_000), updatedAt: now.addingTimeInterval(-90_000), projectName: "Trail Notes", agentTitle: "Design",
                   type: "preview", summary: "Three paywall layouts to pick from.", version: 1),
         SavedPage(id: "demo-page-3", title: "Offline sync plan", path: "/Users/o/Code/app/sync-plan.md", kind: .html, size: 9_204,
                   createdAt: now.addingTimeInterval(-200_000), updatedAt: now.addingTimeInterval(-200_000), projectName: "Trail Notes", agentTitle: "Sync",
                   type: "plan", summary: "Queue edits on the phone and merge them when it reconnects.", version: 1)]
    }

    /// The first save of the launch report, for the version menu.
    static let pageHTMLv1 = pageHTML.replacingOccurrences(of: "Two checks are left", with: "Four checks are left")

    static let pageHTML = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>Launch readiness report</title>
    <style>body{font:17px -apple-system;margin:20px;background:#fff;color:#111}h1{font-size:26px}li{margin:8px 0}</style></head>
    <body><h1>Launch readiness</h1><p>Two checks are left before 1.2 ships.</p><ul><li>Timer keeps running in the background</li>
    <li>Paywall copy in Spanish</li></ul></body></html>
    """
}
