import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A coordinator in chat, behind JOINER_COORDINATOR_CHAT=1.
/// The six points, each with its test here; point 3 (scheduled wakeups) needs the real CLI and is
/// `LiveCoordinatorChatTests`.
@Suite(.serialized) struct CoordinatorChatTests {
    private func coordinator(_ r: FakeClaudeRig) async throws -> SessionID {
        let id = try #require(await r.start(title: "Coordinator", role: .coordinator))
        #expect(r.waitFor { r.session(id)?.canResumeConversation == true })
        return id
    }

    private func written(_ r: FakeClaudeRig, _ text: String) -> Bool { r.fake.written.contains(text) }

    /// Starts a turn that stops at a permission card, so the coordinator is busy.
    private func busy(_ r: FakeClaudeRig, _ c: TestClient, _ id: SessionID) -> Attention? {
        r.send(c, id, "ask")
        guard r.waitFor(8, { r.d.queue.sync { r.d.chat.cards.values.contains { $0.sessionID == id } } }) else { return nil }
        return r.d.queue.sync { r.d.attention.values.first { $0.sessionID == id && $0.kind == .permission } }
    }

    // MARK: The gate

    @Test func theFlagIsOffByDefault() {
        #expect(ChatModePolicy.coordinatorChat == (ProcessInfo.processInfo.environment["JOINER_COORDINATOR_CHAT"] != "0"))
        #expect(Daemon.Configuration().coordinatorChat == ChatModePolicy.coordinatorChat)
    }

    @Test func aCoordinatorStartsInChatOnlyWithTheFlag() async throws {
        let off = try FakeClaudeRig(coordinatorChat: false)
        let boss = try #require(await off.start(title: "Coordinator", role: .coordinator))
        #expect(off.session(boss)?.chatMode == nil)
        #expect(off.d.queue.sync { off.d.chat.sessions[boss] } == nil)
        off.stop()

        let on = try FakeClaudeRig(coordinatorChat: true)
        defer { on.stop() }
        let id = try await coordinator(on)
        #expect(on.session(id)?.chatMode == true)
        #expect(on.session(id)?.role == .coordinator)
        #expect(on.d.queue.sync { on.d.chat.sessions[id] } != nil)
    }

    // MARK: 1. The command line

    /// What the launcher builds for a Claude coordinator in chat (HarnessSessionLauncher): the registry's
    /// arguments (no positional prompt in chat), the coordinator's fence, then the stream flags.
    static func chatCommandLine(resume: Bool) -> [String] {
        var base = ["--settings", "/s/claude-settings.json", "--plugin-dir", "/s/plugin", "--mcp-config", "/s/mcp.json",
                    "--model", "opus", "--effort", "high"]
        if resume { base += ["--resume", "cid-1"] }
        base += ["--append-system-prompt", "You are the Coordinator."]
        return base + CoordinatorTools.arguments() + ClaudePipeDriver.streamArguments
    }

    @Test func theCoordinatorsFenceWorksWithTheStreamFlags() {
        for resume in [false, true] {
            let args = Self.chatCommandLine(resume: resume)
            #expect(CoordinatorTools.chatArgumentProblems(args).isEmpty, "\(CoordinatorTools.chatArgumentProblems(args))")
            #expect(args.contains("--strict-mcp-config"))
            // The fence's lists are followed by a flag, so neither swallows the next argument.
            for flag in ["--tools", "--disallowedTools"] {
                let i = args.firstIndex(of: flag)
                #expect(i.map { $0 + 2 < args.count && args[$0 + 2].hasPrefix("-") } == true)
            }
        }
        for t in CoordinatorTools.chatEssentials { #expect(CoordinatorTools.allowedBuiltinTools.contains(t)) }
        #expect(CoordinatorTools.deniedTools().contains("mcp__xcode"))
    }

    @Test func theCheckCatchesABrokenCommandLine() {
        let stream = ClaudePipeDriver.streamArguments
        // A list flag right before a word that isn't a flag would read it as a tool.
        #expect(!CoordinatorTools.chatArgumentProblems(["--tools", "Bash,Read", "plan it"] + stream).isEmpty)
        // A fence that takes the wakeups or the questions away.
        #expect(CoordinatorTools.chatArgumentProblems(["--tools", "Bash,Read"] + stream).contains("--tools leaves out ScheduleWakeup"))
        #expect(CoordinatorTools.chatArgumentProblems(["--disallowedTools", "AskUserQuestion"] + stream)
            .contains("--disallowedTools takes away AskUserQuestion"))
        // The stream flags given twice, or missing.
        #expect(!CoordinatorTools.chatArgumentProblems(stream + ["-p"]).isEmpty)
        #expect(CoordinatorTools.chatArgumentProblems(CoordinatorTools.arguments()).contains("-p is missing"))
    }

