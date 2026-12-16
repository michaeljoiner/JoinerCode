import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Screens captured from the real CLIs on 2026-11-01 (see ScreenPrompts.swift).
@Suite struct ScreenPromptTests {
    @Test func promptIdentityIncludesTheCommandAndQuestionStepButIgnoresCursorMotion() {
        var prompt = ScreenPrompt(kind: .permission, title: "Run this command?", detail: "touch x",
                                  options: [.init(label: "Yes", keys: ["\r"]), .init(label: "No", keys: ["n"])])
        let original = prompt.signature
        prompt.options[0].keys = ["\u{1b}[A", "\r"]
        #expect(prompt.signature == original)
        prompt.detail = "touch y"
        #expect(prompt.signature != original)
        prompt.detail = "touch x"
        prompt.step = 2
        #expect(prompt.signature != original)
    }

    static func lines(_ s: String) -> [String] { s.components(separatedBy: "\n") }

    @Test func claudePermissionDialog() throws {
        let screen = """
        ⏺ Fetching HTTP headers from example.com and showing the status line
        ────────────────────────────────────────────────────────────
         Bash command
         Fetch HTTP headers from example.com and show the status line
        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
         curl -sI https://example.com | head -1
        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
         This command requires approval
         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don’t ask again for: curl -sI https://example.com
           3. Yes, and switch to auto mode · auto mode handles these prompts for you
           4. No
         Esc to cancel · Tab to amend
        """
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen)))
        #expect(p.kind == .permission && p.title == "Do you want to proceed?")
        #expect(p.options.map(\.keys) == [["1"], ["2"], ["3"], ["4"]])
        #expect(p.options.last?.label == "No")
        #expect(p.detail?.contains("curl -sI https://example.com | head -1") == true)
    }

    @Test func claudeQuestionTabsAndMultiSelect() throws {
        let screen = """
        ←  ☒ Color  ☐ Sizes  ☐ Pet  ✔ Submit  →
        Pick sizes
        ❯ 1. [✔] Small
                 Small
          2. [ ] Medium
                 Medium
          3. [✔] Large
                 Large
          4. [ ] Type something
             Next
        ────────────────────────────
          5. Chat about this
        Enter to select · Tab/Arrow keys to navigate · Esc to cancel
        """
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen)))
        #expect(p.title == "Pick sizes" && p.multiSelect && p.steps == 3)
        #expect(p.options.map(\.label) == ["Small", "Medium", "Large", "Next"])
        #expect(p.options.map(\.checked) == [true, false, true, nil])
        #expect(p.keys(forText: "XL") == ["\u{1b}[B", "\u{1b}[B", "\u{1b}[B", "XL", "\t", "\r"])
    }

    @Test func claudeSingleQuestionAndReview() throws {
        let q = """
         ☐ Fruit
        Pick a fruit
        ❯ 1. Apple
             Apple
          2. Pear
             Pear
          3. Type something.
        ────────────────
          4. Chat about this
        Enter to select · ↑/↓ to navigate · Esc to cancel
        """
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(q)))
        #expect(p.title == "Pick a fruit" && !p.multiSelect && p.options.map(\.keys) == [["1"], ["2"]])
        #expect(p.keys(forText: "Kiwi") == ["3", "Kiwi", "\r"])

        let review = """
        ←  ☒ Toppings  ✔ Submit  →
        Review your answers
         ● Pick toppings
           → Cheese, Olive
        Ready to submit your answers?
        ❯ 1. Submit answers
          2. Cancel
        """
        let r = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(review)))
        #expect(r.title == "Submit your answers?" && r.options.map(\.label) == ["Submit answers", "Cancel"])
    }

    @Test func codexApprovalUsesItsShortcuts() throws {
        let screen = """
        • Running touch made.txt
          Would you like to run the following command?
          Environment: local
          Reason: May I run `touch made.txt` to create the requested file?
          $ touch made.txt
        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for commands that start with `touch made.txt` (p)
          3. No, and tell Codex what to do differently (esc)
          Press enter to confirm or esc to cancel
        """
        let p = try #require(ScreenPromptReader.read(harness: "codex", lines: Self.lines(screen)))
        #expect(p.kind == .permission && p.title == "Would you like to run the following command?")
        #expect(p.detail?.contains("$ touch made.txt") == true)
        #expect(p.options.map(\.label) == ["Yes, proceed", "Yes, and don't ask again for commands that start with `touch made.txt`",
                                           "No, and tell Codex what to do differently"])
        #expect(p.options.map(\.keys) == [["y"], ["p"], ["\u{1b}"]])
    }

    @Test func codexQuestion() throws {
        let screen = """
          Question 1/2 (2 unanswered)
          Pick a color
          › 1. Red                Choose Red.
            2. Blue               Choose Blue.
            3. None of the above  Optionally, add details in notes (tab)
          tab to add notes | enter to submit answer | ←/→ to navigate questions | esc to interrupt
        """
        let p = try #require(ScreenPromptReader.read(harness: "codex", lines: Self.lines(screen)))
        #expect(p.title == "Pick a color" && p.step == 1 && p.steps == 2)
        #expect(p.options.map(\.label) == ["Red", "Blue"] && p.options[0].detail == "Choose Red.")
        #expect(p.keys(forText: "Green") == ["\u{1b}[B", "\u{1b}[B", "\t", "Green", "\r"])
    }

    @Test func antigravityQuestions() throws {
        let single = """
        Question 1/2: Pick a color
        > 1. Red
          2. Blue
          3. Write-in...
          ↑/↓ Navigate · → Next · enter Select · esc Skip
        """
        let p = try #require(ScreenPromptReader.read(harness: "agy", lines: Self.lines(single)))
        #expect(p.title == "Pick a color" && p.options.map(\.keys) == [["1"], ["2"]] && p.steps == 2)
        #expect(p.keys(forText: "Green") == ["3", "Green", "\r"])

        let multi = """
        Question 2/2: Pick sizes
        > 1. [ ] Small
          2. [ ] Medium
          3. [ ] Large
          4. Write-in...
          ↑/↓ Navigate · ← Back · space Toggle · enter Submit All · esc Skip
        """
        let m = try #require(ScreenPromptReader.read(harness: "agy", lines: Self.lines(multi)))
        #expect(m.multiSelect && m.options.map(\.label) == ["Small", "Medium", "Large", "Submit"])
        #expect(m.options[2].keys == ["\u{1b}[B", "\u{1b}[B", " "] && m.options[3].keys == ["\r"])
    }

    /// Claude Code 2.1.326's `--add-dir` trust question at startup: no numbers, the cursor on "No, exit".
    static let addDirDialog = """
    ⏺ Looking at the screenshot you attached.
    ────────────────────────────────────────────────────────────
     Adding a new directory:

     /Users/me/Library/Application Support/JoinerCode/attachments

     This session hasn't worked here before. Is this a directory you created or one you trust?

     Claude Code'll be able to read, edit, and execute files here. Its skills, commands, and agents load and can run commands.

     Security guide

     ❯ No, exit
       Yes, add it

     Enter to confirm · Esc to cancel
    """

    @Test func claudeAddDirTrustDialog() throws {
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(Self.addDirDialog)))
        #expect(p.kind == .question)
        #expect(p.title == "Adding a new directory")
        #expect(p.options.map(\.label) == ["No, exit", "Yes, add it"])
        // The cursor sits on the first row: Return picks it, Down then Return picks the second.
        #expect(p.options.map(\.keys) == [["\r"], ["\u{1b}[B", "\r"]])
        let detail = try #require(p.detail)
        #expect(detail.hasPrefix("/Users/me/Library/Application Support/JoinerCode/attachments\n"))
        #expect(detail.contains("Is this a directory you created or one you trust?"))
        #expect(!detail.contains("screenshot"))
        #expect(!ScreenPromptReader.isWorkspaceTrust(p))
    }

    /// The prompt as it was reported (no rule above it), with the cursor moved to the second row.
    @Test func addDirDialogAsReportedWithTheCursorMoved() throws {
        let screen = """
          Adding a new directory:
          /Users/owner/Library/Application Support/JoinerCode/attachments
          This session hasn't worked here before. Is this a directory you created or one you trust?
          ...

            No, exit
          ❯ Yes, add it

          Enter to confirm · Esc to cancel
        """
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen)))
        #expect(p.title == "Adding a new directory")
        #expect(p.options.map(\.label) == ["No, exit", "Yes, add it"])
        #expect(p.options.map(\.keys) == [["\u{1b}[A", "\r"], ["\r"]])
        // Any harness reads the same shape.
        #expect(ScreenPromptReader.read(harness: "pi", lines: Self.lines(screen))?.options.count == 2)
    }

    /// A numbered choice menu with Claude's key hint: digits pick, the title is the line above.
    @Test func numberedChoiceMenu() throws {
        let screen = """
         Select model
         Switch between Claude models for this and future sessions.

         ❯ 1. Default (recommended)   Opus for up to 50% of usage limits
           2. Sonnet                  Everyday tasks
           3. Haiku                   Quick answers

         Enter to confirm · Esc to exit
        """
        let p = try #require(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen)))
        #expect(p.kind == .question)
        #expect(p.title == "Switch between Claude models for this and future sessions.")
        #expect(p.options.map(\.label) == ["Default (recommended)", "Sonnet", "Haiku"])
        #expect(p.options.map(\.keys) == [["1"], ["2"], ["3"]])
        #expect(p.options.first?.detail == "Opus for up to 50% of usage limits")
    }

    /// Claude's own folder trust question is left to StatusTrust.swift's card.
    @Test func workspaceTrustIsRecognised() throws {
        let screen = " Quick safety check: Is this a project you created or one you trust?\n\n ❯ No, exit\n   Yes, I trust this folder\n\n Enter to confirm · Esc to cancel"
        #expect(ScreenPromptReader.isWorkspaceTrust(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen))))
    }

    /// A dialog waiting at its key hint with nothing a reader can pick still counts as waiting.
    @Test func keyHintWithoutReadableChoicesIsStillWaiting() {
        let screen = " Name this session\n\n > my-session_\n\n Enter to confirm · Esc to cancel"
        #expect(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen)) == nil)
        #expect(ScreenPromptReader.waitsOnPrompt(Self.lines(screen)))
        #expect(!ScreenPromptReader.waitsOnPrompt(["⏺ Done.", "", "❯ ", "  ? for shortcuts"]))
        // A hint far above the bottom is old output, not a waiting dialog.
        #expect(!ScreenPromptReader.waitsOnPrompt(["Enter to confirm · Esc to cancel"] + Array(repeating: "line", count: 10)))
    }

    /// Antigravity 1.5.12's folder trust question (JoinerCode transcript, Nov 19). Digits picked "No, exit".
    static let agyTrust = """
    Accessing workspace:

    /Users/me/Websites/tennis/.joiner/worktrees/antigravity-c8fb

    Do you trust the contents of this project?

    Antigravity CLI requires permission to read, edit, and execute files here.

    > Yes, I trust this folder
      No, exit

      ↑/↓ Navigate · enter Confirm                          auto · Gemini 4 Neon · medium
    """

    @Test func antigravityTrustTakesArrowsAndReturn() throws {
        let p = try #require(ScreenPromptReader.read(harness: "agy", lines: Self.lines(Self.agyTrust)))
        #expect(p.kind == .permission && p.title == "Do you trust the contents of this project?")
        #expect(p.options.map(\.label) == ["Yes, I trust this folder", "No, exit"])
        #expect(p.options.map(\.keys) == [["\r"], ["\u{1b}[B", "\r"]])
        #expect(p.options.map { $0.role(in: p.kind) } == [.allow, .deny])
        #expect(p.detail?.contains("antigravity-c8fb") == true)

        let moved = Self.agyTrust.replacingOccurrences(of: "> Yes, I trust this folder\n  No, exit",
                                                       with: "  Yes, I trust this folder\n> No, exit")
        let q = try #require(ScreenPromptReader.read(harness: "agy", lines: Self.lines(moved)))
        #expect(q.options.map(\.keys) == [["\u{1b}[A", "\r"], ["\r"]])
    }

    /// Antigravity's status bar says "esc to cancel" the whole time it works: not a dialog.
    @Test func antigravityWorkingIsNotWaiting() {
        let working = """
        ● Edited 1 file (InputSwipeTests.swift)
        ○ Editing 1 file (InputFingerTests.swift) (ctrl+o to expand)
        ⣾ Editing files...
        ────────────────────────────────────────
        >
        ────────────────────────────────────────
        esc to cancel                           auto · Gemini 4 Neon · medium
        """
        #expect(!ScreenPromptReader.waitsOnPrompt(Self.lines(working), harness: "agy"))
        #expect(ScreenPromptReader.read(harness: "agy", lines: Self.lines(working)) == nil)
        #expect(ScreenPromptReader.waitsOnPrompt(Self.lines(Self.agyTrust), harness: "agy"))
        // The slash-command list is the person typing.
        let slash = "> /add-dir             Add a directory to the workspace\n  /agents     List agents\n\n  ↑/↓ Navigate · enter Select · tab Complete"
        #expect(!ScreenPromptReader.waitsOnPrompt(Self.lines(slash), harness: "agy"))
        #expect(ScreenPromptReader.read(harness: "agy", lines: Self.lines(slash)) == nil)
    }

    @Test func plainTextIsNotAPrompt() {
        let screen = """
        ⏺ Here are the steps:
          1. Build the app
          2. Run the tests
        ❯
        """
        #expect(ScreenPromptReader.read(harness: "claude", lines: Self.lines(screen)) == nil)
        #expect(ScreenPromptReader.read(harness: "codex", lines: ["› Ask Codex to do anything"]) == nil)
    }

    @Test func signatureDistinguishesDetailStepsAndCheckedState() throws {
        let base = ScreenPrompt(
            kind: .permission, title: "Run command?", detail: "rm -rf build",
            options: [ScreenPrompt.Option(label: "Allow", keys: ["1"], isPrimary: true),
                      ScreenPrompt.Option(label: "Deny", keys: ["2"])],
            step: 1, steps: 2)
        var diffDetail = base; diffDetail.detail = "git push --force"
        var diffStep = base; diffStep.step = 2
        var multi = base; multi.multiSelect = true
        multi.options[0].checked = false
        var multiChecked = multi
        multiChecked.options[0].checked = true
        #expect(base.signature != diffDetail.signature)
        #expect(base.signature != diffStep.signature)
        #expect(multi.signature != multiChecked.signature)
    }
}

