import AppKit
import SwiftUI
import Testing
import JoinerProtocol
import JoinerCore
import JoinerTerminal
@testable import JoinerMacUI

/// The terminal-first agent view: what the attention card reads out of an item, its keys, the
/// terminal as the one input, the read-only transcript's merge, and the cleanup of the removed
/// Reader's and message box's settings.
@MainActor
@Suite struct TerminalFirstTests {
    static let sid: SessionID = "s1"

    static func permissionOptions(always: Bool = true) -> [AttentionOption] {
        [AttentionOption(id: "yes", label: "Allow", keystrokes: "1", isPrimary: true, role: .allow)]
            + (always ? [AttentionOption(id: "always", label: "Always allow", keystrokes: "2", role: .allowAlways)] : [])
            + [AttentionOption(id: "no", label: "Deny", keystrokes: "\u{1b}", role: .deny)]
    }

    // MARK: Summary

    @Test func bashFromAHook() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Bash?", detail: "swift test --filter Charge",
                          options: Self.permissionOptions())
        let s = AttentionSummary(a)
        #expect(s.tool == "Bash")
        #expect(s.body == .command("swift test --filter Charge"))
        #expect(s.note == nil)
        #expect(AttentionCard.headline(a, s) == "Bash wants to run a command")
    }

    @Test func bashAsAStep() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Bash(rm -rf build/DerivedData)")
        #expect(AttentionSummary(a) == AttentionSummary(tool: "Bash", body: .command("rm -rf build/DerivedData")))
        // A command with only the tool's name as detail.
        let b = Attention(sessionID: Self.sid, kind: .permission, title: "xcrun simctl boot \"iPhone 17 Pro\"", detail: "Bash")
        #expect(AttentionSummary(b) == AttentionSummary(tool: "Bash", body: .command("xcrun simctl boot \"iPhone 17 Pro\"")))
    }

    @Test func editWithADiff() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Edit?",
                          detail: "Sources/Billing/Charge.swift\n@@ -40,3 +40,4 @@\n let hold = try await holds.record(order)\n-try await bill(order)\n+guard hold.ok else { return }\n+try await bill(order, hold: hold)",
                          options: Self.permissionOptions())
        let s = AttentionSummary(a)
        #expect(s.tool == "Edit")
        guard case .file(let path, let diff) = s.body else { Issue.record("not a file: \(s.body)"); return }
        #expect(path == "Sources/Billing/Charge.swift")
        #expect(diff.map(\.kind) == [.hunk, .context, .removed, .added, .added])
        #expect(diff[2].text == "try await bill(order)")
        #expect(AttentionCard.headline(a, s) == "Edit wants to change a file")
    }

    @Test func aHookCardSaysWhatItIsAbout() {
        var edit = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Edit?", detail: "readable summary",
                             options: Self.permissionOptions())
        edit.request = AttentionRequest(tool: "Edit", path: "/p/Sources/App.swift", diff: "-old\n+new", agentID: "a1", agentType: "Explore")
        #expect(AttentionSummary(edit) == AttentionSummary(tool: "Edit", body: .file(path: "/p/Sources/App.swift",
                                                                                     diff: [.init(kind: .removed, text: "old"), .init(kind: .added, text: "new")]),
                                                           subagent: "Explore"))
        var bash = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Bash?", detail: "ls")
        bash.request = AttentionRequest(tool: "Bash", command: "ls -la")
        #expect(AttentionSummary(bash) == AttentionSummary(tool: "Bash", body: .command("ls -la")))
        var fetch = Attention(sessionID: Self.sid, kind: .permission, title: "Allow WebFetch?", detail: "example.com")
        fetch.request = AttentionRequest(tool: "WebFetch", url: "https://example.com/a", domain: "example.com")
        #expect(AttentionSummary(fetch).body == .text("https://example.com/a"))
    }

    @Test func aScreenDialogTitle() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Edit file Sources/App.swift",
                          detail: "+let x = 1\nDo you want to make this edit?")
        let s = AttentionSummary(a)
        #expect(s.body == .file(path: "Sources/App.swift", diff: [.init(kind: .added, text: "let x = 1")]))
        #expect(s.note == "Do you want to make this edit?")
    }

    @Test func diffPreviewIsCapped() {
        let lines = (0..<40).map { "+line \($0)" }
        let diff = AttentionSummary.diff(lines)
        #expect(diff.count == AttentionSummary.diffLimit + 1)
        #expect(diff.last?.text == "\u{2026} 28 more lines")
        // A preview the daemon already cut says how much it left out.
        #expect(AttentionSummary.diff(["+a", "\u{2026} 5 more lines"]).last?.text == "\u{2026} 5 more lines")
        #expect(AttentionSummary.diffLine("+++ b/x") == nil && AttentionSummary.diffLine("plain") == nil)
    }

    @Test func questionsTrustAndUnknownToolsKeepTheirWords() {
        let q = Attention(sessionID: Self.sid, kind: .question, title: "Which store?", detail: "Pick one")
        #expect(AttentionSummary(q) == AttentionSummary(tool: nil, body: .text("Which store?"), note: "Pick one"))
        let trust = Attention(sessionID: Self.sid, kind: .permission, title: "Trust this folder?", detail: "/x")
        #expect(AttentionSummary(trust).body == .text("Trust this folder?"))
        let web = Attention(sessionID: Self.sid, kind: .permission, title: "Allow WebFetch?", detail: "https://example.com")
        #expect(AttentionSummary(web) == AttentionSummary(tool: "WebFetch", body: .text("https://example.com")))
        let free = Attention(sessionID: Self.sid, kind: .permission, title: "Claude needs your permission to use Bash")
        #expect(AttentionSummary(free) == AttentionSummary(tool: nil, body: .text("Claude needs your permission to use Bash")))
    }

    @Test func onlyAnUnanswerableQuestionIsTerminalOnly() {
        #expect(Attention(sessionID: Self.sid, kind: .question, title: "Waiting on a prompt in the terminal").isTerminalOnly)
        #expect(!Attention(sessionID: Self.sid, kind: .question, title: "Anything else?", acceptsText: true).isTerminalOnly)
        #expect(!Attention(sessionID: Self.sid, kind: .error, title: "Crashed").isTerminalOnly)
    }

    /// An idle note raised first no longer hides the card the agent is blocked on.
    @Test func theBlockingItemComesBeforeAnIdleNote() {
        let idle = Attention(id: "i", sessionID: Self.sid, kind: .idle, title: "Waiting for you")
        let ask = Attention(id: "q", sessionID: Self.sid, kind: .question, title: "Which?", options: [])
        #expect(AppModel.blockingFirst([idle, ask])?.id == "q")
        #expect(AppModel.blockingFirst([idle])?.id == "i")
        #expect(AppModel.blockingFirst([]) == nil)
    }

    @Test func theFilledButtonFollowsTheDaemon() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Bash?", options: Self.permissionOptions())
        #expect(AttentionCard.isMain(a.options[0], in: a) && !AttentionCard.isMain(a.options[2], in: a))
        // A risky approval the daemon defaults to Deny.
        let risky = Attention(sessionID: Self.sid, kind: .permission, title: "Allow this agent's browser to open x.com?",
                              options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "", role: .allow),
                                        AttentionOption(id: "deny", label: "Deny", keystrokes: "", isPrimary: true, role: .deny)])
        #expect(AttentionCard.isMain(risky.options[1], in: risky) && !AttentionCard.isMain(risky.options[0], in: risky))
        // A hook card marks none: Allow is the filled one.
        let hook = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Bash?",
                             options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "", role: .allow),
                                       AttentionOption(id: "deny", label: "Deny", keystrokes: "", role: .deny)])
        #expect(AttentionCard.isMain(hook.options[0], in: hook) && !AttentionCard.isMain(hook.options[1], in: hook))
    }

    // MARK: Keys

    @Test func keysPickByRoleAndPlace() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Allow Bash?", detail: "ls", options: Self.permissionOptions())
        #expect(AttentionKeys.key(chars: "\r", modifiers: .command) == .allow)
        #expect(AttentionKeys.key(chars: "\r", modifiers: [.command, .option]) == .allowAlways)
        #expect(AttentionKeys.key(chars: ".", modifiers: .command) == .deny)
        #expect(AttentionKeys.key(chars: "2", modifiers: [.command, .option]) == .option(1))
        // Keys the terminal needs are left alone.
        #expect(AttentionKeys.key(chars: "1", modifiers: []) == nil)
        #expect(AttentionKeys.key(chars: "\r", modifiers: []) == nil)
        #expect(AttentionKeys.key(chars: "1", modifiers: .command) == nil)
        // A card that was clicked has the keyboard: plain digits pick, and the buttons say so.
        #expect(AttentionKeys.plainDigit(chars: "2", modifiers: []) == .option(1))
        #expect(AttentionKeys.plainDigit(chars: "3", modifiers: .numericPad) == .option(2))
        #expect(AttentionKeys.plainDigit(chars: "2", modifiers: .shift) == nil)
        #expect(AttentionKeys.plainDigit(chars: "0", modifiers: []) == nil)
        #expect(AttentionKeys.plainDigit(chars: "y", modifiers: []) == nil)
        let pick = Attention(sessionID: Self.sid, kind: .question, title: "Which?",
                          options: [AttentionOption(id: "a", label: "A", keystrokes: "1"), AttentionOption(id: "b", label: "B", keystrokes: "2")])
        #expect(AttentionKeys.hint(for: pick.options[1], in: pick) == "⌥⌘2")
        #expect(AttentionKeys.hint(for: pick.options[1], in: pick, focused: true) == "2")
        // The reply field is on every question and approval, and says what its text does.
        #expect(AttentionCard.replyPrompt(pick) == "Type into the terminal")
        var typed = pick; typed.acceptsText = true
        #expect(AttentionCard.replyPrompt(typed) == "Or type an answer")
        var deny = a; deny.acceptsText = true
        #expect(AttentionCard.replyPrompt(deny) == "Or deny and say why")
        deny.title = "Approve the plan?"
        #expect(AttentionCard.replyPrompt(deny) == "Or say what to change")
        #expect(AttentionKeys.option(.allow, in: a)?.id == "yes")
        #expect(AttentionKeys.option(.allowAlways, in: a)?.id == "always")
        #expect(AttentionKeys.option(.deny, in: a)?.id == "no")
        #expect(AttentionKeys.option(.option(5), in: a) == nil)
        #expect(AttentionKeys.hint(for: a.options[0], in: a) == "⌘↩")
        #expect(AttentionKeys.hint(for: a.options[1], in: a) == "⌥⌘↩")
        #expect(AttentionKeys.hint(for: a.options[2], in: a) == "⌘.")
        let q = Attention(sessionID: Self.sid, kind: .question, title: "Which?",
                          options: [AttentionOption(id: "a", label: "A", keystrokes: "1"), AttentionOption(id: "b", label: "B", keystrokes: "2")])
        #expect(AttentionKeys.option(.allow, in: q) == nil)
        #expect(AttentionKeys.option(.option(1), in: q)?.id == "b")
        #expect(AttentionKeys.hint(for: q.options[1], in: q) == "⌥⌘2")
    }

    // MARK: One input

    /// Pictures reach Claude Code as pasted paths, escaped the way a terminal drop is.
    @Test func picturesPasteAsEscapedPaths() {
        #expect(TerminalPaste.escaped("/tmp/My Shot (1).png") == #"/tmp/My\ Shot\ \(1\).png"#)
        #expect(TerminalPaste.escaped("/a.png") == "/a.png")
    }

    /// Typing that would go nowhere goes to the terminal, but not while the app's own overlays are up.
    @Test func strayTypingGoesToTheTerminalUnlessAnOverlayIsOpen() {
        let model = AppModel(offline: ())
        #expect(model.terminalTakesStrayTyping)
        model.showPalette = true
        #expect(!model.terminalTakesStrayTyping)
        model.showPalette = false
        model.showLauncher = true
        #expect(!model.terminalTakesStrayTyping)
        model.showLauncher = false
        model.renamingSession = Self.sid
        #expect(!model.terminalTakesStrayTyping)
    }

    // MARK: Transcript

    @Test func transcriptPagesMergeByID() {
        let t0 = Date(timeIntervalSince1970: 1_794_000_000)
        func t(_ id: String, _ text: String, streaming: Bool? = nil) -> ReadableTurn {
            ReadableTurn(id: id, kind: .agent, text: text, at: t0, streaming: streaming)
        }
        let held = [t("a", "1"), t("b", "2"), t("c", "3", streaming: true)]
        // A page from "b" on replaces b, drops the streaming c it no longer lists, and adds d.
        let merged = TranscriptFeed.merged(held, page: [t("b", "2!"), t("d", "4")])
        #expect(merged.map(\.id) == ["a", "b", "d"])
        #expect(merged[1].text == "2!")
        // A page sharing nothing is another conversation.
        #expect(TranscriptFeed.merged(held, page: [t("x", "new")]).map(\.id) == ["x"])
        #expect(TranscriptFeed.merged(held, page: []).map(\.id) == ["a", "b", "c"])
        let feed = TranscriptFeed(.session("s"))
        feed.apply(ReadableTurnsPage(available: true, turns: held, cursor: "c", hasEarlier: true), first: true)
        #expect(feed.turns.count == 3 && feed.hasEarlier && feed.available == true)
        feed.apply(.unavailable("No transcript"))
        #expect(feed.turns.isEmpty && feed.reason == "No transcript")
    }

    // MARK: Settings

    @Test func readerAndMessageBoxSettingsGo() throws {
        let defaults = try #require(UserDefaults(suiteName: "LegacyDefaults-\(UUID().uuidString)"))
        defaults.set(true, forKey: "showComposer")
        defaults.set(["s1": "half a message"], forKey: "composerDrafts")
        defaults.set(true, forKey: "composerResetToHidden")
        defaults.set(true, forKey: "readerSerif")
        defaults.set(Data(), forKey: "readerLastViewed")
        defaults.set(true, forKey: "showChangesView")
        LegacyDefaults.migrate(defaults)
        for key in LegacyDefaults.readerKeys + LegacyDefaults.messageBoxKeys { #expect(defaults.object(forKey: key) == nil) }
        // Settings that still exist stay.
        #expect(defaults.bool(forKey: "showChangesView"))
    }

    @Test func panesAreTheTerminalUnlessChangesWasPicked() {
        let model = AppModel(offline: ())
        let s = OverviewFixtures.session("p1", OverviewFixtures.bible, "x", .working)
        #expect(model.pane(for: s) == .terminal)
        model.sessionPanes[s.id] = .changes
        #expect(model.pane(for: s) == .changes)
        model.viewingSubagent[s.id] = "sub"
        model.openTerminal(s.id)
        #expect(model.pane(for: s) == .terminal && model.viewingSubagent[s.id] == nil)
    }
}

