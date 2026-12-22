import SwiftUI
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

/// The shared card: what each kind offers as its one filled
/// button, its quiet one and its "..." menu; the keys it takes only while it has focus; and find in the
/// Reader.
@MainActor
@Suite struct NeedCardTests {
    static let sid: SessionID = "s1"

    static func option(_ id: String, _ label: String, primary: Bool = false, role: AttentionOptionRole? = nil) -> AttentionOption {
        AttentionOption(id: id, label: label, keystrokes: "", isPrimary: primary, role: role)
    }

    static var question: Attention {
        Attention(sessionID: sid, kind: .question, title: "Which locales should I upload first?",
                  options: [option("a", "All 40 now, screenshots after"), option("b", "The 12 with finished screenshots"),
                            option("c", "Only en-US and de-DE as a test")],
                  acceptsText: true)
    }

    static var permission: Attention {
        Attention(sessionID: sid, kind: .permission, title: "Allow Bash?", detail: "fastlane deliver",
                  options: [option("yes", "Allow", primary: true, role: .allow),
                            option("always", "Yes, and don't ask again for this session", role: .allowAlways),
                            option("no", "Deny", role: .deny)])
    }

    static func failure(_ kind: String, terminal: Bool = true) -> Attention {
        var a = Attention(sessionID: sid, kind: .error, title: "Claude is not logged in",
                          options: [option(ChatFailure.retryOption, "Retry")]
                            + (terminal ? [option(ChatFailure.terminalOption, "Open in Terminal")] : [])
                            + [option(ChatFailure.dismissOption, "Dismiss")])
        a.failure = ChatFailure(kind: kind, accountID: "seat4", detail: "401 Unauthorized")
        return a
    }

    static func titles(_ list: [NeedCardButton]) -> [String] { list.map(\.title) }

    // MARK: Each card of the table

    @Test func questionAnswersWithTheFirstOptionAndTypesAReply() {
        let spec = NeedCardSpec.attention(Self.question, dismissable: true, placement: .overview)
        #expect(spec.kind == .question)
        #expect(spec.options.map(\.number) == [1, 2, 3])
        // The options are the answers; no button repeats one of them.
        #expect(spec.primary == nil)
        #expect(!spec.optionsAreButtons)
        #expect(spec.secondary == NeedCardButton("Type a reply", .reply))
        #expect(Self.titles(spec.overflow) == ["Open agent", "Copy question", "Dismiss"])
        #expect(spec.filledButtons == 0)
        var short = Self.question
        short.options = [Self.option("c", "Cloudflare"), Self.option("t", "Tailscale")]
        #expect(NeedCardSpec.attention(short, dismissable: false, placement: .overview).optionsAreButtons)
    }

    @Test func questionWithoutTextOffersOnlyItsOptions() {
        var a = Self.question
        a.options[2].isPrimary = true
        a.acceptsText = false
        let spec = NeedCardSpec.attention(a, dismissable: false, placement: .reader)
        #expect(spec.primary == nil)
        #expect(spec.action(for: .option(2)) == .answer(optionID: "c"))
        #expect(spec.secondary == nil)
        // On the agent's own screen there is no "Open agent".
        #expect(Self.titles(spec.overflow) == ["Copy question"])
    }

    @Test func multipleChoiceSubmitsThePicks() {
        var a = Self.question
        a.request = AttentionRequest(multiSelect: true)
        let spec = NeedCardSpec.attention(a, dismissable: false, placement: .reader)
        #expect(spec.multiSelect)
        #expect(spec.primary?.action == .submit)
        #expect(spec.action(for: .option(1)) == .toggle(optionID: "b"))
    }

    @Test func permissionAllowsDeniesAndKeepsAlwaysInTheMenu() {
        let spec = NeedCardSpec.attention(Self.permission, dismissable: false, placement: .overview)
        #expect(spec.kind == .permission)
        #expect(spec.primary == NeedCardButton("Allow", .answer(optionID: "yes"), hint: "⌘↩"))
        #expect(spec.secondary == NeedCardButton("Deny", .answer(optionID: "no"), hint: "⌘."))
        #expect(Self.titles(spec.overflow) == ["Allow for this session", "Open agent", "Copy command"])
        #expect(spec.overflow.last?.action == .copy("fastlane deliver"))
        #expect(spec.options.isEmpty)
    }

