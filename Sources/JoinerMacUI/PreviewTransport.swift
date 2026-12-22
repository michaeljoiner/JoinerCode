import Foundation
import JoinerProtocol
import JoinerCore

/// In-memory daemon stand-in seeded with the mockups' data. Used for `--demo` and until the
/// real unix socket transport is wired in.
public final class PreviewTransport: DaemonTransport, Sendable {
    private let stream: AsyncStream<ServerEvent>
    private let continuation: AsyncStream<ServerEvent>.Continuation
    private let state: PreviewState

    public init() {
        let (s, c) = AsyncStream<ServerEvent>.makeStream(bufferingPolicy: .unbounded)
        stream = s; continuation = c
        state = PreviewState(seed: PreviewData.fullState())
        c.yield(.welcome(wireVersion: JoinerWire.version, daemonVersion: "preview", features: [DaemonFeature.pages, DaemonFeature.showcase]))
        Task {
            c.yield(.snapshot(await self.state.full))
            c.yield(.devices(await self.state.devices))
        }
    }

    public func events() -> AsyncStream<ServerEvent> { stream }

    public func send(_ envelope: CommandEnvelope) async throws {
        let events = await state.handle(envelope.command)
        let payload: String?
        if case .createPairingOffer = envelope.command {
            payload = PreviewPayloads.json(PairingOffer(
                qrPayload: "JCPAIR1:demo", expiresAt: .now.addingTimeInterval(120),
                hosts: ["mac-mini.tail1234.ts.net", "100.101.102.103"], port: 7788,
                macFingerprint: "4F2A 91C7 B03E", reachableRemotely: true))
        } else {
            payload = await PreviewPayloads.payload(for: envelope.command, state: state.full)
        }
        continuation.yield(.reply(requestID: envelope.requestID, ok: true, error: nil, payloadJSON: payload))
        for e in events { continuation.yield(e) }
        if case .callTool(_, let name, let args) = envelope.command {
            let r = StudioDemo.toolReply(name: name, args: args)
            let content = (try? JSONSerialization.data(withJSONObject: [["type": "text", "text": r.text]])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            continuation.yield(.toolResult(requestID: envelope.requestID, ok: r.ok, contentJSON: content))
        }
        // Demo pairing: a phone "scans" the code a moment after the offer is made.
        if case .createPairingOffer = envelope.command {
            Task {
                try? await Task.sleep(for: .seconds(2))
                continuation.yield(.pairingRequest(await state.makePairingRequest()))
            }
        }
        // New sessions start, then settle into working a moment later.
        if case .newSession = envelope.command, let started = await state.takeStarting() {
            Task {
                try? await Task.sleep(for: .milliseconds(900))
                if let s = await state.markWorking(started) { continuation.yield(.sessionUpserted(s)) }
            }
        }
    }
}

actor PreviewState {
    var full: FullState
    private var startingID: SessionID?
    var devices: [DeviceInfo] = [
        DeviceInfo(id: "dev-1", name: "Sam's iPhone 17 Pro", model: "iPhone18,1", pairedAt: PreviewData.ago(60 * 24 * 12),
                   lastSeenAt: .now, lastAddress: "100.88.14.20", pushEnabled: true, online: true),
        DeviceInfo(id: "dev-2", name: "iPhone 15", model: "iPhone15,4", pairedAt: PreviewData.ago(60 * 24 * 90),
                   lastSeenAt: PreviewData.ago(60 * 26), lastAddress: "100.74.3.9", pushEnabled: false, online: false),
    ]
    private var pending: PairingRequest?
    init(seed: FullState) { full = seed }

    func makePairingRequest() -> PairingRequest {
        let r = PairingRequest(id: "pair-demo", deviceName: "Sam's iPad mini", model: "iPad14,1", code: "428913")
        pending = r
        return r
    }

    func takeStarting() -> SessionID? { defer { startingID = nil }; return startingID }

    func markWorking(_ id: SessionID) -> Session? {
        guard let i = full.sessions.firstIndex(where: { $0.id == id }) else { return nil }
        full.sessions[i].state = .working; full.sessions[i].updatedAt = .now
        return full.sessions[i]
    }

    func handle(_ command: Command) -> [ServerEvent] {
        switch command {
        case .upsertProject(let p):
            if let i = full.projects.firstIndex(where: { $0.id == p.id }) { full.projects[i] = p } else { full.projects.append(p) }
            return [.projectUpserted(p)]
        case .removeProject(let id):
            full.projects.removeAll { $0.id == id }
            return [.projectRemoved(id: id)]
        case .upsertAccount(let a):
            if let i = full.accounts.firstIndex(where: { $0.id == a.id }) { full.accounts[i] = a } else { full.accounts.append(a) }
            return [.accountUpserted(a)]
        case .removeAccount(let id):
            full.accounts.removeAll { $0.id == id }
            return [.accountRemoved(id: id)]
        case .newSession(let r):
            let accountID = r.accountID ?? full.accounts.filter { $0.harnessID == r.harnessID }
                .min { ($0.usage?.fraction ?? 0) < ($1.usage?.fraction ?? 0) }?.id
            let cwd = full.projects.first { $0.id == r.projectID }?.rootPath ?? "~"
            let s = Session(projectID: r.projectID, harnessID: r.harnessID, accountID: accountID,
                            title: r.title ?? r.initialPrompt.map { String($0.prefix(28)) } ?? "New agent",
                            cwd: cwd, state: .starting, lastMessage: r.initialPrompt, tools: r.tools, role: r.role)
            full.sessions.append(s); startingID = s.id
            return [.sessionUpserted(s)]
        case .stopSession(let id):
            guard let i = full.sessions.firstIndex(where: { $0.id == id }) else { return [] }
            full.sessions[i].state = .exited
            full.attention.removeAll { $0.sessionID == id }
            return [.sessionUpserted(full.sessions[i])]
        case .renameSession(let id, let title):
            guard let i = full.sessions.firstIndex(where: { $0.id == id }) else { return [] }
            full.sessions[i].title = title
            return [.sessionUpserted(full.sessions[i])]
        case .removeSession(let id):
            full.sessions.removeAll { $0.id == id }
            full.attention.removeAll { $0.sessionID == id }
            return [.sessionRemoved(id: id)]
        case .answer(let aid, _, _, _):
            guard let a = full.attention.first(where: { $0.id == aid }) else { return [] }
            full.attention.removeAll { $0.id == aid }
            var out: [ServerEvent] = [.attentionResolved(id: aid, by: .mac)]
            if let i = full.sessions.firstIndex(where: { $0.id == a.sessionID }) {
                full.sessions[i].state = .working; full.sessions[i].updatedAt = .now
                out.append(.sessionUpserted(full.sessions[i]))
            }
            return out
        case .setAdmissionPolicy(let p):
            full.policy = p
            return [.policy(p)]
        case .checkHarnessUpdates:
            for i in full.harnesses.indices { full.harnesses[i].lastCheckedAt = .now }
            return [.harnesses(full.harnesses)]
        case .updateHarness(let id):
            if let i = full.harnesses.firstIndex(where: { $0.id == id }) {
                full.harnesses[i].installedVersion = full.harnesses[i].latestVersion
                full.harnesses[i].lastCheckedAt = .now
            }
            return [.harnesses(full.harnesses)]
        case .upsertTask(let t):
            var list = full.tasks ?? []
            if let i = list.firstIndex(where: { $0.id == t.id }) { list[i] = t } else { list.append(t) }
            full.tasks = list
            return [.taskUpserted(t)]
        case .removeTask(let id):
            full.tasks?.removeAll { $0.id == id }
            return [.taskRemoved(id: id)]
        case .resolveProposal(let id, let approve):
            guard var p = full.proposals?.first(where: { $0.id == id }) else { return [] }
            p.state = approve ? .approved : .dismissed
            if let i = full.proposals?.firstIndex(where: { $0.id == id }) { full.proposals?[i] = p }
            return [.proposalUpserted(p)]
        case .listDevices:
            return [.devices(devices)]
        case .revokeDevice(let id):
            if let id { devices.removeAll { $0.id == id } } else { devices.removeAll() }
            return [.devices(devices)]
        case .setDeviceReadOnly(let id, let readOnly):
            if let i = devices.firstIndex(where: { $0.id == id }) { devices[i].readOnly = readOnly }
            return [.devices(devices)]
        case .confirmPairing(let requestID, let accept):
            guard let r = pending, r.id == requestID else { return [] }
            pending = nil
            if accept {
                devices.append(DeviceInfo(id: "dev-\(devices.count + 1)", name: r.deviceName, model: r.model, lastSeenAt: .now,
                                          lastAddress: "100.66.2.5", online: true))
            }
            return [.pairingResolved(id: requestID), .devices(devices)]
        default:
            return []
        }
    }
}

/// Data from the E mockups: 5 projects, every session state, 2 attention items, 5 Claude accounts
/// plus OpenCode Go.
enum PreviewData {
    static func ago(_ minutes: Double) -> Date { Date.now.addingTimeInterval(-minutes * 60) }

