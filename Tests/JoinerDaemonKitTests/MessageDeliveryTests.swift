import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Matching a sent message to the prompt Claude Code reports (UserPromptSubmit), and what becomes of
/// messages nothing reports.
@Suite struct DeliveryMatchingTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func textIsComparedLineByLineWithWhitespaceNormalized() {
        #expect(DeliveryText.lines("  fix   the\tlogin bug \n\n  then run   tests  ") == ["fix the login bug", "then run tests"])
        #expect(DeliveryText.lines("") == [])
        // Claude swaps a pasted picture for a marker and wraps long pastes in its own lines.
        #expect(DeliveryText.lines("look at this [Image #1] please") == ["look at this please"])
        #expect(DeliveryText.lines("<pasted_content id=\"1\">\nline one\nline two\n</pasted_content id=\"1\">\nwhat is this?")
                == ["line one", "line two", "what is this?"])
    }

    @Test func aPromptWithTheSameTextDeliversTheMessage() {
        var t = DeliveryTracker()
        let d = t.add(text: "fix the login bug", sessionID: "s", now: t0)
        #expect(d.state == .sending && t.hasSending("s"))
        // Another session's prompt, and other text, deliver nothing.
        #expect(t.promptSubmitted("fix the login bug", promptID: "p0", sessionID: "other", now: t0).isEmpty)
        #expect(t.promptSubmitted("fix the logout bug", promptID: "p0", sessionID: "s", now: t0).isEmpty)
        #expect(t.promptSubmitted("please fix the login bug now", promptID: "p0", sessionID: "s", now: t0).isEmpty)
        let done = t.promptSubmitted(" fix  the login bug\n", promptID: "p1", sessionID: "s", now: t0.addingTimeInterval(1))
        #expect(done.map(\.id) == [d.id])
        #expect(done.first?.state == .delivered && done.first?.promptID == "p1" && done.first?.updatedAt == t0.addingTimeInterval(1))
        #expect(!t.hasSending("s"))
        // Reported once: the same prompt again delivers nothing new.
        #expect(t.promptSubmitted("fix the login bug", promptID: "p2", sessionID: "s", now: t0).isEmpty)
    }

    @Test func attachedPicturesDoNotBreakTheMatch() {
        var t = DeliveryTracker()
        let path = "/Users/me/Library/Application\\ Support/JoinerCode/attachments/shot.png"
        let withText = t.add(text: "what is wrong here? \(path)", sessionID: "s", now: t0)
        // Claude replaced the path with its marker.
        #expect(t.promptSubmitted("what is wrong here? [Image #1]", promptID: "p1", sessionID: "s", now: t0).map(\.id) == [withText.id])

        // Or kept the path as text.
        let kept = t.add(text: "and this one \(path)", sessionID: "s", now: t0)
        #expect(t.promptSubmitted("and this one \(path)", promptID: "p2", sessionID: "s", now: t0).map(\.id) == [kept.id])

        // A message that is only a picture has no text to compare: the marker or the file's name stands for it.
        let only = t.add(text: path, sessionID: "s", now: t0)
        #expect(t.promptSubmitted("something else entirely", promptID: "p3", sessionID: "s", now: t0).isEmpty)
        #expect(t.promptSubmitted("[Image #2]", promptID: "p4", sessionID: "s", now: t0).map(\.id) == [only.id])
    }

    @Test func onePromptCanCarrySeveralMessagesAndEachUsesItsOwnLines() {
        var t = DeliveryTracker()
        let a = t.add(text: "yes", sessionID: "s", now: t0)
        let b = t.add(text: "yes", sessionID: "s", now: t0.addingTimeInterval(1))
        let c = t.add(text: "also update\nthe changelog", sessionID: "s", now: t0.addingTimeInterval(2))
        // The daemon types queued messages in one paste, blank line between; one "yes" is in it.
        let first = t.promptSubmitted("yes\n\nalso update\nthe changelog", promptID: "p1", sessionID: "s", now: t0)
        #expect(first.map(\.id) == [a.id, c.id])
        #expect(t.promptSubmitted("yes", promptID: "p2", sessionID: "s", now: t0).map(\.id) == [b.id])
    }

    @Test func whatNoPromptReportsIsNotDelivered() {
        var t = DeliveryTracker()
        let early = t.add(text: "one", sessionID: "s", now: t0)
        let late = t.add(text: "two", sessionID: "s", now: t0.addingTimeInterval(20))
        _ = t.add(text: "elsewhere", sessionID: "other", now: t0)
        // Only what was sent by the time the idle wait began.
        let expired = t.expire(sessionID: "s", sentBy: t0.addingTimeInterval(5), reason: DeliveryTracker.notTakenReason, now: t0.addingTimeInterval(15))
        #expect(expired.map(\.id) == [early.id])
        #expect(expired.first?.state == .notDelivered && expired.first?.reason == DeliveryTracker.notTakenReason)
        #expect(t.hasSending("s") && t.hasSending("other"))
        // A late prompt doesn't bring it back.
        #expect(t.promptSubmitted("one", promptID: "p", sessionID: "s", now: t0).isEmpty)
        // The session ending settles the rest.
        let ended = t.expire(sessionID: "s", sentBy: .distantFuture, reason: DeliveryTracker.sessionEndedReason, now: t0.addingTimeInterval(30))
        #expect(ended.map(\.id) == [late.id])
    }

    @Test func snapshotsCarryWhatIsOnItsWayAndWhatSettledLately() {
        var t = DeliveryTracker()
        #expect(t.snapshot(now: t0) == nil)
        let a = t.add(text: "old", sessionID: "s", now: t0)
        _ = t.promptSubmitted("old", promptID: "p", sessionID: "s", now: t0)
        let b = t.add(text: "waiting", sessionID: "s", now: t0)
        #expect(t.snapshot(now: t0.addingTimeInterval(60))?.map(\.id) == [a.id, b.id])
        // Long settled: gone from snapshots, and dropped for good when the next message comes.
        let later = t0.addingTimeInterval(DeliveryTracker.settledKeep + 1)
        #expect(t.snapshot(now: later)?.map(\.id) == [b.id])
        _ = t.add(text: "new", sessionID: "s", now: later)
        #expect(!t.records.contains { $0.id == a.id })
        t.forget("s")
        #expect(t.records.isEmpty)
    }

    @Test func commandsTheTUIHandlesItselfAreNotFollowed() {
        #expect(DeliveryText.isFollowable("fix it"))
        #expect(DeliveryText.isFollowable("  2 + 2?"))
        for text in ["/compact", " /model opus", "! ls", "# remember this", "", "  \n"] {
            #expect(!DeliveryText.isFollowable(text), "\(text)")
        }
    }
}

