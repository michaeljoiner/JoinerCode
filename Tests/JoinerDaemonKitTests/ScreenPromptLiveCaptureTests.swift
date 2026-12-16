import Testing
import Foundation
@testable import JoinerDaemonKit

/// Diagnostic for task #68: whole screens captured through a PTY (tmux, 110x42) from the installed
/// CLIs on 2026-12-05, Claude Code 2.1.337 and Codex 0.174.0, fed to the screen reader unchanged.
/// Screens the reader can't answer today are marked as known issues; the fix (#69) removes the marks.
@Suite struct ScreenPromptLiveCaptureTests {
    static func read(_ harness: String, _ screen: String) -> ScreenPrompt? {
        ScreenPromptReader.read(harness: harness, lines: screen.components(separatedBy: "\n"))
    }

    static let claude_ask_q1 = #"""

 ▐▛███▛█   Claude Code v2.1.337
▝▜██████▀  Haiku 5.5 · Claude Team
 ▝▝   ▝▝   /tmp/proj · /rc

  ⎿  SessionStart:startup says: ▶  SEAT 4  ·  user@example.com

❯ Call the AskUserQuestion tool once with exactly two questions. Q1 (single select, header Color): Which
  color do you want for the header bar of the app? options Red, Green, Blue each with a one-sentence
  description. Q2 (multiSelect true, header Sizes): Which sizes should we support? options Small, Medium,
  Large. Do nothing else first.















──────────────────────────────────────────────────────────────────────────────────────────────────────────────
←  ☐ Color  ☐ Sizes  ✔ Submit  →

Which color do you want for the header bar of the app?

❯ 1. Red
     A bold, high-energy header that draws the eye right away.
  2. Green
     A calm, natural header that reads as fresh and approachable.
  3. Blue
     A classic, neutral header that suits most professional apps.
  4. Type something.
──────────────────────────────────────────────────────────────────────────────────────────────────────────────
  5. Chat about this

Enter to select · Tab/Arrow keys to navigate · Esc to cancel
"""#

    static let claude_ask_q2_multi = #"""

 ▐▛███▛█   Claude Code v2.1.337
▝▜██████▀  Haiku 5.5 · Claude Team
 ▝▝   ▝▝   /tmp/proj · /rc

  ⎿  SessionStart:startup says: ▶  SEAT 4  ·  user@example.com

❯ Call the AskUserQuestion tool once with exactly two questions. Q1 (single select, header Color): Which
  color do you want for the header bar of the app? options Red, Green, Blue each with a one-sentence
  description. Q2 (multiSelect true, header Sizes): Which sizes should we support? options Small, Medium,
  Large. Do nothing else first.














──────────────────────────────────────────────────────────────────────────────────────────────────────────────
←  ☒ Color  ☐ Sizes  ✔ Submit  →

Which sizes should we support?

❯ 1. [ ] Small
         Compact layout for tight spaces or phone-first use.
  2. [ ] Medium
         A balanced default that fits most screens.
  3. [ ] Large
         Roomy layout for larger displays and easier reading.
  4. [ ] Type something
     Submit
──────────────────────────────────────────────────────────────────────────────────────────────────────────────
  5. Chat about this

Enter to select · Tab/Arrow keys to navigate · Esc to cancel
"""#

    static let claude_ask_q2_ticked = #"""

 ▐▛███▛█   Claude Code v2.1.337
▝▜██████▀  Haiku 5.5 · Claude Team
 ▝▝   ▝▝   /tmp/proj · /rc

  ⎿  SessionStart:startup says: ▶  SEAT 4  ·  user@example.com

❯ Call the AskUserQuestion tool once with exactly two questions. Q1 (single select, header Color): Which
  color do you want for the header bar of the app? options Red, Green, Blue each with a one-sentence
  description. Q2 (multiSelect true, header Sizes): Which sizes should we support? options Small, Medium,
  Large. Do nothing else first.














──────────────────────────────────────────────────────────────────────────────────────────────────────────────
←  ☒ Color  ☒ Sizes  ✔ Submit  →

Which sizes should we support?