    @Test func riskyPermissionKeepsDenyFilled() {
        let a = Attention(sessionID: Self.sid, kind: .permission, title: "Allow this agent's browser to open x.com?",
                          options: [Self.option("allow", "Allow", role: .allow), Self.option("deny", "Deny", primary: true, role: .deny)])
        let spec = NeedCardSpec.attention(a, dismissable: false, placement: .terminal)
        #expect(spec.primary?.action == .answer(optionID: "deny"))
        #expect(spec.secondary?.action == .answer(optionID: "allow"))
    }

    @Test func hookPermissionSaysWhatWhyAndTheExactRule() {
        var a = Self.permission
        a.request = AttentionRequest(tool: "Bash", command: "xcrun simctl boot X")
        a.request?.summary = "Boot the iPhone 17 Pro simulator"
        a.request?.reason = "To check the retry."
        a.request?.alwaysRule = "Bash(xcrun simctl boot:*) in this project"
        let spec = NeedCardSpec.attention(a, dismissable: false, placement: .overview)
        #expect(spec.title == "Boot the iPhone 17 Pro simulator")
        #expect(spec.reason == "To check the retry.")
        #expect(spec.always?.title == "Always allow Bash(xcrun simctl boot:*) in this project")
        #expect(!Self.titles(spec.overflow).contains("Always allow"))
        #expect(NotificationManager.permissionBody(a) == "Boot the iPhone 17 Pro simulator\nTo check the retry.\nxcrun simctl boot X")
    }

    @Test func destructivePermissionPutsDenyFirst() {
        var a = Self.permission
        a.request = AttentionRequest(tool: "Bash", command: "rm -rf build")
        a.request?.destructive = true
        a.request?.alwaysRule = "Bash(rm:*) in this project"
        let spec = NeedCardSpec.attention(a, dismissable: false, placement: .overview)
        #expect(spec.primary?.action == .answer(optionID: "no"))
        #expect(spec.secondary == NeedCardButton("Allow anyway", .answer(optionID: "yes")))
        #expect(spec.destructive && spec.always == nil)
        // No shortcut allows it.
        #expect(AttentionKeys.option(.allow, in: a) == nil)
        #expect(AttentionKeys.option(.deny, in: a)?.id == "no")
        #expect(AttentionKeys.option(.allow, in: Self.permission)?.id == "yes")
    }

    @Test func planApprovesOrKeepsPlanning() {
        var a = Self.permission
        a.title = "ExitPlanMode"
        a.planMarkdown = "1. Upload\n2. Check"
        let spec = NeedCardSpec.attention(a, dismissable: false, placement: .overview)
        #expect(spec.kind == .plan)
        #expect(spec.primary?.title == "Approve")
        #expect(spec.primary?.action == .answer(optionID: "yes"))
        #expect(spec.secondary == NeedCardButton("Keep planning", .keepPlanning))
        #expect(Self.titles(spec.overflow) == ["Open agent"])
    }

