import Testing
import Foundation
@testable import JoinerCore

/// `joiner hook` on a hook the daemon holds: what it prints for each answer line, in the exact shapes
/// Claude Code 2.1.326 takes, and that everything else prints nothing (the dialog stays, nothing is denied).
@Suite struct HeldHookTests {
    static func object(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    static func printed(_ event: String, _ answer: String) -> NSDictionary? {
        HeldHook.stdout(event: event, answer: object(answer)).map { NSDictionary(dictionary: object(String(decoding: $0, as: UTF8.self))) }
    }

    static func expected(_ json: String) -> NSDictionary { NSDictionary(dictionary: object(json)) }

    /// Runs the conversation over scripted daemon lines; nil stands for a timeout or a closed connection.
    static func run(_ event: String = "PermissionRequest", lines: [String?]) -> (out: Data?, waits: [TimeInterval]) {
        var left = lines[...]
        var waits: [TimeInterval] = []
        let out = HeldHook.output(event: event, ackTimeout: 1.5, answerTimeout: 595, now: { Date(timeIntervalSince1970: 0) }) { wait in
            waits.append(wait)
            guard let next = left.popFirst() else { return nil }
            return next.map(object)
        }
        return (out, waits)
    }

    // MARK: Output shapes

    @Test func allowIsClaudesAllow() {
        #expect(Self.printed("PermissionRequest", #"{"permission":{"behavior":"allow"}}"#)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#))
    }

    @Test func allowCarriesUpdatedInputAndPermissions() {
        let answer = #"{"permission":{"behavior":"allow","updatedInput":{"questions":[{"question":"Which framework?"}],"answers":{"Which framework?":"React"}},"updatedPermissions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm -rf node_modules"}],"behavior":"allow","destination":"localSettings"}]}}"#
        #expect(Self.printed("PermissionRequest", answer)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedInput":{"questions":[{"question":"Which framework?"}],"answers":{"Which framework?":"React"}},"updatedPermissions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm -rf node_modules"}],"behavior":"allow","destination":"localSettings"}]}}}"#))
    }

    @Test func denyHasItsMessageAndInterruptOnlyWhenAsked() {
        #expect(Self.printed("PermissionRequest", #"{"permission":{"behavior":"deny","message":"Not now"}}"#)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Not now"}}}"#))
        #expect(Self.printed("PermissionRequest", #"{"permission":{"behavior":"deny","message":"Stop","interrupt":true,"updatedInput":{"x":1}}}"#)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Stop","interrupt":true}}}"#))
    }

    @Test func elicitationAnswersAreClaudesActions() {
        #expect(Self.printed("Elicitation", #"{"elicitation":{"action":"accept","content":{"username":"alice"}}}"#)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"Elicitation","action":"accept","content":{"username":"alice"}}}"#))
        #expect(Self.printed("Elicitation", #"{"elicitation":{"action":"decline"}}"#)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"Elicitation","action":"decline"}}"#))
        #expect(Self.printed("Elicitation", #"{"elicitation":{"action":"cancel"}}"#)
                == Self.expected(#"{"hookSpecificOutput":{"hookEventName":"Elicitation","action":"cancel"}}"#))
        // Accepting needs the values; without them the dialog stays.
        #expect(Self.printed("Elicitation", #"{"elicitation":{"action":"accept"}}"#) == nil)
    }

    @Test func anythingElsePrintsNothing() {
        for answer in [#"{"release":1}"#, "{}", #"{"permission":{"behavior":"ask"}}"#, #"{"permission":{"behavior":"ALLOW"}}"#,
                       #"{"permission":"allow"}"#, #"{"decision":"allow"}"#, #"{"decision":"deny","reason":"x"}"#,
                       #"{"elicitation":{"action":"accept","content":{}}}"#, #"{"permission":{}}"#] {
            #expect(HeldHook.stdout(event: "PermissionRequest", answer: Self.object(answer)) == nil, "\(answer)")
        }
        // An answer for another kind of hook, and events that are never held.
        #expect(HeldHook.stdout(event: "Elicitation", answer: Self.object(#"{"permission":{"behavior":"allow"}}"#)) == nil)
        #expect(HeldHook.stdout(event: "PreToolUse", answer: Self.object(#"{"permission":{"behavior":"allow"}}"#)) == nil)
        #expect(HeldHook.events == ["PermissionRequest", "Elicitation"])
    }

    // MARK: The conversation

    @Test func anAnswerAfterTheAckIsPrinted() {
        let r = Self.run(lines: [#"{"ack":1}"#, #"{"permission":{"behavior":"allow"}}"#])
        #expect(r.out != nil)
        // The ack gets a moment; the answer gets almost all of Claude's 600 s.
        #expect(r.waits == [1.5, 595])
    }

    @Test func failsOpenWhenTheDaemonSaysNothing() {
        // No acknowledgement: the daemon is wedged or gone.
        #expect(Self.run(lines: [nil]).out == nil)
        // Acknowledged, then the connection ended or the wait ran out.
        #expect(Self.run(lines: [#"{"ack":1}"#, nil]).out == nil)
        // Acknowledged, then released, garbage, or an answer this build doesn't know.
        #expect(Self.run(lines: [#"{"ack":1}"#, #"{"release":1}"#]).out == nil)
        #expect(Self.run(lines: [#"{"ack":1}"#, "not json"]).out == nil)
        #expect(Self.run(lines: [#"{"ack":1}"#, #"{"permission":{"behavior":"later"}}"#]).out == nil)
        #expect(Self.run(lines: []).out == nil)
    }

    @Test func anAnswerThatComesInPlaceOfTheAckCounts() {
        #expect(Self.run(lines: [#"{"permission":{"behavior":"deny","message":"No"}}"#]).out != nil)
        #expect(Self.run(lines: [#"{"ack":1,"permission":{"behavior":"allow"}}"#]).out != nil)
        #expect(Self.run("Elicitation", lines: [#"{"ack":1}"#, #"{"ack":1}"#, #"{"elicitation":{"action":"decline"}}"#]).out != nil)
    }

    @Test func theWaitNeverOutlastsClaudesTimeout() {
        var clock = Date(timeIntervalSince1970: 0)
        var waits: [TimeInterval] = []
        let out = HeldHook.output(event: "PermissionRequest", ackTimeout: 1.5, answerTimeout: 595, now: { clock }) { wait in
            waits.append(wait)
            clock.addTimeInterval(waits.count == 1 ? 0.01 : 400)
            return ["ack": 1]
        }
        #expect(out == nil)
        // Repeated acks don't extend it: 595 s in all after the first line.
        #expect(waits.count == 3 && waits[1] == 595 && waits[2] == 195)
    }
}
