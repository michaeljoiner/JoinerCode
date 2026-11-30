import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Reading prompts off the screen is the fallback for Claude sessions whose hooks report them: no
/// second card while a hook holds the prompt, and a card from the screen only when no hook came or
/// the hook was lost.
@Suite(.serialized) struct ScreenFallbackTests {
    /// Claude's permission dialog as the CLI prints it, then one key read and echoed back as GOT[key].
    static let dialog = #"printf ' Bash command\r\n npm test\r\n This command requires approval\r\n Do you want to proceed?\r\n \342\235\257 1. Yes\r\n   2. Yes, and do not ask again for: npm test\r\n   3. No\r\n Esc to cancel \302\267 Tab to amend\r\n'; stty -icanon -echo; k=$(dd bs=1 count=1 2>/dev/null); printf '\r\nGOT[%s]\r\n' "$k"; cat"#

    private func start(delay: String = "0.5") throws -> (Daemon, String, TestClient, Session) {
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", "sleep \(delay); " + Self.dialog]) }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        return (d, path, ctl, s)
    }

    private func screen(_ d: Daemon, _ sid: SessionID) -> String {
        d.queue.sync { String(decoding: d.live[sid]?.ring.contents() ?? Data(), as: UTF8.self) }
    }

    @Test func aMenuOnScreenAddsNoCardWhileAHookHoldsThePrompt() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: PermissionHookTests.bash)
        var raised: [Attention] = []
        // Long enough for the dialog to draw, settle, and for any grace to pass.
        _ = ctl.waitEvent(timeout: 2.6) { if case .attentionRaised(let a) = $0 { raised.append(a) }; return false }
        #expect(screen(d, s.id).contains("Do you want to proceed?"))
        #expect(raised.count == 1, "one card, the hook's: \(raised.map(\.title))")
        let a = try #require(raised.first)
        #expect(a.request?.tool == "Bash" && a.options.map(\.id) == ["allow", "always", "deny"], "the screen must not rewrite the hook's card")

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "allow", text: nil), id: "ans")
        _ = ctl.waitEvent { if case .reply("ans", _, _, _) = $0 { return true }; return false }
        #expect(hook.answer()?["permission"] != nil)
        Thread.sleep(forTimeInterval: 0.5)
        #expect(!screen(d, s.id).contains("GOT["), "the answer went through the hook, not as a key at the menu")
    }

    @Test func withoutItsHookTheScreenGetsACardAfterTheGraceAndAnswersWithKeys() throws {
        let (d, path, ctl, s) = try start(delay: "0.4")
        defer { d.stop() }
        // The session's hooks report prompts, but this prompt's hook never arrives (the daemon was
        // away when it ran, say).
        try sendPlainHook(path, "SessionStart", s.id, "{}", prompts: true)
        Thread.sleep(forTimeInterval: 1.2)
        #expect(screen(d, s.id).contains("Do you want to proceed?"))
        #expect(d.queue.sync { d.attention.isEmpty }, "inside the grace the screen is not believed yet")
        var raised: Attention?
        _ = ctl.waitEvent(timeout: 4) { if case .attentionRaised(let a) = $0, a.kind == .permission { raised = a; return true }; return false }
        let a = try #require(raised)
        #expect(a.request == nil && a.title == "Do you want to proceed?")
        #expect(a.options.map(\.role) == [.allow, .allowAlways, .deny])

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "yes")
        _ = ctl.waitEvent { if case .reply("yes", _, _, _) = $0 { return true }; return false }
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = att.readBytes { String(decoding: $0, as: UTF8.self).contains("GOT[") }
        #expect(String(decoding: out, as: UTF8.self).contains("GOT[1]"))
    }

    /// Claude's folder trust question keeps its own card and keys (no hook runs before the folder is
    /// trusted). Found live with 2.1.326: the answer moved the cursor but its Return never arrived.
    @Test func theTrustCardsAnswerTypesTheArrowAndTheReturn() throws {
        let trust = #"printf ' Accessing workspace:\r\n\r\n /tmp/proj\r\n\r\n Quick safety check: Is this a project you created or one you trust?\r\n\r\n \342\235\257 No, exit\r\n   Yes, I trust this folder\r\n\r\n Enter to confirm \302\267 Esc to cancel\r\n'; stty -icanon -echo; k=$(dd bs=1 count=4 2>/dev/null); printf '\r\nGOT[%s]\r\n' "$k" | tr '\033' 'E'; cat"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", trust]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.sessionID == s.id { raised = a; return true }; return false }
        let a = try #require(raised)
        #expect(a.title == "Trust this folder?" && a.request == nil)
        Thread.sleep(forTimeInterval: 0.5)   // the menu is drawn and the reader is waiting for keys
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "yes", text: nil), id: "trust")
        _ = ctl.waitEvent { if case .reply("trust", _, _, _) = $0 { return true }; return false }
        // Down then Return: four bytes. The reader only prints once all four have come.
        let att = try TestClient(path: path)
        UnixSocket.writeAll(att.fd, Data("{\"attach\":\"\(s.id)\",\"cols\":80,\"rows\":24}\n".utf8))
        let out = att.readBytes(timeout: 4) { String(decoding: $0, as: UTF8.self).contains("GOT[") }
        #expect(String(decoding: out, as: UTF8.self).contains("GOT[E[B"), "the Return after the arrow was dropped")
    }

    @Test func aLostHookHandsThePromptToTheScreenCard() throws {
        let (d, path, ctl, s) = try start(delay: "0.2")
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: PermissionHookTests.bash)
        var first: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0 { first = a; return true }; return false }
        let held = try #require(first)
        Thread.sleep(forTimeInterval: 0.8)   // the dialog is up
        hook.close()                         // Claude gave up on the hook; its dialog stays
        var gone = false
        var fallback: Attention?
        _ = ctl.waitEvent(timeout: 5) { e in
            if case .attentionResolved(let id, _) = e, id == held.id { gone = true }
            if case .attentionRaised(let a) = e, a.id != held.id { fallback = a; return true }
            return false
        }
        #expect(gone)
        let a = try #require(fallback, "the dialog still on screen gets the screen's card")
        #expect(a.request == nil && a.options.first?.id == "s0" && a.title == "Do you want to proceed?")
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)
    }
}