    // MARK: 2. Digests and worker messages

    @Test func anIdleCoordinatorGetsADigestAtOnce() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        _ = try r.client()
        let id = try await coordinator(r)
        let outcome = r.d.queue.sync { r.d.deliverMessage("worker A finished its turn", to: id, fromPeer: nil, viaInbox: true) }
        #expect(outcome == .typed)
        #expect(r.waitFor { written(r, "Message from JoinerCode: worker A finished its turn") })
        #expect(r.waitFor { r.session(id)?.state == .done })
    }

    @Test func aDigestForABusyCoordinatorWaitsForTheTurnToEnd() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        let id = try await coordinator(r)
        let card = try #require(busy(r, c, id))
        let first = r.d.queue.sync { r.d.deliverMessage("worker A finished its turn", to: id, fromPeer: nil, viaInbox: true) }
        let second = r.d.queue.sync { r.d.deliverMessage("task 3 is unblocked", to: id, fromPeer: nil, viaInbox: true) }
        #expect(first == .queued && second == .queued)
        // Held, as one message: not steered into the running turn.
        let held = r.session(id)?.queuedMessages ?? []
        #expect(held.count == 1)
        #expect(held.first?.text.contains("worker A finished its turn") == true)
        #expect(held.first?.text.contains("task 3 is unblocked") == true)
        #expect(held.first?.mode == .queue)
        #expect(!written(r, "worker A finished"))
        // The turn ends (the card is answered): the digest goes as the next turn.
        c.send(.answer(attentionID: card.id, version: card.version, optionID: "allow", text: nil), id: "a")
        #expect(r.reply(c, "a")?.ok == true)
        #expect(r.waitFor { written(r, "worker A finished its turn") && written(r, "task 3 is unblocked") })
        #expect(r.waitFor { r.session(id)?.queuedMessages == nil })
    }

    @Test func aWorkersMessageWaitsOnItsOwnAndTheOwnersStillSteers() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        let id = try await coordinator(r)
        let worker = try #require(await r.start(title: "Worker"))
        _ = try #require(busy(r, c, id))
        _ = r.d.queue.sync { r.d.deliverMessage("digest line", to: id, fromPeer: nil, viaInbox: true) }
        let fromWorker = r.d.queue.sync { r.d.deliverMessage("I am blocked on the schema", to: id, fromPeer: worker) }
        #expect(fromWorker == .queued)
        let held = r.session(id)?.queuedMessages ?? []
        #expect(held.count == 2)
        #expect(held.last?.text.hasPrefix("Message from Worker") == true)
        // The owner's own message still goes into the running turn, as for any chat session.
        r.send(c, id, "owner says hi")
        #expect(r.waitFor { written(r, "owner says hi") })
        #expect(!written(r, "blocked on the schema"))
    }

    @Test func aPendingDigestRidesAlongOnTheCoordinatorsOwnHook() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let id = try await coordinator(r)
        let project = r.project.id
        r.d.queue.sync {
            r.d.enqueueDigest(project, DigestEvent(key: "t1", title: "Worker", kind: .taskCompleted("Add login")))
            // A PostToolUse from the coordinator's print-mode process: its hooks run as in the terminal.
            if let s = r.d.sessions[id] { r.d.digestRidesAlong(s) }
        }
        let items = r.d.queue.sync { r.d.status.sessions[id]?.delivery.items ?? [] }
        #expect(items.count == 1)
        #expect(items.first?.text.contains("Add login") == true)
        #expect(r.d.queue.sync { r.d.coord.digests[project]?.events.isEmpty ?? true })
    }

    // MARK: 4. The daily token budget

    @Test func theBudgetCountsTheWholeTurn() {
        // Two API calls in one turn (a tool round), then the result with the turn's total.
        let m1 = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1","usage":{"input_tokens":10,"cache_read_input_tokens":4000,"cache_creation_input_tokens":0,"output_tokens":50}}},"parent_tool_use_id":null}"#
        let m2 = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m2","usage":{"input_tokens":5,"cache_read_input_tokens":4100,"cache_creation_input_tokens":0,"output_tokens":20}}},"parent_tool_use_id":null}"#
        let result = #"{"type":"result","subtype":"success","is_error":false,"usage":{"input_tokens":15,"cache_read_input_tokens":8100,"cache_creation_input_tokens":0,"output_tokens":70}}"#
        var p = ChatStreamParser()
        _ = p.feed(Data(([m1, m2].joined(separator: "\n") + "\n").utf8))
        #expect(p.lastUsage.turnTokens == nil)
        _ = p.feed(Data((result + "\n").utf8))
        #expect(p.lastUsage.turnTokens == 15 + 8100 + 70)
        // The last call's numbers stay what the context meter reads.
        #expect(p.lastUsage.cacheReadTokens == 4100)
        // The next turn starts without the last one's total.
        _ = p.feed(Data((m1 + "\n").utf8))
        #expect(p.lastUsage.turnTokens == nil)
        // Merging keeps a total until one replaces it.
        var u = ChatStreamUsage(); u.turnTokens = 9
        #expect(u.merged(with: ChatStreamUsage()).turnTokens == 9)
    }

    @Test func overTheBudgetTheChatCoordinatorIsNotWokenByDigests() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        r.d.queue.sync {
            var p = r.project
            p.coordinatorDailyTokens = 1_000
            r.d.projects[p.id] = p
        }
        let id = try await coordinator(r)
        r.send(c, id, "finish")
        let project = r.project.id
        #expect(r.waitFor { r.d.queue.sync { (r.d.coord.extras.ledgers[project]?.used ?? 0) >= 1_000 } })
        #expect(r.waitFor { r.d.queue.sync { r.d.coordProposals().contains { $0.sessionID == id && $0.kind == .notice } } })
        let within = r.d.queue.sync { r.d.sessions[id].map { r.d.coordinatorWithinBudget($0) } }
        #expect(within == false)
    }

    // MARK: 5. The read-only Bash guard

    @Test func theGuardStillJudgesAChatCoordinatorsTools() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let id = try await coordinator(r)
        let s = try #require(r.session(id))
        #expect(s.chatMode == true)
        func decide(_ tool: String, _ input: [String: Any]) -> HeavyGateDecision? {
            let payload = try? JSONSerialization.data(withJSONObject: ["tool_name": tool, "tool_input": input])
            return r.d.queue.sync { r.d.coordinationPreToolDecision(session: s, payload: payload ?? Data()) }
        }
        if case .deny = decide("Bash", ["command": "touch notes.txt"]) {} else { Issue.record("a write was not denied") }
        #expect(decide("Bash", ["command": "git status"]) == nil)
        if case .deny = decide("Edit", ["file_path": "/tmp/x"]) {} else { Issue.record("an edit was not denied") }
        if case .deny = decide("mcp__xcode__BuildProject", [:]) {} else { Issue.record("an Xcode build was not denied") }
        // Unreadable: fails closed.
        if case .deny = r.d.queue.sync(execute: { r.d.coordinationPreToolDecision(session: s, payload: Data("{".utf8)) }) {}
        else { Issue.record("an unreadable call was not denied") }
    }

    // MARK: 6. Proposals, the coordinator row, the phones

    @Test func proposalsAndTheCoordinatorRowWorkInChat() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        let id = try await coordinator(r)
        let worker = try #require(await r.start(title: "Worker"))
        // The project's coordinator is the chat session: digests, agent_list and the clients find it by role.
        #expect(r.d.queue.sync { r.d.coordinatorSession(in: r.project.id)?.id } == id)
        #expect(r.session(worker)?.isCoordinator == false)
        // A proposal from it reaches the clients.
        let proposal = Proposal(projectID: r.project.id, sessionID: id, kind: .idea, title: "Split the parser", body: "Two tasks.")
        r.d.queue.sync { r.d.upsertProposal(proposal) }
        let seen = c.waitEvent { e in
            if case .proposalUpserted(let p) = e { return p.id == proposal.id }
            return false
        }
        #expect(seen != nil)
        // What a phone gets in its snapshot: the coordinator with its role and chat mode set.
        let phone = try TestClient(path: r.sock)
        phone.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        var listed: Session?
        _ = phone.waitEvent { e in
            if case .snapshot(let snap) = e { listed = snap.sessions.first { $0.id == id }; return true }
            return false
        }
        #expect(listed?.role == .coordinator && listed?.chatMode == true)
    }

    /// A chat worker has no PTY: message_send, agent_stop, replacements and the worker count still find it.
    @Test func aChatWorkerIsLiveToTheCoordinationTools() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let id = try await coordinator(r)
        let worker = try #require(await r.start(title: "Worker"))
        #expect(r.waitFor { r.session(worker)?.canResumeConversation == true })
        #expect(r.session(worker)?.chatMode == true)
        let (d, pid) = (r.d, r.project.id)
        #expect(d.queue.sync { d.resolvePeer("Worker", in: pid, excluding: id)?.id } == worker)
        #expect(d.queue.sync { d.liveWorkers(in: pid).map(\.id) } == [worker])
        d.queue.sync { d.stopAgent(worker) }
        #expect(r.waitFor { r.session(worker)?.state == .exited })
        #expect(d.queue.sync { d.resolvePeer("Worker", in: pid, excluding: id) } == nil)
    }

    /// The digest's "finished its turn" line quotes what the worker said, not the message it was sent.
    @Test func aChatTurnEndsWithTheAgentsReplyAsTheLastMessage() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        let worker = try #require(await r.start(title: "Worker"))
        #expect(r.waitFor { r.session(worker)?.canResumeConversation == true })
        r.send(c, worker, "please finish")
        #expect(r.waitFor { r.session(worker)?.state == .done })
        #expect(r.session(worker)?.lastMessage == "OK")
    }

    /// A digest or another agent's message shows as a card from the transcript: no owner bubble for it.
    @Test func aDigestGetsNoOwnerEcho() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        let id = try await coordinator(r)
        // A reader holds the conversation, so the source is there to echo into.
        c.send(.readableTurns(sessionID: id, after: nil), id: "r")
        #expect(r.reply(c, "r")?.ok == true)
        let src = try #require(r.d.queue.sync { r.d.readable.sources[id] })
        _ = r.d.queue.sync { r.d.deliverMessage("worker A finished its turn", to: id, fromPeer: nil, viaInbox: true) }
        #expect(r.waitFor { written(r, "Message from JoinerCode: worker A finished its turn") })
        let echoes = src.queue.sync { src.liveSteps.steps.filter { ReadableLiveSteps.isEcho($0.turn) && $0.turn.text.contains("worker A") } }
        #expect(echoes.isEmpty)
    }

    @Test func aStoppedChatCoordinatorResumesInChat() async throws {
        let r = try FakeClaudeRig(coordinatorChat: true)
        defer { r.stop() }
        let c = try r.client()
        let id = try await coordinator(r)
        c.send(.restartSession(id: id, whenIdle: false), id: "restart")
        #expect(r.reply(c, "restart")?.ok == true)
        #expect(r.waitFor { (r.session(id)?.runs ?? 1) > 1 && r.d.queue.sync { r.d.chat.sessions[id] != nil } })
        #expect(r.session(id)?.chatMode == true)
        #expect(r.waitFor { r.fake.written.contains("--resume cid-1") })
    }
}
