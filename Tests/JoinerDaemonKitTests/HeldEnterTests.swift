import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Keystrokes and what a terminal sends by itself.
@Suite struct TerminalReportsTests {
    @Test func reportsAreNotTyping() {
        let reports = [
            "\u{1b}[I", "\u{1b}[O",                         // focus in and out
            "\u{1b}[<0;12;5M", "\u{1b}[<64;3;3m",           // SGR mouse
            "\u{1b}[M !!",                                  // X10 mouse
            "\u{1b}[?62;22c", "\u{1b}[>1;10;0c",            // device attributes
            "\u{1b}[?2004;1$y", "\u{1b}[?1u", "\u{1b}[0n", "\u{1b}[12;40R", "\u{1b}[8;24;80t",
            "\u{1b}]11;rgb:0000/0000/0000\u{07}", "\u{1b}]10;rgb:ffff/ffff/ffff\u{1b}\\",
            "\u{1b}P>|ghostty 1.4\u{1b}\\",
            "\u{1b}[I\u{1b}[<35;1;1M\u{1b}[O",              // several at once
            "",
        ]
        for r in reports { #expect(!TerminalReports.containsTyping(Data(r.utf8)), "\(r.debugDescription)") }
    }

    @Test func keysAreTyping() {
        let keys = ["a", "\r", "\u{7f}", "\u{1b}", "\u{1b}[A", "\u{1b}[1;5R", "\u{1b}[13;5u", "\u{1b}[200~hi\u{1b}[201~",
                    "\u{1b}[Ix", "\u{1b}[", "\u{1b}]11;rgb:0", "\u{1b}b"]
        for k in keys { #expect(TerminalReports.containsTyping(Data(k.utf8)), "\(k.debugDescription)") }
    }
}

/// A pasted message's Enter: sent, held while something has the screen, or dropped when a person types.
@Suite struct HeldEnterVerdictTests {
    let at = Date(timeIntervalSince1970: 0)

    @Test func verdicts() {
        let pasted = Daemon.KeyEpoch(counter: 3, typedAt: at, state: .working, attention: [:])
        func v(_ now: Daemon.KeyEpoch, menu: Bool = false) -> HeldEnter.Verdict {
            HeldEnter.verdict(pasted: pasted, now: now, menuOnScreen: menu)
        }
        // Turn boundaries, and notifications, keep it.
        for state in [SessionState.working, .done, .ready, .starting] {
            #expect(v(Daemon.KeyEpoch(counter: 9, typedAt: at, state: state, attention: [:])) == .send, "\(state)")
        }
        #expect(v(Daemon.KeyEpoch(counter: 3, typedAt: at, state: .done, attention: ["n": .idle])) == .send)
        // Someone typing drops it, even with a card open.
        let typed = v(Daemon.KeyEpoch(counter: 3, typedAt: at.addingTimeInterval(1), state: .needsInput, attention: ["c": .permission]))
        guard case .drop(let why) = typed else { Issue.record("\(typed)"); return }
        #expect(why.contains("typed at"))
        // A card, a prompt on screen or a stopped agent hold it, and say what moved.
        let card = v(Daemon.KeyEpoch(counter: 4, typedAt: at, state: .needsInput, attention: ["card1234": .permission]))
        guard case .hold(let reason) = card else { Issue.record("\(card)"); return }
        #expect(reason.contains("cards [] -> [permission card1234]") && reason.contains("state working -> needsInput")
                && reason.contains("hooks 3 -> 4") && !reason.contains("typed at"))
        if case .send = v(Daemon.KeyEpoch(counter: 3, typedAt: at, state: .working, attention: [:]), menu: true) { Issue.record("menu") }
        for state in [SessionState.needsInput, .error, .rateLimited, .exited, .waitingForResources] {
            if case .send = v(Daemon.KeyEpoch(counter: 3, typedAt: at, state: state, attention: [:])) { Issue.record("\(state)") }
        }
        if case .send = v(Daemon.KeyEpoch(counter: 3, typedAt: at, state: nil, attention: [:])) { Issue.record("no state") }
    }
}

/// End to end against `cat`, which prints a line back only once its Enter arrives.
@Suite(.serialized) struct HeldEnterDaemonTests {
    private func start() throws -> (Daemon, String, TestClient, Session) {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        try sendPlainHook(path, "Stop", s.id, "{}", prompts: true)
        _ = ctl.waitEvent { if case .turnMarker = $0 { return true }; return false }
        return (d, path, ctl, s)
    }

    private func echoes(_ d: Daemon, _ s: Session, _ word: String) -> Int {
        d.queue.sync { String(decoding: d.live[s.id]?.ring.contents() ?? Data(), as: UTF8.self) }.components(separatedBy: word).count - 1
    }