/// The daemon end to end: `.message` is followed, hooks settle it, turns are marked.
@Suite(.serialized) struct MessageDeliveryDaemonTests {
    private func start() throws -> (Daemon, String, TestClient, Session) {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        return (d, path, ctl, s)
    }

    /// Sends a message and returns the reply's payload.
    private func message(_ ctl: TestClient, _ sid: String, _ text: String, id: String) -> String? {
        ctl.send(.message(sessionID: sid, text: text), id: id)
        var payload: String?
        _ = ctl.waitEvent { if case .reply(let r, _, _, let p) = $0, r == id { payload = p; return true }; return false }
        return payload
    }

    private func delivery(_ ctl: TestClient, _ id: String, _ state: MessageDeliveryState, timeout: TimeInterval = 5) -> MessageDelivery? {
        var out: MessageDelivery?
        _ = ctl.waitEvent(timeout: timeout) { if case .messageDelivery(let d) = $0, d.id == id, d.state == state { out = d; return true }; return false }
        return out
    }

    @Test func aMessageIsFollowedUntilClaudeReportsItsPrompt() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        // At its prompt, with hooks that report prompts.
        try sendPlainHook(path, "Stop", s.id, #"{"prompt_id":"p0"}"#, prompts: true)
        var ended: TurnMarker?
        _ = ctl.waitEvent { if case .turnMarker(let m) = $0 { ended = m; return true }; return false }
        #expect(ended?.kind == .end && ended?.promptID == "p0" && ended?.failed == nil && ended?.sessionID == s.id)

        let payload = try #require(message(ctl, s.id, "fix the login bug", id: "m1"))
        #expect(payload.contains(#""delivery":"typed""#))
        let id = try #require(ReadableFeedMerge.deliveryID(reply: payload))
        // Every client hears it is on its way (this one saw the event before or with the reply).
        #expect(d.queue.sync { d.deliveries.records.first?.state } == .sending)
        #expect(d.queue.sync { d.deliveryChecks[s.id] != nil }, "an idle agent with an unreported message is watched")

        try sendPlainHook(path, "UserPromptSubmit", s.id, #"{"prompt_id":"p1","prompt":"fix the login bug","session_id":"c"}"#, prompts: true)
        var started: TurnMarker?
        var delivered: MessageDelivery?
        _ = ctl.waitEvent { e in
            if case .turnMarker(let m) = e { started = m }
            if case .messageDelivery(let x) = e, x.id == id, x.state == .delivered { delivered = x }
            return started != nil && delivered != nil
        }
        #expect(started?.kind == .start && started?.promptID == "p1")
        #expect(delivered?.promptID == "p1" && delivered?.text == "fix the login bug")
        // Working now: nothing is left to watch, and no timer runs.
        #expect(d.queue.sync { d.deliveryChecks[s.id] == nil })

        // A reconnecting client still finds how it ended.
        let late = try TestClient(path: path)
        late.send(.hello(ClientHello(client: .ios, clientVersion: "t")))
        var snapshot: FullState?
        _ = late.waitEvent { if case .snapshot(let f) = $0 { snapshot = f; return true }; return false }
        #expect(snapshot?.deliveries?.first { $0.id == id }?.state == .delivered)
    }

    @Test func anIdleAgentThatNeverReportsItMeansNotDelivered() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        d.queue.sync { d.deliveryIdleTimeout = 0.4 }
        try sendPlainHook(path, "Stop", s.id, "{}", prompts: true)
        _ = ctl.waitEvent { if case .turnMarker = $0 { return true }; return false }
        let id = try #require(ReadableFeedMerge.deliveryID(reply: message(ctl, s.id, "are you there?", id: "m1")))
        let gone = try #require(delivery(ctl, id, .notDelivered))
        #expect(gone.reason == DeliveryTracker.notTakenReason && gone.promptID == nil)
        #expect(d.queue.sync { d.deliveryChecks.isEmpty }, "nothing left to wait for")
    }