    @Test func proposalsApproveWithTheirVerb() {
        let spawn = Proposal(id: "p1", projectID: "tennis", sessionID: "c", kind: .idea, title: "Start a",
                             spawn: [SpawnRequest(harnessID: "claude", title: "a", prompt: "x"),
                                     SpawnRequest(harnessID: "claude", title: "b", prompt: "y"),
                                     SpawnRequest(harnessID: "claude", title: "c", prompt: "z")])
        let spawns = NeedCardSpec.spawns([spawn], hasAsker: true)
        #expect(spawns.primary == NeedCardButton("Start 3", .resolve(approve: true)))
        #expect(spawns.secondary == NeedCardButton("Dismiss", .resolve(approve: false)))
        #expect(spawns.details == NeedCardButton("Details", .details))
        #expect(Self.titles(spawns.overflow) == ["Open coordinator"])

        let ship = Proposal(id: "p2", projectID: "tennis", kind: .ship, title: "Ship the ring copy")
        let shipCard = NeedCardSpec.proposal(ship, hasAsker: false)
        #expect(shipCard.primary?.title == "Ship")
        #expect(shipCard.details?.action == .details)
        #expect(shipCard.overflow.isEmpty)
        #expect(NeedCardSpec.proposal(Proposal(id: "p3", projectID: "t", kind: .instructionEdit, title: "Edit"), hasAsker: true)
            .primary?.title == "Apply")
    }

    @Test func failureRetriesOrOffersTheWayOut() {
        let crashed = NeedCardSpec.attention(Self.failure(ChatFailure.crashed), dismissable: true, placement: .reader)
        #expect(crashed.kind == .failure)
        #expect(crashed.primary == NeedCardButton("Retry", .answer(optionID: ChatFailure.retryOption)))
        #expect(crashed.secondary == NeedCardButton("Open in Terminal", .answer(optionID: ChatFailure.terminalOption)))
        #expect(Self.titles(crashed.overflow) == ["Copy details", "Dismiss"])
        // Dismissing a failure card answers it, so the daemon clears it everywhere.
        #expect(crashed.overflow.last?.action == .answer(optionID: ChatFailure.dismissOption))

        let auth = NeedCardSpec.attention(Self.failure(ChatFailure.auth, terminal: false), dismissable: true, placement: .overview)
        #expect(auth.primary == NeedCardButton("Log in", .logIn("seat4")))
        #expect(auth.secondary == nil)
        #expect(Self.titles(auth.overflow) == ["Retry", "Copy details", "Open agent", "Dismiss"])

        let models = [ModelChoice(id: "opus", label: "Opus"), ModelChoice(id: "sonnet", label: "Sonnet")]
        let model = NeedCardSpec.attention(Self.failure(ChatFailure.model), dismissable: true, placement: .reader, models: models)
        #expect(model.primary == NeedCardButton("Change model", .changeModel))
        #expect(model.models == models)
        #expect(Self.titles(model.overflow).first == "Retry")
        // With no models to offer it falls back to Retry.
        #expect(NeedCardSpec.attention(Self.failure(ChatFailure.model), dismissable: true, placement: .reader).primary?.title == "Retry")
    }

    @Test func rateLimitAndResourcesOpenTheAgent() {
        let limit = Attention(sessionID: Self.sid, kind: .limit, title: "Usage limit reached")
        let overview = NeedCardSpec.attention(limit, dismissable: true, placement: .overview)
        #expect(overview.primary == NeedCardButton("Open agent", .openAgent))
        #expect(overview.secondary == NeedCardButton("Dismiss", .dismiss))
        #expect(overview.overflow.isEmpty)
        let resources = Attention(sessionID: Self.sid, kind: .resources, title: "Waiting for memory")
        #expect(NeedCardSpec.attention(resources, dismissable: true, placement: .reader).primary == nil)
    }

    @Test func idlePromptReplies() {
        let idle = Attention(sessionID: Self.sid, kind: .idle, title: "Waiting for you")
        let overview = NeedCardSpec.attention(idle, dismissable: true, placement: .overview)
        #expect(overview.primary == NeedCardButton("Reply", .openAgent))
        #expect(overview.secondary == NeedCardButton("Dismiss", .dismiss))
        #expect(NeedCardSpec.attention(idle, dismissable: true, placement: .reader).primary?.action == .focusComposer)
        var typed = idle
        typed.acceptsText = true
        let field = NeedCardSpec.attention(typed, dismissable: true, placement: .overview)
        #expect(field.primary?.action == .reply)
        #expect(Self.titles(field.overflow) == ["Open agent"])
        #expect(NeedCardSpec.waiting(message: "Awaiting your go").primary == NeedCardButton("Reply", .openAgent))
        let long = NeedCardSpec.waiting(message: "## **Build 41** is ready\n\nAwaiting your go.")
        #expect(long.title == "Build 41 is ready")
        #expect(long.details?.action == .details)
        #expect(NeedCardSpec.split("One\n\nTwo").rest == "Two")
    }

    @Test func terminalOnlyPromptPointsAtTheTerminal() {
        let a = Attention(sessionID: Self.sid, kind: .question, title: "Waiting on a prompt in the terminal")
        #expect(NeedCardSpec.attention(a, dismissable: true, placement: .terminal).primary?.action == .answerInTerminal)
        #expect(NeedCardSpec.attention(a, dismissable: true, placement: .overview).primary?.action == .openAgent)
    }

    @Test func everyCardHasAtMostOneFilledButton() {
        let cards = [Self.question, Self.permission, Self.failure(ChatFailure.auth), Self.failure(ChatFailure.startFailed),
                     Attention(sessionID: Self.sid, kind: .idle, title: "Idle")]
        for a in cards {
            for p in [NeedCardPlacement.overview, .reader, .terminal] {
                let spec = NeedCardSpec.attention(a, dismissable: true, placement: p)
                #expect(spec.filledButtons <= 1)
                // The filled button never repeats as the quiet one.
                if let primary = spec.primary { #expect(spec.secondary != primary) }
            }
        }
    }

    // MARK: Keys

    @Test func digitsAnswerOnlyWhenTheCardHasFocus() {
        #expect(NeedCardKeys.key(characters: "2", modifiers: [], cardFocused: true) == .option(1))
        #expect(NeedCardKeys.key(characters: "2", modifiers: [], cardFocused: false) == nil)
        #expect(NeedCardKeys.key(characters: "\r", modifiers: [], cardFocused: true) == .primary)
        #expect(NeedCardKeys.key(characters: "\r", modifiers: [], cardFocused: false) == nil)
        #expect(NeedCardKeys.key(characters: "\t", modifiers: [], cardFocused: true) == .next)
        #expect(NeedCardKeys.key(characters: "\u{1b}", modifiers: [], cardFocused: true) == .leave)
        // Chords are `AttentionKeys`', not the card's.
        #expect(NeedCardKeys.key(characters: "1", modifiers: [.command, .option], cardFocused: true) == nil)
        #expect(NeedCardKeys.key(characters: "0", modifiers: [], cardFocused: true) == nil)
        #expect(NeedCardKeys.key(characters: "a", modifiers: [], cardFocused: true) == nil)

        let spec = NeedCardSpec.attention(Self.question, dismissable: true, placement: .overview)
        #expect(spec.action(for: .option(2)) == .answer(optionID: "c"))
        #expect(spec.action(for: .option(5)) == nil)
        // Return picks nothing: no option is marked as the main one.
        #expect(spec.action(for: .primary) == nil)
        let permission = NeedCardSpec.attention(Self.permission, dismissable: false, placement: .overview)
        #expect(permission.action(for: .primary) == .answer(optionID: "yes"))
        #expect(permission.action(for: .option(0)) == nil)
    }

    // MARK: Composer

    @Test func composerHints() {
        #expect(ReaderComposer.keyHints(working: false, canSteer: true).isEmpty)
        #expect(ReaderComposer.keyHints(working: true, canSteer: true).isEmpty)
        #expect(ReaderComposer.keyHints(working: true, canSteer: false).isEmpty)
        #expect(ReaderComposer.modelChip(model: "Opus", effort: "high") == "opus \u{00B7} high")
        #expect(ReaderComposer.modelChip(model: nil, effort: nil) == "Model")
    }

    // MARK: Find in the Reader

    static func turn(_ id: String, _ kind: ReadableTurn.Kind, _ text: String, tool: String? = nil) -> ReadableTurn {
        ReadableTurn(id: id, kind: kind, text: text, tool: tool)
    }

    @Test func findCountsAndMovesBetweenMatches() {
        let rows = ReaderRow.build(from: [
            Self.turn("1", .owner, "Upload the locales"),
            Self.turn("2", .agent, "All 40 LOCALE folders are in fastlane."),
            Self.turn("3", .agent, "Screenshots exist for 12 locales."),
            Self.turn("4", .agent, "Done."),
        ], visibility: .showAll)
        var find = ReaderFindState()
        #expect(find.label == "")
        find.query = "locale"
        find.update(rows: rows)
        #expect(find.matches == ["1", "2", "3"])
        // The newest match first.
        #expect(find.currentRowID == "3")
        #expect(find.label == "3 of 3")
        find.next()
        #expect(find.currentRowID == "1")
        find.previous()
        find.previous()
        #expect(find.currentRowID == "2")
        #expect(find.label == "2 of 3")
        // A new row keeps the current match.
        find.update(rows: rows + [ReaderRow.agent(Self.turn("5", .agent, "More locales."))])
        #expect(find.currentRowID == "2" && find.matches.count == 4)
        find.query = "nothing like this"
        find.update(rows: rows)
        #expect(find.matches.isEmpty && find.label == "No matches" && find.currentRowID == nil)
        find.next()
        #expect(find.currentRowID == nil)
    }

    @Test func toolGroupsReadAsOneQuietLine() {
        let turns = (0..<40).map { Self.turn("r\($0)", .tool, "File\($0).swift", tool: "Read") }
            + [Self.turn("b", .tool, "fastlane precheck", tool: "Bash"), Self.turn("g", .tool, "locale", tool: "Grep")]
        #expect(ReaderToolSummary.line(turns) == "Read 40 files \u{00B7} Ran fastlane precheck \u{00B7} Searched once")
        let rows = ReaderRow.build(from: turns, visibility: .showAll)
        #expect(rows.count == 1)
        var find = ReaderFindState()
        find.query = "precheck"
        find.update(rows: rows)
        #expect(find.matches == [rows[0].id])
    }
}
