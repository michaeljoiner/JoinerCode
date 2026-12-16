import Testing
import Foundation
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A chat session that breaks ends with a card and a way out.
/// Sessions run `FakeClaudeStream`, which replays Claude's captured stream-json lines.
@Suite(.serialized) struct ChatFailureTests {
    // MARK: The classifier, against the strings the CLIs printed with an empty config directory

    @Test func theClassifierKnowsTheCollectedStrings() {
        // Claude Code 2.1.341: the `result` text, its `api_error`, the assistant line's `error`.
        #expect(ChatFailureClassifier.classify("Not logged in · Please run /login", harness: "claude") == .auth)
        #expect(ChatFailureClassifier.classify("no_credential", harness: "claude") == .auth)
        #expect(ChatFailureClassifier.classify("authentication_failed", harness: "claude") == .auth)
        // codex-cli 0.175.0, the final `error` notification of a turn without a login.
        let codex = "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: "
            + "https://api.openai.com/v1/responses, cf-ray: a6784252cccacf05-SJC, request id: req_682ab55159cd418086163c3979fca1c5"
        #expect(ChatFailureClassifier.classify(codex, harness: "codex") == .auth)
        // agy 1.5.27, the JSON-RPC error on `session/new`.
        #expect(ChatFailureClassifier.classify("Authentication required", harness: "agy") == .auth)
        // Model refusals, as the CLIs word them.
        #expect(ChatFailureClassifier.classify("There's an issue with the selected model (claude-nope). It may not exist or you may not have access to it. Run /model to pick a different model.", harness: "claude") == .model)
        #expect(ChatFailureClassifier.classify("The 'gpt-6-astra' model is not supported when using Codex with a ChatGPT account.", harness: "codex") == .model)
        // Not failures: an ordinary error, and an ACP agent falling back to its default model (lane D2).
        #expect(ChatFailureClassifier.classify("Overloaded", harness: "claude") == nil)
        #expect(ChatFailureClassifier.classify("This agent has no model called x. It is using its default model.", harness: "agy") == nil)
        #expect(ChatFailureClassifier.classify("", harness: "codex") == nil)
        // The wording of one CLI doesn't classify another's (Codex's "401" is not Claude's).
        #expect(ChatFailureClassifier.classify("Reconnecting... 2/5", harness: "codex") == nil)
    }

    // MARK: Login

    @Test func aLoginErrorEndsTheSessionWithOneCardPerAccount() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        r.fake.setMode("auth")
        var ids: [SessionID] = []
        for i in 0..<3 {
            let id = try #require(await r.start(title: "w\(i)"))
            ids.append(id)
            r.send(c, id, "hi")
            #expect(r.waitFor { r.session(id)?.state == .exited })
            // The card is raised after the cleanup that resolves the session's cards, so it is still open.
            #expect(r.waitFor { r.failureCards().count == 1 })
        }
        let cards = r.failureCards()
        #expect(cards.count == 1)
        let card = try #require(cards.first)
        #expect(card.id == "auth-\(r.account.id)")
        #expect(card.kind == .error)
        #expect(card.failure?.kind == ChatFailure.auth && card.failure?.accountID == r.account.id)
        #expect(card.title == "Seat 4 is not logged in")
        #expect(card.detail == "3 agents are waiting")
        #expect(card.options.map(\.id) == [ChatFailure.retryOption, ChatFailure.dismissOption])
        for id in ids {
            let s = try #require(r.session(id))
            #expect(s.state == .exited && s.endReason == .exited)
            #expect(s.lastMessage == "Seat 4 is not logged in")
        }
        #expect(r.d.queue.sync { Set(r.d.chat.failureSessions[card.id] ?? []) } == Set(ids))

