import AppKit
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// What the launcher sends as `NewSessionRequest.chatMode` (design 5.3.8 and 3.2), and where old
/// Settings tab ids land now that there are five tabs.
@Suite struct LauncherRequestTests {
    static func harness(_ id: HarnessID, driver: String?, startsInChat: Bool?) -> HarnessInfo {
        var h = HarnessInfo(id: id, displayName: id, glyph: "x", colorHex: "#000000", installed: true,
                            statusStrategy: .hooks, supportsAccounts: false)
        h.chatDriver = driver
        h.startsInChat = startsInChat
        return h
    }

    static func choice(_ h: HarnessInfo?, id: HarnessID? = nil, chatFirst: Bool = true, v2: Bool = true,
                       coordinator: Bool = false, tournament: Bool = false) -> LauncherChatChoice {
        LauncherChatChoice(harness: h, harnessID: id ?? h?.id ?? "claude", chatFirst: chatFirst, chatDriversV2: v2,
                           coordinator: coordinator, tournament: tournament)
    }

    /// Toggle off: no `chatMode`, so the daemon's policy decides.
    @Test func toggleOffSendsNothing() {
        let c = Self.choice(Self.harness("claude", driver: "claudePipe", startsInChat: true))
        #expect(c.toggleTitle == "Start in the terminal")
        #expect(c.chatMode(toggleOn: false) == nil)
    }

    /// A harness that starts in chat: the toggle reads "Start in the terminal" and sends false.
    @Test func startInTheTerminalSendsFalse() {
        let c = Self.choice(Self.harness("codex", driver: "codexStdio", startsInChat: true))
        #expect(c.startsInChat)
        #expect(c.chatMode(toggleOn: true) == false)
    }

    /// A harness with a driver that starts in the terminal (Pi): "Start in chat" sends true.
    @Test func startInChatSendsTrue() {
        let c = Self.choice(Self.harness("pi", driver: "piRPC", startsInChat: false))
        #expect(c.toggleTitle == "Start in chat")
        #expect(c.chatMode(toggleOn: true) == true)
        #expect(c.chatMode(toggleOn: false) == nil)
    }

    /// No driver (generic), a coordinator, or a tournament: no toggle, and nothing is sent.
    @Test func noToggleWithoutAChoice() {
        let generic = Self.choice(Self.harness("generic", driver: nil, startsInChat: false))
        #expect(generic.toggleTitle == nil)
        #expect(generic.chatMode(toggleOn: true) == nil)
        let claude = Self.harness("claude", driver: "claudePipe", startsInChat: true)
        #expect(Self.choice(claude, coordinator: true).toggleTitle == nil)
        #expect(Self.choice(claude, tournament: true).chatMode(toggleOn: true) == nil)
    }

    /// Against a daemon without `chatFirst` the launcher keeps its old rule: Claude, or any harness but
    /// generic once the daemon has drivers v2, and the toggle asks for chat.
    @Test func olderDaemonKeepsTodaysBehavior() {
        let claude = Self.choice(nil, id: "claude", chatFirst: false, v2: false)
        #expect(claude.toggleTitle == "Start in chat")
        #expect(claude.chatMode(toggleOn: true) == true)
        #expect(claude.chatMode(toggleOn: false) == nil)
        #expect(Self.choice(nil, id: "codex", chatFirst: false, v2: false).toggleTitle == nil)
        #expect(Self.choice(nil, id: "codex", chatFirst: false, v2: true).chatMode(toggleOn: true) == true)
        #expect(Self.choice(nil, id: "generic", chatFirst: false, v2: true).toggleTitle == nil)
    }

    /// The Settings master switch writes `startIn` for every harness with a driver, and reads on only
    /// when all of them are set to the terminal.
    @Test func startInSettingCoversHarnessesWithADriver() {
        var claude = Self.harness("claude", driver: "claudePipe", startsInChat: true)
        let generic = Self.harness("generic", driver: nil, startsInChat: false)
        #expect(StartInSetting.covered([claude, generic]).map(\.id) == ["claude"])
        #expect(!StartInSetting.allTerminal([claude, generic]))
        claude.launchDefaults = StartInSetting.defaults(claude, startIn: HarnessLaunchDefaults.startInTerminal)
        #expect(StartInSetting.allTerminal([claude, generic]))
        #expect(!StartInSetting.startsInChat(claude))
        // Clearing it leaves nothing to store.
        #expect(StartInSetting.defaults(claude, startIn: nil) == nil)
    }

    /// Old tab ids (saved, or set by a deep link) open the tab that holds their cards now.
    @Test func oldSettingsTabsMapToTheNewOnes() {
        typealias P = SettingsView.Page
        #expect(P.allCases == [.general, .accounts, .agents, .devices, .advanced])
        #expect(P.resolve("general") == .general)
        #expect(P.resolve("accounts") == .accounts)
        #expect(P.resolve("devices") == .devices)
        #expect(P.resolve("harnesses") == .agents)
        #expect(P.resolve("resources") == .advanced)
        #expect(P.resolve("appStore") == .advanced)
        #expect(P.resolve("notifications") == .general)
        #expect(P.resolve("advanced") == .advanced)
        #expect(P.resolve("something else") == .general)
    }
}

/// The launcher's coordinator side: which agent it starts on, and (with JOINER_SNAPSHOT_DIR set)
/// `win-launcher-coordinator*.png`.
@MainActor
@Suite(.serialized) struct CoordinatorLauncherTests {
    static func info(_ id: HarnessID, _ name: String, can: Bool?, installed: Bool = true) -> HarnessInfo {
        var h = HarnessInfo(id: id, displayName: name, glyph: "x", colorHex: "#5B8DEF", installed: installed,
                            statusStrategy: .hooks, supportsAccounts: false)
        h.canCoordinate = can
        return h
    }

    @Test func startsOnClaudeElseTheFirstThatCanCoordinate() {
        let all = [Self.info("agy", "Antigravity", can: false), Self.info("codex", "Codex", can: true), Self.info("claude", "Claude Code", can: true)]
        #expect(NewAgentLauncher.coordinatorHarness("codex", in: all) == "claude")
        #expect(NewAgentLauncher.coordinatorHarness("agy", in: Array(all.prefix(2))) == "codex")
        #expect(NewAgentLauncher.coordinatorHarness("agy", in: Array(all.prefix(1))) == "agy")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"] != nil)) func snapshots() async throws {
        let codex = Self.info("codex", "Codex", can: true), agy = Self.info("agy", "Antigravity", can: false)
        let claude = Self.info("claude", "Claude Code", can: true)
        for (name, list, project) in [("claude", [agy, codex, claude], "jobs"), ("codex", [agy, codex], "jobs"), ("rows", [agy, codex, claude], nil),
                                      ("none", [agy], "jobs")] as [(String, [HarnessInfo], String?)] {
            let h = await WindowSnapshots.host(.overview, width: 1100, height: 760) { m in
                m.store.apply(.harnesses(list))
                m.openLauncher(project: project, coordinator: true)
            }
            try await WindowSnapshots.shoot(h, "launcher-coordinator-\(name)")
        }
    }
}
