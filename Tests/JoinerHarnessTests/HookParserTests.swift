import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct HookParserTests {
    let session = makeSession()

    func parse(_ event: String, _ json: String) -> HookOutcome {
        HookParser.parse(harnessID: "claude", event: event, payload: json, session: session)
    }

    @Test func permissionNotification() {
        let o = parse("Notification", #"""
        {"session_id":"abc","transcript_path":"/x.jsonl","cwd":"/tmp","hook_event_name":"Notification",
         "message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}
        """#)
        #expect(o.newState == .needsInput)
        #expect(o.attention?.kind == .permission)
        #expect(o.attention?.title == "Claude needs your permission to use Bash")
        #expect(o.attention?.options.map(\.keystrokes) == ["1", "2", "\u{1b}"])
        #expect(o.attention?.options.first?.isPrimary == true)
        #expect(o.attention?.sessionID == session.id)
    }

    @Test func idleNotification() {
        let o = parse("Notification", #"{"message":"Claude is waiting for your input","notification_type":"idle_prompt"}"#)
        // Claude's idle reminder is not a request: no attention item, no state change.
        #expect(o.attention == nil)
        #expect(o.newState == nil)
    }

    @Test func legacyNotificationWithoutType() {
        let o = parse("Notification", #"{"message":"Claude needs your permission to use Edit"}"#)
        #expect(o.attention?.kind == .permission)
    }

    @Test func workingEventsResolveAttention() {
        for e in ["UserPromptSubmit", "PostToolUse", "PreToolUse"] {
            let o = parse(e, #"{"tool_name":"Read","tool_input":{"file_path":"/a"}}"#)
            #expect(o.newState == .working, "\(e)")
            #expect(o.resolvesAttention, "\(e)")
            #expect(o.heavyCommand == nil)
        }
    }

    @Test func preToolUseBashCarriesCommand() {
        let o = parse("PreToolUse", #"{"tool_name":"Bash","tool_input":{"command":"xcodebuild -scheme App build","description":"build"}}"#)
        #expect(o.heavyCommand == "xcodebuild -scheme App build")
        #expect(HeavyCommandClassifier.kind(of: o.heavyCommand ?? "") == .xcodebuild)
    }

    /// The daemon holds these hooks and builds their cards and state (PermissionCards.swift): the
    /// parser must not raise a second, key-typing card for them.
    @Test func heldHooksAreLeftToTheDaemon() {
        for event in ["PermissionRequest", "Elicitation"] {
            let o = parse(event, #"""
            {"tool_name":"Bash","tool_input":{"command":"rm -rf build"},"permission_suggestions":[{"type":"addRules"}]}
            """#)
            #expect(o.isEmpty, "\(event)")
        }
    }

    @Test func stopUsesLastAssistantMessageField() {
        let o = parse("Stop", #"{"hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"All done."}"#)
        #expect(o.newState == .done)
        #expect(o.lastMessage == "All done.")
        #expect(o.resolvesAttention)
    }

    @Test func stopFallsBackToTranscriptTail() throws {
        let dir = tempDir()
        let path = dir.appending(path: "t.jsonl")
        let lines = [
            #"{"type":"user","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"First answer"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":"more"}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{}},{"type":"text","text":"Fixed the bug."}]}}"#,
            #"{"type":"system","content":"noise"}"#,
        ]
        try (String(repeating: "x", count: 300_000) + "\n" + lines.joined(separator: "\n")).write(to: path, atomically: true, encoding: .utf8)
        let o = parse("Stop", #"{"transcript_path":"\#(path.path)"}"#)
        #expect(o.lastMessage == "Fixed the bug.")
    }

    @Test func subagentStopDoesNotFinishSession() {
        #expect(parse("SubagentStop", "{}").newState == nil)
    }

    @Test func rateLimitFailure() {
        let o = parse("StopFailure", #"{"error":"rate_limit","error_message":"5-hour limit reached"}"#)
        #expect(o.newState == .rateLimited)
        #expect(o.attention?.kind == .limit)
    }

    @Test func sessionEndExits() {
        #expect(parse("SessionEnd", #"{"reason":"clear"}"#).newState == .exited)
    }

    @Test func statusLineUsage() {
        let o = parse("StatusLine", #"""
        {"session_id":"x","model":{"id":"claude-opus"},"rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1790000000},
         "seven_day":{"used_percentage":41,"resets_at":1790500000}}}
        """#)
        #expect(o.usage.count == 2)
        #expect(o.usage[0].windowLabel == "5h")
        #expect(abs((o.usage[0].fraction ?? 0) - 0.235) < 0.0001)
        #expect(o.usage[0].resetsAt == Date(timeIntervalSince1970: 1790000000))
        #expect(o.usage[1].windowLabel == "weekly")
        #expect(parse("StatusLine", #"{"session_id":"x"}"#).usage.isEmpty)
    }

    @Test func garbagePayloadIsHarmless() {
        #expect(parse("Notification", "not json") == .none)
        #expect(HookParser.parse(harnessID: "nope", event: "Stop", payload: "{}", session: session) == .none)
    }
}

@Suite struct HeavyClassifierTests {
    @Test func classifies() {
        #expect(HeavyCommandClassifier.kind(of: "cd app && ./gradlew assembleDebug") == .gradle)
        #expect(HeavyCommandClassifier.kind(of: "ffmpeg -i a.mov b.mp4") == .ffmpeg)
        #expect(HeavyCommandClassifier.kind(of: "swift build --target X") == .swiftBuild)
        #expect(HeavyCommandClassifier.kind(of: "xcodebuild archive -scheme A") == .archive)
        #expect(HeavyCommandClassifier.kind(of: "ls -la") == nil)
        #expect(HeavyCommandClassifier.kind(of: "git log --oneline") == nil)
    }
}

@Suite struct HookParserLimitWordingTests {
    @Test func claudeHitYourLimitIsALimit() {
        let o = HookParser.parse(harnessID: "claude", event: "StopFailure",
                                 payload: #"{"hook_event_name":"StopFailure","error":"You've hit your limit · resets 9:40pm"}"#,
                                 session: makeSession())
        #expect(o.newState == .rateLimited)
        #expect(o.attention?.kind == .limit)
    }
}