        // Logged in again: Retry resumes all three, and the card goes once they are back.
        r.fake.setMode("")
        let runs = ids.map { r.session($0)?.runs ?? 1 }
        #expect(r.answer(c, card, ChatFailure.retryOption)?.ok == true)
        for (i, id) in ids.enumerated() {
            #expect(r.waitFor { (r.session(id)?.runs ?? 1) > runs[i] && r.session(id)?.state != .exited })
        }
        #expect(r.waitFor { r.failureCards().isEmpty })
        #expect(r.d.queue.sync { r.d.chat.failureSessions.isEmpty })
    }

    // MARK: Did not start

    @Test func anExitBeforeAnyOutputRaisesDidNotStartWithTheErrorOutput() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        r.fake.setMode("dead")
        let id = try #require(await r.start())
        #expect(r.waitFor { r.session(id)?.state == .exited })
        #expect(r.waitFor { r.failureCards().count == 1 })
        let card = try #require(r.failureCards().first)
        #expect(card.sessionID == id)
        #expect(card.failure?.kind == ChatFailure.startFailed)
        #expect(card.title == "claude did not start" || card.title == "Claude Code did not start")
        #expect(card.detail?.contains("unknown option --bogus-flag") == true)
        #expect(card.failure?.detail?.contains("unknown option --bogus-flag") == true)
        #expect(card.options.map(\.id) == [ChatFailure.retryOption, ChatFailure.terminalOption, ChatFailure.dismissOption])
        #expect(r.session(id)?.state == .exited)

        // Dismiss: the card goes, the session stays ended.
        #expect(r.answer(c, card, ChatFailure.dismissOption)?.ok == true)
        #expect(r.waitFor { r.failureCards().isEmpty })
        #expect(r.session(id)?.state == .exited)
        #expect(r.d.queue.sync { r.d.chat.failureSessions[card.id] } == nil)
    }

    @Test func openInTerminalResumesAFailedSessionInATerminal() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        r.fake.setMode("dead")
        let id = try #require(await r.start())
        #expect(r.waitFor { r.failureCards().count == 1 })
        let card = try #require(r.failureCards().first)
        #expect(r.answer(c, card, ChatFailure.terminalOption)?.ok == true)
        #expect(r.waitFor { r.session(id)?.state != .exited })
        #expect(r.session(id)?.chatMode == false)
        #expect(r.d.queue.sync { r.d.live[id] != nil && r.d.chat.sessions[id] == nil })
        #expect(r.waitFor { r.failureCards().isEmpty })
        c.send(.stopSession(id: id), id: "stop")
        #expect(r.waitFor { r.session(id)?.state == .exited })
    }

    @Test func retryOnADidNotStartCardStartsItAgain() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        r.fake.setMode("dead")
        let id = try #require(await r.start())
        #expect(r.waitFor { r.failureCards().count == 1 })
        let card = try #require(r.failureCards().first)
        r.fake.setMode("")
        #expect(r.answer(c, card, ChatFailure.retryOption)?.ok == true)
        #expect(r.waitFor { r.session(id)?.state != .exited && r.d.queue.sync { r.d.chat.sessions[id] != nil } })
        #expect(r.waitFor { r.failureCards().isEmpty })
        #expect(r.session(id)?.chatMode == true)
    }

    // MARK: Stopped mid-turn, stopped while idle

    @Test func aStopMidTurnRestartsOnceThenRaisesACard() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        let id = try #require(await r.start())
        #expect(r.waitFor { r.session(id)?.canResumeConversation == true })
        let runs = r.session(id)?.runs ?? 1
        r.send(c, id, "CRASHNOW")
        // Exactly one restart, with the conversation's id, and the agent is told what happened.
        #expect(r.waitFor { (r.session(id)?.runs ?? 1) == runs + 1 && r.session(id)?.state != .exited })
        #expect(r.waitFor { r.fake.written.contains("--resume cid-1") })
        #expect(r.waitFor { r.fake.written.contains("stopped unexpectedly") })
        #expect(r.failureCards().isEmpty)
        #expect(r.waitFor { r.session(id)?.state == .done })
        // The restart note shows until the agent answers the notice; then its reply is the last message.
        #expect(r.waitFor { [Daemon.restartedNote, "OK"].contains(r.session(id)?.lastMessage ?? "") })

        // Again, inside the window: no second restart, a card with the error output.
        r.send(c, id, "CRASHNOW")
        #expect(r.waitFor { r.session(id)?.state == .exited })
        #expect(r.waitFor { r.failureCards().count == 1 })
        let card = try #require(r.failureCards().first)
        #expect(card.failure?.kind == ChatFailure.crashed)
        #expect(card.title == "Stopped unexpectedly")
        #expect(card.detail?.contains("the API connection was lost") == true)
        #expect(card.options.map(\.id) == [ChatFailure.retryOption, ChatFailure.terminalOption, ChatFailure.dismissOption])
        usleep(300_000)
        #expect(r.session(id)?.runs == runs + 1)
    }

    @Test func aStopAfterTheWindowRestartsAgain() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        r.d.queue.sync { r.d.chat.autoRestartWindow = 0.3 }
        let id = try #require(await r.start())
        #expect(r.waitFor { r.session(id)?.canResumeConversation == true })
        let runs = r.session(id)?.runs ?? 1
        r.send(c, id, "CRASHNOW")
        #expect(r.waitFor { (r.session(id)?.runs ?? 1) == runs + 1 && r.session(id)?.state == .done })
        usleep(400_000)
        r.send(c, id, "CRASHNOW")
        #expect(r.waitFor { (r.session(id)?.runs ?? 1) == runs + 2 && r.session(id)?.state != .exited })
        #expect(r.failureCards().isEmpty)
    }

    @Test func aStopWhileIdleEndsTheSessionWithoutACard() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        let id = try #require(await r.start())
        r.send(c, id, "finish")
        #expect(r.waitFor { r.session(id)?.state == .done })
        let runs = r.session(id)?.runs
        r.fake.kill()
        #expect(r.waitFor { r.session(id)?.state == .exited })
        usleep(300_000)
        #expect(r.failureCards().isEmpty)
        #expect(r.session(id)?.runs == runs)
        #expect(r.session(id)?.endReason == .exited)
        #expect(r.session(id)?.lastMessage?.hasPrefix("Exited with code") == true)
    }

    // MARK: The queue

    @Test func queuedMessagesOutliveAFailureAndAreSentAfterRetry() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        let id = try #require(await r.start())
        #expect(r.waitFor { r.session(id)?.canResumeConversation == true })
        r.send(c, id, "ask")
        #expect(r.waitFor { r.d.queue.sync { r.d.chat.cards.values.contains { $0.sessionID == id } } })
        c.send(.messageWithMode(sessionID: id, text: "keep me", mode: .queue), id: "q")
        #expect(r.reply(c, "q")?.ok == true)
        // It stopped mid-turn a moment ago already: this time it is a card, not a restart.
        r.d.queue.sync { r.d.chat.lastAutoRestart[id] = Date() }
        r.fake.kill()
        #expect(r.waitFor { r.failureCards().count == 1 })
        #expect(r.session(id)?.state == .exited)
        #expect(r.session(id)?.queuedMessages?.first?.text.contains("keep me") == true)
        // The permission card the turn had open was resolved; only the failure card is left.
        #expect(r.d.queue.sync { r.d.attention.values.filter { $0.sessionID == id }.count } == 1)
        let card = try #require(r.failureCards().first)
        #expect(r.answer(c, card, ChatFailure.retryOption)?.ok == true)
        #expect(r.waitFor { r.fake.written.contains("keep me") })
        #expect(r.waitFor { r.failureCards().isEmpty })
    }

    // MARK: Driver-reported failures

    @Test func aDriverFailureEndsTheSessionWithItsKind() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let id = try #require(await r.start())
        #expect(r.waitFor { r.session(id)?.canResumeConversation == true })
        r.d.queue.sync {
            if var s = r.d.sessions[id] { s.model = "gpt-6-astra"; r.d.sessions[id] = s }
            r.d.chatFail(id, kind: .model, message: "The 'gpt-6-astra' model is not supported")
        }
        #expect(r.session(id)?.state == .exited)
        let card = try #require(r.failureCards().first)
        #expect(card.failure?.kind == ChatFailure.model)
        #expect(card.title == "gpt-6-astra is not available with this login")
        #expect(r.d.queue.sync { r.d.chat.sessions[id] == nil && !r.d.chatDrivers.isActive(id) })
    }

    // MARK: Daemon restart

    @Test func aFailedSessionIsNotResumedAfterADaemonRestart() async throws {
        let r = try FakeClaudeRig()
        let c = try r.client()
        r.fake.setMode("auth")
        let id = try #require(await r.start())
        r.send(c, id, "hi")
        #expect(r.waitFor { r.failureCards().count == 1 })
        r.d.stop()
        r.fake.kill()

        // A new daemon on the same state: the session is an ordinary ended one, not a cut-off run.
        r.fake.setMode("")
        let again = Daemon(launcher: FakeClaudeLauncher(script: r.fake.script),
                           configuration: .init(socketURL: r.dir.appending(path: "s2.sock"), stateURL: r.dir.appending(path: "state.json"),
                                                loginPATH: "/usr/bin:/bin", stopGrace: 1))
        try again.start()
        defer { again.stop() }
        #expect(again.queue.sync { again.cutOff[id] } == nil)
        #expect(again.queue.sync { again.sessions[id]?.state } == .exited)
        #expect(again.queue.sync { again.sessions[id]?.lastMessage } == "Seat 4 is not logged in")
        // Cards are not saved.
        #expect(again.queue.sync { again.attention.values.contains { $0.failure != nil } } == false)
        usleep(2_500_000)
        #expect(again.queue.sync { again.sessions[id]?.state } == .exited)
    }
}