  1. [✔] Small
         Compact layout for tight spaces or phone-first use.
  2. [ ] Medium
         A balanced default that fits most screens.
❯ 3. [✔] Large
         Roomy layout for larger displays and easier reading.
  4. [ ] Type something
     Submit
──────────────────────────────────────────────────────────────────────────────────────────────────────────────
  5. Chat about this

Enter to select · Tab/Arrow keys to navigate · Esc to cancel
"""#

    static let claude_ask_review = #"""

 ▐▛███▛█   Claude Code v2.1.337
▝▜██████▀  Haiku 5.5 · Claude Team
 ▝▝   ▝▝   /tmp/proj · /rc

  ⎿  SessionStart:startup says: ▶  SEAT 4  ·  user@example.com

❯ Call the AskUserQuestion tool once with exactly two questions. Q1 (single select, header Color): Which
  color do you want for the header bar of the app? options Red, Green, Blue each with a one-sentence
  description. Q2 (multiSelect true, header Sizes): Which sizes should we support? options Small, Medium,
  Large. Do nothing else first.















──────────────────────────────────────────────────────────────────────────────────────────────────────────────
←  ☒ Color  ☒ Sizes  ✔ Submit  →

Review your answers

 ● Which color do you want for the header bar of the app?
   → Red
 ● Which sizes should we support?
   → Small, Large

❯ 1. Submit answers
  2. Cancel
"""#

    static let claude_perm_bash = #"""

 ▐▛███▛█   Claude Code v2.1.337
▝▜██████▀  Haiku 5.5 · Claude Team
 ▝▝   ▝▝   /tmp/proj · /rc

  ⎿  SessionStart:startup says: ▶  SEAT 4  ·  user@example.com

❯ Run the shell command: curl -s https://example.com -o page.html

  Downloading example.com homepage to page.html
  ⎿  $ curl -s https://example.com -o page.html
















──────────────────────────────────────────────────────────────────────────────────────────────────────────────
 Bash command
 Download example.com homepage to page.html

╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
 curl -s https://example.com -o page.html
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌

 Do you want to proceed?
 ❯ 1. Yes
   2. Yes, and don’t ask again for: curl *
   3. Yes, and switch to auto mode · auto mode handles these prompts for you
   4. No

 Esc to cancel · Tab to amend · ctrl+x r to report unwanted prompt
"""#

    static let claude_plan_1 = #"""

  ⎿  /plan to preview
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔

  ──────────────────────────────────────────────────────────────────────────────────────────────────────────
   Ready to code?
   Here is Claude's plan:

  ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
   Plan: Add a README

   Context

   The project has no README. Add a short one so newcomers know what the project is and how to use it.

   Steps

   1. Draft README.md at the repo root: project title, one-paragraph description, and basic usage notes.
   2. Review the draft with the user, adjust wording, then commit it if they ask.
  ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌













  ──────────────────────────────────────────────────────────────────────────────────────────────────────────
   Would you like to proceed?

   ❯ 1. Yes, and use auto mode
     2. Yes, manually approve edits
     3. Tell Claude what to change
        shift+tab to approve with this feedback

   ctrl+g to edit in Vim · ~/.claude-4/plans/generic-waddling-shell.md
"""#

    static let codex_start = #"""

  Folder access
  /tmp/proj

  Trust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder
  settings can run code automatically, even without a model request. Continue only if you trust these files.
  Your trust decision will be saved.

› 1. Trust and continue
  2. Back to Agent Command Center

