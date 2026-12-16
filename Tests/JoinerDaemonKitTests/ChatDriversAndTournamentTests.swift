import Foundation
import Synchronization
import Testing
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct ChatDriversTests {
    @Test func claudePipeDriverBuildsCleanPipeArguments() {
        let args = ClaudePipeDriver.launchArguments(resumeID: "sess-123", model: "opus", effort: "high")
        #expect(args.contains("-p"))
        #expect(args.contains("--input-format") && args.contains("stream-json"))
        #expect(args.contains("--output-format") && args.contains("--include-partial-messages"))
        #expect(args.contains("--permission-prompts") && args.contains("host"))
        #expect(args.contains("--permission-prompt-tool") && args.contains("stdio"))
        #expect(args.contains("--resume") && args.contains("sess-123"))
        #expect(args.contains("--effort") && args.contains("high"))
    }

    @Test func acpParserNegotiatesV2FallsBackToV1SkipsPreambleAndStreams() throws {
        var parser = ACPProtocolParser()

        // Non-JSON startup logs (such as `gemini --acp`) are cleanly skipped.
        #expect(parser.parseLine(Data("Skipping project agents due to untrusted folder.".utf8)) == nil)
        #expect(parser.parseLine(Data("Hook registry initialized with {0} entries".utf8)) == nil)

        // Version error on v2 triggers automatic fallback to v1.
        let errV2 = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Unsupported protocolVersion 2"}}"#.utf8)
        #expect(parser.parseLine(errV2) == .retryInitializeV1)
        #expect(parser.negotiatedVersion == .v1)

        // v1 initialize succeeds.
        let okV1 = Data(#"{"jsonrpc":"2.0","id":2,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#.utf8)
        #expect(parser.parseLine(okV1) == .initialized(.v1))

        // session/new returns sessionId.
        let sess = Data(#"{"jsonrpc":"2.0","id":3,"result":{"sessionId":"acp-s1"}}"#.utf8)
        #expect(parser.parseLine(sess) == .sessionReady("acp-s1"))
        #expect(parser.sessionID == "acp-s1")

        // Streaming agent message chunks carry monotonic UTF-8 offsets.
        let c1 = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello "}}}}"#.utf8)
        let c2 = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}}}}"#.utf8)
        #expect(parser.parseLine(c1) == .events([.textDelta(itemID: "acp-msg-0", offset: 0, delta: "Hello ")]))
        #expect(parser.parseLine(c2) == .events([.textDelta(itemID: "acp-msg-0", offset: 6, delta: "world")]))

        // Thought chunk.
        let th = Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Thinking..."}}}}"#.utf8)
        #expect(parser.parseLine(th) == .events([.thinkingDelta(itemID: "acp-thought-0", offset: 0, delta: "Thinking...")]))

        // Permission request and reply round-trip.
        let perm = Data(#"{"jsonrpc":"2.0","id":42,"method":"session/request_permission","params":{"toolCall":{"title":"Run swift test","kind":"execute"}}}"#.utf8)
        if case .events(let list)? = parser.parseLine(perm),
           case .permissionRequest(let req, let cap) = list.first {
            #expect(req.requestID == "42" && req.toolName == "Run swift test" && cap == .live)
        } else {
            Issue.record("Expected permissionRequest event")
        }

        let reply = try ACPProtocolParser.permissionReply(requestID: "42", optionID: "allow_once", allow: true)
        let obj = try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        #expect(obj["id"] as? Int == 42)

        // Turn completion via stopReason.
        let done = Data(#"{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}"#.utf8)
        #expect(parser.parseLine(done) == .events([.turnCompleted]))
    }

    @Test func doomLoopRegistryAppendsWarningToContentJSON() throws {
        let reg = DoomLoopRegistry()
        #expect(reg.record(sessionID: "s1", tool: "sim_boot", arguments: "{}", ok: false) == nil)
        #expect(reg.record(sessionID: "s1", tool: "sim_boot", arguments: "{}", ok: false) == nil)
        let alert = try #require(reg.record(sessionID: "s1", tool: "sim_boot", arguments: "{}", ok: false))
        let out = DoomLoopRegistry.appendWarning(to: #"[{"type":"text","text":"failed"}]"#, alert: alert)
        let arr = try #require(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [[String: Any]])
        #expect(arr.count == 2)
        #expect((arr[1]["text"] as? String)?.contains("[JoinerCode loop detector]") == true)
    }

    @Test func chatDriverHubBridgesStreamingPermissionsAndTerminalHandoff() async throws {
        final class MockDriver: ChatDriver, @unchecked Sendable {
            let capabilities = DriverCapabilities.claudePipe
            let events: AsyncStream<DriverEvent>
            let cont: AsyncStream<DriverEvent>.Continuation
            let replied = Mutex<[(String, Bool)]>([])
            let stopped = Mutex(false)

            init() {
                var c: AsyncStream<DriverEvent>.Continuation!
                self.events = AsyncStream { c = $0 }
                self.cont = c
            }
            func start() throws {
                cont.yield(.started(threadID: "thread-42"))
                cont.yield(.textDelta(itemID: "m1", offset: 0, delta: "Hello"))
                cont.yield(.permissionRequest(ChatControlRequest(requestID: "p1", subtype: "can_use_tool", toolName: "Bash"), capability: .live))
            }
            func sendUserMessage(_ text: String) throws {}
            func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws {
                replied.withLock { $0.append((requestID, allow)) }
            }
            func interrupt() throws {}
            func stop() {
                stopped.withLock { $0 = true }
                cont.finish()
            }
        }

        let hub = ChatDriverHub()
        let driver = MockDriver()
        let seenDeltas = Mutex<[String]>([])
        let seenPerms = Mutex<[String]>([])

        try hub.attach(sessionID: "s1", driver: driver, callbacks: .init(
            onDelta: { _, _, _, delta, _ in seenDeltas.withLock { $0.append(delta) } },
            onPermissionRequest: { _, req, _ in seenPerms.withLock { $0.append(req.requestID) } }
        ))

        try await Task.sleep(for: .milliseconds(30))
        #expect(seenDeltas.withLock { $0 } == ["Hello"])
        #expect(seenPerms.withLock { $0 } == ["p1"])

        let ok = try hub.replyPermission(sessionID: "s1", requestID: "p1", allow: true)
        #expect(ok)
        #expect(driver.replied.withLock { $0.first?.0 == "p1" && $0.first?.1 == true })

        let resumedThread = hub.handoffToTerminal(sessionID: "s1")
        #expect(resumedThread == "thread-42")
        #expect(driver.stopped.withLock { $0 } == true)
        #expect(!hub.isActive("s1"))
    }
}

@Suite struct CoordinationTournamentTests {
    @Test func tournamentSkipsJudgeWhenOnlyOneCandidatePassesAndCleansLosers() async {
        let gateInFlight = Mutex(0)
        let maxConcurrentGates = Mutex(0)
        let cleaned = Mutex<[String]>([])

        let callbacks = TournamentCallbacks(
            runCandidate: { spec, _ in
                if spec.harnessID == "claude" {
                    return ("/wt/claude", "joiner/claude", 1200, 12.0, 0.40, nil)
                }
                return ("/wt/codex", "joiner/codex", 900, 10.0, 0.30, nil)
            },
            runDeterministicGate: { wt in
                let cur = gateInFlight.withLock { v -> Int in v += 1; return v }
                maxConcurrentGates.withLock { $0 = max($0, cur) }
                try? await Task.sleep(for: .milliseconds(15))
                gateInFlight.withLock { $0 -= 1 }
                return (wt == "/wt/claude", wt == "/wt/claude" ? "all tests passed" : "1 test failed")
            },
            runBlindJudge: { _, _ in
                Issue.record("Judge should NOT be called when only 1 candidate passes tests")
                return [:]
            },
            cleanupWorktree: { wt in cleaned.withLock { $0.append(wt) } }
        )

        let runner = TournamentRunner(maxParallelCandidates: 2, autoCleanupLosers: true, callbacks: callbacks)
        let res = await runner.run(taskPrompt: "Fix bug", candidates: [
            TournamentSlotSpec(id: "c1", harnessID: "claude", model: "opus"),
            TournamentSlotSpec(id: "c2", harnessID: "codex", model: "gpt-6"),
        ])

        #expect(maxConcurrentGates.withLock { $0 } == 1) // Deterministic test gate ran strictly serially!
        #expect(res.judgeInvokedCount == 0)
        #expect(res.winner?.spec.harnessID == "claude")
        #expect(cleaned.withLock { $0 } == ["/wt/codex"])
    }

    @Test func tournamentInvokesBlindJudgeForMultiplePassingCandidates() async {
        let cleaned = Mutex<[String]>([])
        let callbacks = TournamentCallbacks(
            runCandidate: { spec, _ in
                ("/wt/\(spec.id)", "joiner/\(spec.id)", 1000, 8.0, spec.id == "opencode" ? 0.25 : 0.45, nil)
            },
            runDeterministicGate: { _ in (true, "pass") },
            runBlindJudge: { _, passing in
                #expect(passing.count == 3)
                return [
                    "claude": (88.0, "clean"),
                    "opencode": (95.0, "minimal diff, best tests"),
                    "codex": (82.0, "ok"),
                ]
            },
            cleanupWorktree: { wt in cleaned.withLock { $0.append(wt) } }
        )

        let runner = TournamentRunner(maxParallelCandidates: 3, autoCleanupLosers: true, callbacks: callbacks)
        let res = await runner.run(taskPrompt: "Add feature", candidates: [
            TournamentSlotSpec(id: "claude", harnessID: "claude"),
            TournamentSlotSpec(id: "opencode", harnessID: "opencode"),
            TournamentSlotSpec(id: "codex", harnessID: "codex"),
        ])

        #expect(res.judgeInvokedCount == 1)
        #expect(res.winner?.id == "opencode")
        #expect(res.winner?.judgeScore == 95.0)
        #expect(Set(cleaned.withLock { $0 }) == Set(["/wt/claude", "/wt/codex"]))
    }
}