/// The daemon reading real PTY output: a menu gets a card, the answer types the screen's key, and a
/// card whose menu went away is cleared.
@Suite(.serialized) struct PromptSyncDaemonTests {
    static let approval = #"printf 'Would you like to run the following command?\r\n  $ touch x\r\n\342\200\272 1. Yes, proceed (y)\r\n  2. No, and tell Codex what to do differently (esc)\r\n'"#

    @Test func codexApprovalGetsACardAndItsShortcut() throws {
        let script = Self.approval + #"; stty -icanon -echo; k=$(dd bs=1 count=1 2>/dev/null); printf '\r\nGOT[%s]\r\n' "$k"; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == s.id { raised = a; return true }; return false }
        let a = try #require(raised)
        #expect(a.kind == .permission)
        #expect(a.title == "Would you like to run the following command?")
        #expect(a.options.map(\.label) == ["Yes, proceed", "No, and tell Codex what to do differently"])

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "yes")
        let reply = ctl.waitEvent { if case .reply("yes", _, _, _) = $0 { return true }; return false }
        guard case .reply(_, let ok, _, _)? = reply else { Issue.record("no reply"); return }
        #expect(ok)
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("GOT[") }
        #expect(String(decoding: out, as: UTF8.self).contains("GOT[y]"))
    }

    /// Claude's `--add-dir` question (no numbers, cursor on "No, exit") as printed by the CLI.
    static let addDir = #"printf ' Adding a new directory:\r\n\r\n /tmp/attachments\r\n\r\n This session has not worked here before. Is this a directory you created or one you trust?\r\n\r\n \342\235\257 No, exit\r\n   Yes, add it\r\n\r\n Enter to confirm \302\267 Esc to cancel\r\n'"#

    /// Antigravity reports "Trust this folder?" over OSC 7501 and draws its own menu. The card takes the
    /// menu's choices, and Trust types Return on the selected "Yes" (Nov 19: digits picked "No, exit").
    @Test func antigravityTrustCardTypesTheMenuKeys() throws {
        let trust = Data("Trust this folder?".utf8).base64EncodedString()
        let script = #"printf '\033]7501;state=blocked:kind=permission:msg="# + trust + #"\007'; "#
            + #"printf 'Accessing workspace:\r\n\r\n/tmp/wt\r\n\r\nDo you trust the contents of this project?\r\n\r\n"#
            + #"Antigravity CLI requires permission to read, edit, and execute files here.\r\n\r\n"#
            + #"> Yes, I trust this folder\r\n  No, exit\r\n\r\n  \342\206\221/\342\206\223 Navigate \302\267 enter Confirm\r\n'; "#
            + #"stty -icanon -echo -icrnl; k=$(dd bs=1 count=1 2>/dev/null); printf "GOT[%s]" "$k" | tr "\r" "R"; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "agy"))
        var card: Attention?
        _ = ctl.waitEvent {
            if case .attentionRaised(let a) = $0, a.sessionID == s.id, !a.options.isEmpty { card = a; return true }
            return false
        }
        let a = try #require(card)
        #expect(a.kind == .permission && a.title == "Do you trust the contents of this project?")
        #expect(a.options.map(\.label) == ["Yes, I trust this folder", "No, exit"])

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "trust")
        let reply = ctl.waitEvent { if case .reply("trust", _, _, _) = $0 { return true }; return false }
        guard case .reply(_, let ok, _, _)? = reply else { Issue.record("no reply"); return }
        #expect(ok)
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("GOT[") }
        #expect(String(decoding: out, as: UTF8.self).contains("GOT[R]"))
    }

    @Test func addDirQuestionGetsACardAndTheAnswerMovesTheCursor() throws {
        let script = Self.addDir + #"; stty -icanon -echo; k=$(dd bs=1 count=4 2>/dev/null); printf '\r\nGOT[%s]\r\n' "$k" | tr '\033' 'E'; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == s.id { raised = a; return true }; return false }
        let a = try #require(raised)
        // Not mistaken for the folder trust question, whose card types different keys.
        #expect(a.title == "Adding a new directory")
        #expect(a.options.map(\.label) == ["No, exit", "Yes, add it"])

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s1", text: nil), id: "add")
        let reply = ctl.waitEvent { if case .reply("add", _, _, _) = $0 { return true }; return false }
        guard case .reply(_, let ok, _, _)? = reply else { Issue.record("no reply"); return }
        #expect(ok)
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("GOT[") }
        #expect(String(decoding: out, as: UTF8.self).contains("GOT[E[B"))
    }

    /// A dialog whose choices no reader makes out still gets a card, which goes when the dialog does,
    /// and which can't be answered with a stray Return.
    @Test func unreadableDialogGetsAWaitingCard() throws {
        let script = #"printf ' Name this session\r\n\r\n > draft_\r\n\r\n Enter to confirm \302\267 Esc to cancel\r\n'; sleep 1.5; printf '\033[2J\033[H> \r\n'; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == s.id { raised = a; return true }; return false }
        let a = try #require(raised)
        #expect(a.title == Daemon.terminalWaitTitle)
        #expect(a.options.isEmpty && !a.acceptsText)

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: nil, text: nil), id: "bare")
        let reply = ctl.waitEvent { if case .reply("bare", _, _, _) = $0 { return true }; return false }
        guard case .reply(_, let ok, _, _)? = reply else { Issue.record("no reply"); return }
        #expect(!ok)

        var gone = false
        _ = ctl.waitEvent(timeout: 6) { if case .attentionResolved(let id, _) = $0, id == a.id { gone = true; return true }; return false }
        #expect(gone)
    }

    // MARK: Answers that don't land

    private func nextCard(_ ctl: TestClient, _ sid: SessionID, not old: AttentionID? = nil, timeout: TimeInterval = 5) -> Attention? {
        var raised: Attention?
        _ = ctl.waitEvent(timeout: timeout) {
            if case .attentionRaised(let a) = $0, a.sessionID == sid, a.id != old { raised = a; return true }
            return false
        }
        return raised
    }

    private func ok(_ ctl: TestClient, _ id: String) -> Bool? {
        var out: Bool?
        _ = ctl.waitEvent { if case .reply(let r, let ok, _, _) = $0, r == id { out = ok; return true }; return false }
        return out
    }

    /// The keys vanish (nothing reads them, nothing is drawn): they are typed once more, and when the
    /// menu still hasn't moved the agent gets the terminal card. Before, the card went, the session
    /// showed "working" and the menu sat there.
    @Test func keysThatAreLostAreTypedAgainThenTheTerminalCardSaysSo() throws {
        let script = "stty -echo; " + Self.approval + "; sleep 30"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        let a = try #require(nextCard(ctl, s.id))
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "yes")
        #expect(ok(ctl, "yes") == true)
        let wait = try #require(nextCard(ctl, s.id, not: a.id, timeout: 8))
        #expect(wait.title == Daemon.terminalWaitTitle && wait.options.isEmpty)
        #expect(wait.detail?.contains("typed your answer twice") == true)
        d.queue.sync {}
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)
        #expect(d.queue.sync { d.promptSync[s.id]?.pending == nil })
        // The card stays the terminal's while that menu is up, even when the screen is read again.
        d.queue.sync { d.syncPrompt(s.id) }
        #expect(d.queue.sync { d.attention[wait.id]?.title } == Daemon.terminalWaitTitle)
    }

    /// The keys were taken (the terminal echoed them) and the same menu is still up: it may be the
    /// agent asking again, so nothing is typed a second time. The menu gets a card again.
    @Test func aMenuStillUpAfterItsKeysWereTakenGetsACardAgain() throws {
        let script = Self.approval + "; sleep 30"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        let a = try #require(nextCard(ctl, s.id))
        let before = d.queue.sync { d.live[s.id]?.ring.count ?? 0 }
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "yes")
        #expect(ok(ctl, "yes") == true)
        let again = try #require(nextCard(ctl, s.id, not: a.id, timeout: 8))
        #expect(again.kind == .permission && again.options.count == 2)
        // One "y" was echoed by the terminal, not two.
        #expect(d.queue.sync { d.live[s.id]?.ring.count ?? 0 } == before + 1)
    }

    /// A card for a menu no reader can make out any more has nothing to type. Clicking it used to
    /// resolve it, write no bytes and report success.
    @Test func anAnswerWithNothingToTypeIsRefusedAndAsksForTheTerminal() throws {
        let script = Self.approval + #"; sleep 1.2; printf '\033[2J\033[H  1. Yes\r\n  2. No\r\n'; sleep 30"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        let a = try #require(nextCard(ctl, s.id))
        Thread.sleep(forTimeInterval: 2)   // the menu on screen is now one with no cursor
        d.queue.sync {}
        #expect(d.queue.sync { d.attention[a.id] != nil })
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "yes")
        #expect(ok(ctl, "yes") == false)
        let now = try #require(d.queue.sync { d.attention[a.id] }, "the card must not go as if it were answered")
        #expect(now.title == Daemon.terminalWaitTitle && now.options.isEmpty && now.version == a.version + 1)
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)
    }

    /// The person typed in the terminal just before the menu came up. The menu draws nothing more, so
    /// no output brings another read: the card must still come once the typing has been quiet.
    @Test func aMenuShownRightAfterTypingStillGetsItsCard() throws {
        let script = "sleep 0.5; " + Self.approval + "; sleep 30"
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        d.queue.sync { d.live[s.id]?.lastTypedAt = Date() }
        #expect(nextCard(ctl, s.id, timeout: 2.5) == nil, "a menu seen while the person types is theirs")
        let a = try #require(nextCard(ctl, s.id, timeout: 4), "no card after the typing went quiet")
        #expect(a.kind == .permission && a.options.count == 2)
    }

    @Test func aCardGoesWhenItsMenuIsAnsweredElsewhere() throws {
        // The menu shows, then the screen clears as if someone answered it in the terminal.
        let script = Self.approval + #"; sleep 1; printf '\033[2J\033[H> \r\n'; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == s.id { raised = a; return true }; return false }
        let a = try #require(raised)
        var gone = false
        _ = ctl.waitEvent(timeout: 6) { if case .attentionResolved(let id, _) = $0, id == a.id { gone = true; return true }; return false }
        #expect(gone)
    }

    @Test func staleAttentionVersionIsRejectedWithoutTyping() throws {
        let script = Self.approval + #"; stty -icanon -echo; k=$(dd bs=1 count=1 2>/dev/null); printf '\r\nGOT[%s]\r\n' "$k"; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "codex"))
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == s.id { raised = a; return true }; return false }
        let a = try #require(raised)

        ctl.send(.answer(attentionID: a.id, version: a.version + 1, optionID: "s0", text: nil), id: "stale")
        let reply = ctl.waitEvent { if case .reply("stale", _, _, _) = $0 { return true }; return false }
        guard case .reply(_, let ok, let err, _)? = reply else { Issue.record("no reply"); return }
        #expect(!ok)
        #expect(err?.contains("stale") == true)
    }
}