  enter continue · esc back · ⌃c quit
"""#


    @Test func claudeQuestionFirstTab() throws {
        let p = try #require(Self.read("claude", Self.claude_ask_q1))
        #expect(p.kind == .question && p.title == "Which color do you want for the header bar of the app?")
        #expect(p.options.map(\.label) == ["Red", "Green", "Blue"])
        #expect(p.textBefore == ["4"])
        // A blank line sits between the tab bar and the question.
        #expect(p.steps == 2)
    }

    @Test func claudeQuestionMultiSelect() throws {
        let p = try #require(Self.read("claude", Self.claude_ask_q2_multi))
        #expect(p.multiSelect && p.options.filter { !$0.isDone }.map(\.label) == ["Small", "Medium", "Large"])
        #expect(p.steps == 2)
        let ticked = try #require(Self.read("claude", Self.claude_ask_q2_ticked))
        #expect(ticked.options.map(\.checked) == [true, false, true, nil])
        // The same question, but an answer has to mean the boxes as they are now.
        #expect(ticked.title == p.title && ticked.signature != p.signature)
    }

    /// "Review your answers" with "1. Submit answers / 2. Cancel" and no key hint under it. Unread, a
    /// multi-question flow answered with keys stopped here with no card.
    @Test func claudeReviewScreen() throws {
        let p = try #require(Self.read("claude", Self.claude_ask_review))
        #expect(p.kind == .question && p.title == "Submit your answers?")
        #expect(p.options.map(\.label) == ["Submit answers", "Cancel"])
        // Return on the cursor's row, one arrow down for the other.
        #expect(p.options.map(\.keys) == [["\r"], ["\u{1b}[B", "\r"]])
        #expect(p.detail?.contains("→ Small, Large") == true)
        #expect(ScreenPromptReader.waitsOnPrompt(Self.claude_ask_review.components(separatedBy: "\n"), harness: "claude"))
    }

    @Test func claudePermissionDialog() throws {
        let p = try #require(Self.read("claude", Self.claude_perm_bash))
        #expect(p.kind == .permission && p.options.count == 4)
    }

    /// ExitPlanMode: three rows, the third a text field, and "ctrl+g to edit in Vim" where the "Esc to
    /// cancel" hint used to be. Checked live: arrows to row 3, the text, Return sends it as feedback.
    @Test func claudePlanApproval() throws {
        let p = try #require(Self.read("claude", Self.claude_plan_1))
        #expect(p.kind == .permission && p.title == "Approve the plan?")
        #expect(p.options.map(\.label) == ["Yes, and use auto mode", "Yes, manually approve edits"])
        #expect(p.options.map(\.keys) == [["\r"], ["\u{1b}[B", "\r"]])
        #expect(p.options.map { $0.role(in: p.kind) } == [.allowAlways, .allow])
        #expect(p.keys(forText: "use pnpm") == ["\u{1b}[B", "\u{1b}[B", "use pnpm", "\r"])
        #expect(p.detail?.hasPrefix("Plan: Add a README") == true)
        #expect(ScreenPromptReader.waitsOnPrompt(Self.claude_plan_1.components(separatedBy: "\n"), harness: "claude"))
    }

    /// A numbered list the person sent is echoed with the same "❯ 1." a menu has. With the input box
    /// under it, it is not a dialog.
    @Test func anEchoedNumberedMessageIsNotAWaitingDialog() {
        let lines = [
            "❯ 1. rename the file",
            "  2. update the imports",
            "",
            "✻ Thinking…",
            "",
            "──────────────────────────────────────────────",
            "❯ ",
            "──────────────────────────────────────────────",
            "  Haiku 5.5 | ctx 11%",
            "  ⏸ manual mode on",
            "  3 tasks",
        ]
        #expect(ScreenPromptReader.read(harness: "claude", lines: lines) == nil)
        #expect(!ScreenPromptReader.waitsOnPrompt(lines, harness: "claude"))
    }

    /// Codex 0.174 folder trust. The rows are read, but a typed "1" did not pick the row in a live run
    /// (Enter did), so the digit keys on the card do nothing there.
    @Test func codexFolderTrust() throws {
        let p = try #require(Self.read("codex", Self.codex_start))
        #expect(p.options.map(\.label) == ["Trust and continue", "Back to Agent Command Center"])
    }
}