/// The agent's window at 1440 x 900, dark: a terminal with nothing asked, a Bash permission, an Edit
/// with its diff, and a question with three options. Nothing sits under the terminal: it is the one
/// place to type.
/// Writes `win-agent-*.png` only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct TerminalFirstSnapshots {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots
    static let sid: SessionID = "b-reader"

    static func named(_ state: SessionState) -> (AppModel) -> Void {
        { m in
            guard var s = m.store.session(sid) else { return }
            s.title = "share-sheet"
            s.state = state
            m.store.apply(.sessionUpserted(s))
            m.rebuildRows()
        }
    }

    static let bash = Attention(id: "b-bash", sessionID: sid, kind: .permission, title: "Allow Bash?",
                                detail: "xcodebuild test -scheme Bible -only-testing:BibleShareTests -destination 'platform=iOS Simulator,name=iPhone 17 Pro'",
                                options: TerminalFirstTests.permissionOptions(), createdAt: F.ago(0.5))

    static let edit = Attention(id: "b-edit", sessionID: sid, kind: .permission, title: "Allow Edit?",
                                detail: """
                                    Bible/Share/ShareSheet.swift
                                    @@ -52,7 +52,9 @@ struct ShareSheet: View {
                                         var body: some View {
                                    -        VStack(spacing: 24) {
                                    +        VStack(spacing: compact ? 12 : 24) {
                                                 VerseCard(verse: verse)
                                    -                .frame(height: 420)
                                    +                .frame(maxHeight: compact ? 300 : 420)
                                    +                .layoutPriority(1)
                                                 ShareButtons(verse: verse)
                                    """,
                                options: TerminalFirstTests.permissionOptions(), createdAt: F.ago(1))

    static let ask = Attention(id: "b-ask", sessionID: sid, kind: .question,
                               title: "The share sheet clips on the iPhone SE. Which fix should I make?",
                               detail: "Question 1 of 1",
                               options: [AttentionOption(id: "s0", label: "Shrink the card on short screens", keystrokes: "", isPrimary: true),
                                         AttentionOption(id: "s1", label: "Make the sheet scroll", keystrokes: ""),
                                         AttentionOption(id: "s2", label: "Move the buttons into the toolbar", keystrokes: "")],
                               acceptsText: true, createdAt: F.ago(2))

    private func shoot(_ name: String, attention: [Attention] = [], state: SessionState = .needsInput,
                       setup: @escaping (AppModel) -> Void = { _ in }) async throws {
        let h = await W.host(.project(F.bible.id), width: 1440, height: 900, agent: Self.sid, attention: attention) { m in
            Self.named(state)(m)
            setup(m)
        }
        await UIPump.pump(0.5)
        try await W.shoot(h, "agent-" + name)
    }

    @Test func agentStates() async throws {
        guard W.dir != nil else { return }
        try await shoot("terminal", state: .working)
        try await shoot("bash-permission", attention: [Self.bash])
        try await shoot("edit-diff", attention: [Self.edit])
        try await shoot("question", attention: [Self.ask])
    }
}