    static func fullState() -> FullState {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let projects = [
            Project(id: "ledger", name: "Ledger", kind: .mixed, rootPath: home + "/Websites/Ledger",
                    colorHex: "#2f6bff", lastActiveAt: ago(2)),
            Project(id: "fitness", name: "Fitness app", kind: .iosAndAndroid, rootPath: home + "/Apps/Fitness",
                    colorHex: "#e0613a", lastActiveAt: ago(3)),
            Project(id: "joinercode", name: "JoinerCode", kind: .mac, rootPath: home + "/Websites/JoinerCode",
                    colorHex: "#1fa37a", lastActiveAt: ago(1)),
            Project(id: "studio", name: "Studio site", kind: .web, rootPath: home + "/Websites/studio",
                    colorHex: "#8a5cf6", lastActiveAt: ago(5)),
            Project(id: "portal", name: "Client portal", kind: .web, rootPath: home + "/Websites/client-portal",
                    colorHex: "#6b6b70", lastActiveAt: ago(60 * 48)),
        ]
        func usage(_ f: Double?, _ label: String = "5h") -> UsageSnapshot { UsageSnapshot(windowLabel: label, fraction: f) }
        var accounts = [
            Account(id: "max", harnessID: "claude", label: "Max", colorHex: "#D97757", usage: usage(0.62)),
            Account(id: "teams-a", harnessID: "claude", label: "Teams A", colorHex: "#D97757", usage: usage(0.18)),
            Account(id: "teams-b", harnessID: "claude", label: "Teams B", colorHex: "#D97757", usage: usage(0.04)),
            Account(id: "teams-c", harnessID: "claude", label: "Teams C", colorHex: "#D97757", usage: usage(0.88)),
            Account(id: "teams-d", harnessID: "claude", label: "Teams D", colorHex: "#D97757", usage: usage(nil)),
            Account(id: "go", harnessID: "opencode", label: "OpenCode Go", colorHex: "#8e8e93", usage: usage(0.31, "weekly")),
        ]
        // Windows with reset times, so the Overview and Context screens can show a pace projection.
        func window(_ f: Double, _ label: String, resetsIn: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(windowLabel: label, fraction: f, resetsAt: Date.now.addingTimeInterval(resetsIn))
        }
        accounts[0].usage = window(0.71, "5h", resetsIn: 40 * 60)
        accounts[0].weeklyUsage = window(0.46, "weekly", resetsIn: 2 * 86400)
        accounts[1].usage = window(0.48, "5h", resetsIn: 2 * 3600)
        accounts[1].weeklyUsage = window(0.22, "weekly", resetsIn: 3 * 86400)
        accounts[2].usage = window(0.12, "5h", resetsIn: 4 * 3600)
        accounts[3].usage = usage(nil)
        // Teams accounts keep their own login folder; only Max uses the system login.
        for i in 1...4 { accounts[i].configDir = "~/.claude-\(accounts[i].id)" }
        let seq = Counter()
        func s(_ id: String, _ project: String, _ harness: String, _ account: String?, _ title: String,
               _ state: SessionState, ageMin: Double, tools: [ToolKind] = [], last: String? = nil, rss: UInt64 = 900_000_000) -> Session {
            Session(id: id, projectID: project, harnessID: harness, accountID: account, title: title,
                    cwd: projects.first { $0.id == project }?.rootPath ?? "", state: state, lastMessage: last,
                    startedAt: ago(1000 - Double(seq.next()) * 20), updatedAt: ago(ageMin), pid: 4000, residentBytes: rss, tools: tools)
        }
        var sessions = [
            s("sync-fix", "ledger", "claude", "max", "Sync fix", .needsInput, ageMin: 1, last: "Wants to run xcrun simctl boot"),
            s("ios-widget", "ledger", "claude", "teams-a", "iOS widget", .working, ageMin: 12),
            s("mcp-docs", "ledger", "opencode", "go", "MCP docs", .done, ageMin: 60),
            s("workout-timer", "fitness", "claude", "teams-a", "Workout timer", .working, ageMin: 8, tools: [.iosSimulator, .androidEmulator]),
            s("android-parity", "fitness", "agy", nil, "Android parity", .working, ageMin: 3, tools: [.androidEmulator]),
            s("paywall-copy", "fitness", "opencode", "go", "Paywall copy", .done, ageMin: 40),
            s("plan", "joinercode", "claude", "teams-b", "Plan", .needsInput, ageMin: 2),
            s("contact-form", "studio", "opencode", "go", "Contact form", .working, ageMin: 5, tools: [.browser]),
            s("pricing-page", "studio", "claude", "max", "Pricing page", .done, ageMin: 22),
            s("ledger-ios", "ledger", "claude", "teams-b", "iOS build", .waitingForResources, ageMin: 4, tools: [.iosSimulator]),
        ]
        if let i = sessions.firstIndex(where: { $0.id == "workout-timer" }) {
            sessions[i].metrics = SessionMetrics(
                model: "Opus 5.5", effort: "high", contextPercent: 86, contextTokens: 172_000, contextWindow: 200_000,
                cacheHitPercent: 94, lastRequestAt: ago(19), cacheTTLSeconds: 3600, costUSD: 3.12,
                compactions: [CompactionEvent(at: ago(160), trigger: .auto, beforePercent: 92, afterPercent: 31),
                              CompactionEvent(at: ago(75), trigger: .idle, beforePercent: 88, afterPercent: 29)])
        }
        // v2 coordinator and board for the Fitness app (workstream U1). The workout-timer metrics above are U2's.
        func tweak(_ id: String, _ f: (inout Session) -> Void) {
            if let i = sessions.firstIndex(where: { $0.id == id }) { f(&sessions[i]) }
        }
        tweak("workout-timer") {
            $0.worktree = WorktreeInfo(path: home + "/Apps/Fitness-worktrees/rest-timer", branch: "joiner/rest-timer", baseRef: "origin/main", createdAt: ago(300))
            $0.changes = ChangeSummary(filesChanged: 6, insertions: 142, deletions: 38)
            $0.pr = PRStatus(number: 48, url: "https://github.com/example/fitness/pull/48", state: .open, checksPassed: 3, checksTotal: 4,
                             failing: ["UI tests: RestTimerTests.testSkip"], updatedAt: ago(6))
            $0.taskID = "t13"; $0.activity = "Editing RestTimerView.swift"
        }
        tweak("android-parity") {
            $0.worktree = WorktreeInfo(path: home + "/Apps/Fitness-worktrees/android-rest", branch: "joiner/android-rest", baseRef: "origin/main", createdAt: ago(280))
            $0.changes = ChangeSummary(filesChanged: 3, insertions: 71, deletions: 12)
            $0.metrics = SessionMetrics(model: "agy-model", contextPercent: 41, contextTokens: 82_000, cacheHitPercent: 88, costUSD: 1.18)
            $0.taskID = "t14"; $0.activity = "Running the Pixel build"
        }
        tweak("paywall-copy") {
            $0.worktree = WorktreeInfo(path: home + "/Apps/Fitness-worktrees/paywall", branch: "joiner/paywall-copy", baseRef: "origin/main", createdAt: ago(200))
            $0.changes = ChangeSummary(filesChanged: 2, insertions: 64, deletions: 22)
            $0.pr = PRStatus(number: 49, url: "https://github.com/example/fitness/pull/49", state: .open, checksPassed: 4, checksTotal: 4, updatedAt: ago(20))
            $0.metrics = SessionMetrics(contextPercent: 27, contextTokens: 54_000, cacheHitPercent: 91, costUSD: 0.46)
            $0.taskID = "t11"
        }
        tweak("sync-fix") { $0.activity = "Waiting for permission"; $0.metrics = SessionMetrics(contextPercent: 52) }
        tweak("ios-widget") { $0.activity = "Editing WidgetTimeline.swift"; $0.metrics = SessionMetrics(contextPercent: 34) }
        tweak("mcp-docs") { $0.lastMessage = "Docs updated, ready for review" }
        tweak("contact-form") { $0.activity = "Checking the form in the browser"; $0.metrics = SessionMetrics(contextPercent: 21) }
        tweak("pricing-page") { $0.lastMessage = "Pricing page shipped to preview" }
        tweak("plan") { $0.activity = "Which approach for the daemon split?"; $0.metrics = SessionMetrics(contextPercent: 63) }
        tweak("ledger-ios") { $0.activity = "Waiting for a simulator slot" }
        sessions.append(Session(id: "spike-old", projectID: "studio", harnessID: "claude", accountID: "teams-a", title: "Animation spike",
                                cwd: projects[3].rootPath, state: .exited, startedAt: ago(900), updatedAt: ago(300)))
        sessions.append(Session(id: "lint-pass", projectID: "joinercode", harnessID: "claude", accountID: "teams-a", title: "Lint pass",
                                cwd: projects[2].rootPath, state: .ready, lastMessage: "Ready for the next task", startedAt: ago(200), updatedAt: ago(14)))
        sessions.append(Session(id: "coord-fitness", projectID: "fitness", harnessID: "claude", accountID: "max", title: "Coordinator",
                                cwd: home + "/Apps/Fitness", state: .working, startedAt: ago(1100), updatedAt: ago(1), pid: 4100,
                                residentBytes: 700_000_000, role: .coordinator,
                                metrics: SessionMetrics(model: "claude-opus-4", contextPercent: 38, contextTokens: 76_000, cacheHitPercent: 96, costUSD: 2.05),
                                activity: "Waiting on #13 and #14, then the parity flow"))
        let claims = [
            FileClaim(id: "c1", projectID: "fitness", sessionID: "workout-timer", pattern: "Timer/**", expiresAt: .now.addingTimeInterval(12 * 60 + 30)),
            FileClaim(id: "c2", projectID: "fitness", sessionID: "android-parity", pattern: "android/\u{2026}/rest/**", expiresAt: .now.addingTimeInterval(4 * 60 + 30)),
        ]
        let tasks = [
            BoardTask(id: "t9", projectID: "fitness", number: 9, title: "Set up UI test target", status: .done, createdBy: "coord-fitness", updatedAt: ago(500)),
            BoardTask(id: "t10", projectID: "fitness", number: 10, title: "Localize timer strings", status: .done, createdBy: "coord-fitness", updatedAt: ago(400)),
            BoardTask(id: "t11", projectID: "fitness", number: 11, title: "Paywall copy pass", status: .review, assignee: "paywall-copy", createdBy: "coord-fitness", updatedAt: ago(20)),
            BoardTask(id: "t12", projectID: "fitness", number: 12, title: "Shared formatter", status: .done, assignee: "workout-timer", createdBy: "coord-fitness", updatedAt: ago(120)),
            BoardTask(id: "t13", projectID: "fitness", number: 13, title: "iOS rest timer view", status: .inProgress, blockedBy: ["t12"], assignee: "workout-timer", createdBy: "coord-fitness", updatedAt: ago(8)),
            BoardTask(id: "t14", projectID: "fitness", number: 14, title: "Android rest timer view", status: .inProgress, blockedBy: ["t12"], assignee: "android-parity", createdBy: "coord-fitness", updatedAt: ago(3)),
            BoardTask(id: "t15", projectID: "fitness", number: 15, title: "Parity flow on both phones", status: .pending, blockedBy: ["t13", "t14"], createdBy: "coord-fitness", updatedAt: ago(110)),
            BoardTask(id: "t-auth", projectID: "ledger", number: 4, title: "Split auth middleware into a module", status: .pending),
        ]
        let proposals = [
            Proposal(id: "p-parity", projectID: "fitness", sessionID: "coord-fitness", kind: .idea,
                     title: "Android shows 90 instead of 1:30. Add a parity check that runs the rest-timer flow on both phones after every timer change?",
                     tasks: ["Parity check script", "Run it from CI"], createdAt: ago(20)),
            Proposal(id: "p-ship", projectID: "fitness", sessionID: "coord-fitness", kind: .ship,
                     title: "Paywall copy is done and checks pass. Open PR #49 and merge when green?", createdAt: ago(2)),
            Proposal(id: "p-instr", projectID: "fitness", sessionID: "workout-timer", kind: .instructionEdit,
                     title: "Workout timer · AGENTS.md", path: "AGENTS.md",
                     diff: "+ - Clamp countdowns at zero before formatting.", createdAt: ago(9)),
            Proposal(id: "p-auth", projectID: "ledger", sessionID: "sync-fix", kind: .idea,
                     title: "Three agents touched the auth middleware this week. Split it into its own module first?", createdAt: ago(45)),
        ]
        let attention = [
            Attention(id: "att-sync", sessionID: "sync-fix", kind: .permission,
                      title: "xcrun simctl boot \"iPhone 17 Pro\"", detail: "Bash",
                      options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "1", isPrimary: true),
                                AttentionOption(id: "deny", label: "Deny", keystrokes: "3")],
                      createdAt: ago(1)),
            Attention(id: "att-plan", sessionID: "plan", kind: .question,
                      title: "relay on Cloudflare or Tailscale only?",
                      options: [AttentionOption(id: "cf", label: "Cloudflare", keystrokes: "1"),
                                AttentionOption(id: "ts", label: "Tailscale", keystrokes: "2")],
                      acceptsText: true, createdAt: ago(2)).showing(ShowcaseDemo.relay),
            Attention(id: "att-apk", sessionID: "android-parity", kind: .permission,
                      title: "Install app-debug.apk on Pixel 9?", detail: "Bash",
                      options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "1", isPrimary: true),
                                AttentionOption(id: "always", label: "Always for this project", keystrokes: "2")],
                      createdAt: ago(3)),
        ]
        let harnesses = [
            HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "C", colorHex: "#D97757", installed: true,
                        installedVersion: "2.1.4", latestVersion: "2.1.7", lastCheckedAt: ago(14), statusStrategy: .hooks, supportsAccounts: true),
            HarnessInfo(id: "agy", displayName: "Antigravity", glyph: "A", colorHex: "#8AB4F8", installed: true,
                        installedVersion: "0.9.2", latestVersion: "0.9.2", lastCheckedAt: ago(14), statusStrategy: .heuristic, supportsAccounts: false),
            HarnessInfo(id: "opencode", displayName: "OpenCode Go", glyph: "O", colorHex: "#3a3a3c", installed: true,
                        installedVersion: "1.4.0", latestVersion: "1.4.3", lastCheckedAt: ago(14), statusStrategy: .eventStream, supportsAccounts: true),
            HarnessInfo(id: "pi", displayName: "Pi", glyph: "π", colorHex: "#B197FC", installed: true,
                        installedVersion: "0.6.1", latestVersion: "0.6.1", lastCheckedAt: ago(14), statusStrategy: .eventStream, supportsAccounts: false),
            HarnessInfo(id: "generic", displayName: "Generic", glyph: "›", colorHex: "#636366", installed: true,
                        statusStrategy: .heuristic, supportsAccounts: false),
        ]
        let gb: UInt64 = 1_000_000_000
        let system = SystemSnapshot(
            memoryTotalBytes: 24 * gb, memoryUsedBytes: UInt64(15.2 * Double(gb)), memoryPressure: .normal,
            swapUsedBytes: UInt64(0.4 * Double(gb)), cpuUsage: 0.38, loadAverage1m: 2.4, thermal: .nominal, diskFreeBytes: 30 * gb,
            devices: [
                DeviceLease(id: "ios-1", platform: .ios, name: "iPhone 17 Pro", holderSessionID: "workout-timer", since: ago(8)),
                DeviceLease(id: "and-1", platform: .android, name: "Pixel 9 · API 36", holderSessionID: "android-parity", since: ago(3)),
            ],
            maxDevices: 2,
            heavyJobs: [HeavyJob(kind: .gradle, command: "gradle assembleDebug", sessionID: "android-parity", phase: .running, startedAt: ago(2)),
                        HeavyJob(kind: .xcodebuild, command: "xcodebuild test", sessionID: "workout-timer", phase: .queued, startedAt: ago(1)),
                        HeavyJob(kind: .ffmpeg, command: "ffmpeg preview", sessionID: "contact-form", phase: .queued, startedAt: ago(1))],
            verdict: AdmissionVerdict(level: .go))
        return FullState(projects: projects, accounts: accounts, sessions: sessions, attention: attention,
                         harnesses: harnesses, system: system, policy: .default,
                         tasks: tasks, claims: claims, proposals: proposals)
    }
}

final class Counter { private var n = 0; func next() -> Int { n += 1; return n } }