    @Test func aWorkingAgentIsNotTimedAndTheSessionEndingSettlesIt() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        d.queue.sync { d.deliveryIdleTimeout = 0.2 }
        try sendPlainHook(path, "Stop", s.id, "{}", prompts: true)
        _ = ctl.waitEvent { if case .turnMarker = $0 { return true }; return false }
        let id = try #require(ReadableFeedMerge.deliveryID(reply: message(ctl, s.id, "one more thing", id: "m1")))
        // It starts working before the wait is over (someone typed at the keyboard): no verdict while it works.
        try sendPlainHook(path, "UserPromptSubmit", s.id, #"{"prompt_id":"p9","prompt":"typed at the keyboard"}"#)
        #expect(delivery(ctl, id, .notDelivered, timeout: 0.8) == nil)
        #expect(d.queue.sync { d.deliveries.records.first?.state } == .sending)
        ctl.send(.stopSession(id: s.id))
        #expect(delivery(ctl, id, .notDelivered)?.reason == DeliveryTracker.sessionEndedReason)
    }

    @Test func sessionsWithoutPromptHooksAndCommandsAreNotFollowed() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        // Hooks that don't say they report prompts (another launcher, an older shim).
        try sendPlainHook(path, "Stop", s.id, "{}")
        _ = ctl.waitEvent { if case .turnMarker = $0 { return true }; return false }
        #expect(message(ctl, s.id, "hello", id: "m1") == #"{"delivery":"typed"}"#)
        try sendPlainHook(path, "Stop", s.id, "{}", prompts: true)
        _ = ctl.waitEvent { if case .turnMarker = $0 { return true }; return false }
        #expect(message(ctl, s.id, "/compact", id: "m2") == #"{"delivery":"typed"}"#)
        #expect(d.queue.sync { d.deliveries.records.isEmpty })
    }

    /// Found live: a message sent in the instant a turn ended was pasted but its Enter was dropped,
    /// and it sat in the composer. A turn boundary must not cost the Enter; a card opening holds it.
    @Test func aTurnEndingUnderAMessageKeepsItsEnterAndACardOpeningHoldsIt() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        func echoes(_ word: String) -> Int {
            d.queue.sync { String(decoding: d.live[s.id]?.ring.contents() ?? Data(), as: UTF8.self) }.components(separatedBy: word).count - 1
        }
        try sendPlainHook(path, "Stop", s.id, "{}", prompts: true)
        _ = ctl.waitEvent { if case .turnMarker = $0 { return true }; return false }
        #expect(message(ctl, s.id, "alpha", id: "m1") != nil)
        // The turn's last report arrives between the paste and its Enter.
        try sendPlainHook(path, "Stop", s.id, "{}")
        Thread.sleep(forTimeInterval: 0.6)
        // `cat` prints the line back only once Enter arrives: the terminal's echo, then cat's own copy.
        #expect(echoes("alpha") == 2, "the Enter after the paste was dropped")

        #expect(message(ctl, s.id, "bravo", id: "m2") != nil)
        let hook = try HeldHookClient(path: path, session: s.id, payload: PermissionHookTests.bash)
        Thread.sleep(forTimeInterval: 0.6)
        #expect(echoes("bravo") == 1, "an approval dialog opened: Enter would have answered it")
        hook.close()
    }

    @Test func subagentHooksDoNotMarkTurns() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        try sendPlainHook(path, "Stop", s.id, #"{"agent_id":"a1","prompt_id":"p1"}"#)
        try sendPlainHook(path, "StopFailure", s.id, #"{"prompt_id":"p2","error":"overloaded"}"#)
        var markers: [TurnMarker] = []
        _ = ctl.waitEvent(timeout: 1) { if case .turnMarker(let m) = $0 { markers.append(m) }; return false }
        #expect(markers.count == 1)
        #expect(markers.first?.promptID == "p2" && markers.first?.kind == .end && markers.first?.failed == true)
    }
}