    private func message(_ ctl: TestClient, _ sid: String, _ text: String, id: String) -> String? {
        ctl.send(.message(sessionID: sid, text: text), id: id)
        var payload: String?
        _ = ctl.waitEvent { if case .reply(let r, _, _, let p) = $0, r == id { payload = p; return true }; return false }
        return payload
    }

    /// Opens a permission card the way a screen or status prompt does, without a hook holding it.
    private func openCard(_ d: Daemon, _ s: Session) -> AttentionID {
        d.queue.sync {
            let a = Attention(sessionID: s.id, kind: .permission, title: "Run this?")
            d.raise(a)
            return a.id
        }
    }

    /// Found live: the Mac message box gives the terminal the keyboard back right after a send, and
    /// the terminal's focus report counted as typing, so the Enter was dropped.
    @Test func terminalReportsAfterThePasteDoNotCostTheEnter() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        Thread.sleep(forTimeInterval: 0.2)
        #expect(message(ctl, s.id, "alpha", id: "m1") != nil)
        UnixSocket.writeAll(att.fd, Data("\u{1b}[I\u{1b}[<35;4;4M".utf8))
        Thread.sleep(forTimeInterval: 0.6)
        #expect(echoes(d, s, "alpha") == 2, "the Enter after the paste was dropped")
        #expect(d.queue.sync { d.status.sessions[s.id]?.heldEnter == nil })
    }

    @Test func aCardThatClosesGetsTheEnterAfterward() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        #expect(message(ctl, s.id, "bravo", id: "m1") != nil)
        let card = openCard(d, s)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(echoes(d, s, "bravo") == 1, "Enter would have answered the card")
        #expect(d.queue.sync { d.status.sessions[s.id]?.heldEnter != nil })
        d.queue.sync { d.resolveAttention(card, by: .mac) }
        // The next report from the agent finds it back at its composer.
        try sendPlainHook(path, "StatusLine", s.id, "{}", prompts: true)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(echoes(d, s, "bravo") == 2, "the held Enter never went")
        #expect(d.queue.sync { d.status.sessions[s.id]?.heldEnter == nil })
    }

    @Test func aPersonTypingDropsTheHeldEnter() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        #expect(message(ctl, s.id, "charlie", id: "m1") != nil)
        let card = openCard(d, s)
        Thread.sleep(forTimeInterval: 0.4)
        ctl.send(.sendInput(sessionID: s.id, text: "x"), id: "k")
        _ = ctl.waitEvent { if case .reply("k", _, _, _) = $0 { return true }; return false }
        d.queue.sync { d.resolveAttention(card, by: .mac) }
        try sendPlainHook(path, "StatusLine", s.id, "{}", prompts: true)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(echoes(d, s, "charlie") == 1, "Enter went in after the person started editing")
        #expect(d.queue.sync { d.status.sessions[s.id]?.heldEnter == nil })
    }

    @Test func aMenuStillOpenNeverGetsTheEnter() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        #expect(message(ctl, s.id, "delta", id: "m1") != nil)
        let hook = try HeldHookClient(path: path, session: s.id, payload: PermissionHookTests.bash)
        defer { hook.close() }
        Thread.sleep(forTimeInterval: 0.4)
        // Reports keep coming while the approval dialog is up.
        for _ in 0..<3 { try sendPlainHook(path, "StatusLine", s.id, "{}", prompts: true) }
        let card = openCard(d, s)
        try sendPlainHook(path, "StatusLine", s.id, "{}", prompts: true)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(echoes(d, s, "delta") == 1, "Enter would have answered the dialog")
        #expect(d.queue.sync { d.status.sessions[s.id]?.heldEnter != nil })
        d.queue.sync { d.resolveAttention(card, by: .mac) }
    }

    @Test func aHeldEnterExpiresAndTheMessageIsNotDelivered() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        d.queue.sync { d.enterHoldLimit = 0.4 }
        let payload = try #require(message(ctl, s.id, "foxtrot", id: "m1"))
        let id = try #require(ReadableFeedMerge.deliveryID(reply: payload))
        let card = openCard(d, s)
        var gone: MessageDelivery?
        _ = ctl.waitEvent(timeout: 3) { if case .messageDelivery(let x) = $0, x.id == id, x.state == .notDelivered { gone = x; return true }; return false }
        #expect(gone?.reason == DeliveryTracker.notTakenReason)
        #expect(d.queue.sync { d.status.sessions[s.id]?.heldEnter == nil })
        // Once dropped, the card closing doesn't bring it back.
        d.queue.sync { d.resolveAttention(card, by: .mac) }
        try sendPlainHook(path, "StatusLine", s.id, "{}", prompts: true)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(echoes(d, s, "foxtrot") == 1)
    }
}
