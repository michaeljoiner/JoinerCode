import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// What agents are told about their terminal, and the notifications they raise in it.
@Suite struct TerminalSignalsTests {
    static func osc(_ body: String, bel: Bool = true) -> Data { Data(("\u{1b}]" + body + (bel ? "\u{07}" : "\u{1b}\\")).utf8) }

    // MARK: Notifications (OSC 9, OSC 777)

    @Test func notificationsAreReadFromBothSequences() {
        var s = ProgramStatusScanner()
        #expect(s.feed(Self.osc("777;notify;Claude Code;Needs your approval")).isEmpty)
        #expect(s.takeNotifications() == [TerminalNotification(title: "Claude Code", body: "Needs your approval")])
        #expect(s.takeNotifications().isEmpty, "taken once")
        _ = s.feed(Self.osc("9;Build finished", bel: false))
        #expect(s.takeNotifications() == [TerminalNotification(title: nil, body: "Build finished")])
        // A body may hold semicolons; a title alone is the message.
        _ = s.feed(Self.osc("777;notify;Deploy;staging; then prod"))
        _ = s.feed(Self.osc("777;notify;Only this"))
        #expect(s.takeNotifications() == [TerminalNotification(title: "Deploy", body: "staging; then prod"),
                                          TerminalNotification(title: nil, body: "Only this")])
    }

    @Test func progressAndOtherSequencesAreNotNotifications() {
        var s = ProgramStatusScanner()
        // ConEmu progress (what Claude Code sends while it works), titles, links, kitty notifications, other 777 verbs.
        for body in ["9;4;1;50", "9;4;0", "9;12", "0;window title", "2;title", "8;;https://example.com", "99;i=1;hello",
                     "777;precmd", "777;notify", "9;", "7;file:///tmp"] {
            _ = s.feed(Self.osc(body))
        }
        #expect(s.takeNotifications().isEmpty)
    }

    @Test func statusReportsStillComeThroughBesideNotifications() {
        var s = ProgramStatusScanner()
        var bytes = Data("text ".utf8)
        bytes.append(Self.osc("777;notify;A;B"))
        bytes.append(Self.osc("7501;state=working"))
        bytes.append(Self.osc("9;C"))
        // Split anywhere, the result is the same.
        for cut in [1, 9, 20, bytes.count - 3] {
            var t = ProgramStatusScanner()
            let found = t.feed(bytes.prefix(cut)) + t.feed(bytes.suffix(from: cut))
            #expect(found.map(\.state) == [.working], "cut at \(cut)")
            #expect(t.takeNotifications().map(\.body) == ["B", "C"], "cut at \(cut)")
        }
        _ = s.feed(bytes)
        #expect(s.takeNotifications().count == 2)
    }

    @Test func notificationTextIsOneCappedLine() {
        #expect(TerminalNotification.parse(osc9: "line one\nline\ttwo\u{01}")?.body == "line one line two")
        let long = TerminalNotification.parse(osc9: String(repeating: "x", count: 2000))?.body ?? ""
        #expect(long.count == AgentNotification.textCap && long.hasSuffix("…"))
        #expect(TerminalNotification.parse(osc9: "   ") == nil)
        #expect(TerminalNotification.parse(osc777: "notify;;  ") == nil)
    }

    // MARK: Terminal identity

    @Test func agentsAreToldTheTerminalIsGhostty() {
        var env = ["TERM_PROGRAM": "Apple_Terminal", "TERM_PROGRAM_VERSION": "455", "TERM": "dumb", "PATH": "/usr/bin"]
        TerminalIdentity.apply(to: &env, home: "/Users/x") { _ in false }
        #expect(env["TERM_PROGRAM"] == "ghostty" && env["TERM_PROGRAM_VERSION"] == TerminalIdentity.programVersion)
        #expect(env["COLORTERM"] == "truecolor" && env["PATH"] == "/usr/bin")
        // No terminfo entry for Ghostty: the type every terminal that attaches understands.
        #expect(env["TERM"] == "xterm-256color")
    }

    @Test func termIsGhosttysOnlyWhereItsTerminfoEntryIsFound() {
        func term(_ env: [String: String], existing: Set<String>) -> String? {
            var e = env
            TerminalIdentity.apply(to: &e, home: "/Users/x") { existing.contains($0) }
            return e["TERM"]
        }
        #expect(term([:], existing: ["/Users/x/.terminfo/78/xterm-ghostty"]) == "xterm-ghostty")
        #expect(term([:], existing: ["/usr/share/terminfo/x/xterm-ghostty"]) == "xterm-ghostty")
        #expect(term(["TERMINFO": "/Applications/Ghostty.app/Contents/Resources/terminfo"],
                     existing: ["/Applications/Ghostty.app/Contents/Resources/terminfo/78/xterm-ghostty"]) == "xterm-ghostty")
        #expect(term(["TERMINFO_DIRS": "/opt/a:/opt/b"], existing: ["/opt/b/78/xterm-ghostty"]) == "xterm-ghostty")
        // In Ghostty's app bundle but not on this process's search path: programs wouldn't find it.
        #expect(term([:], existing: ["/Applications/Ghostty.app/Contents/Resources/terminfo/78/xterm-ghostty"]) == "xterm-256color")
        #expect(term(["TERMINFO": ""], existing: ["/78/xterm-ghostty"]) == "xterm-256color")
    }

    @Test func theVersionIsTheEnginesGhosttyRelease() throws {
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/libghostty-spm/ENGINE")
        let text = try String(contentsOf: engine, encoding: .utf8)
        let ref = try #require(text.split(separator: "\n").first { $0.hasPrefix("GHOSTTY_REF=") }).dropFirst("GHOSTTY_REF=".count)
        #expect(ref == "v" + TerminalIdentity.programVersion, "update TerminalIdentity.programVersion with the engine")
    }
}

@Suite(.serialized) struct TerminalSignalsDaemonTests {
    @Test func aSessionsProcessSeesGhosttyAndItsNotificationsReachClients() throws {
        let script = #"printf 'TP=%s TV=%s T=%s\r\n' "$TERM_PROGRAM" "$TERM_PROGRAM_VERSION" "$TERM"; sleep 0.3; printf '\033]777;notify;Claude Code;Needs your approval\007'; printf '\033]9;4;1;40\007'; printf '\033]777;notify;Claude Code;Needs your approval\007'; sleep 0.2; printf '\033]9;All done\033\\'; sleep 10"#
        let (d, path) = try makeDaemon { _ in ("/bin/sh", ["-c", script]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        var notes: [AgentNotification] = []
        _ = ctl.waitEvent(timeout: 3) { if case .agentNotification(let n) = $0 { notes.append(n) }; return notes.count == 2 }
        // The repeat inside a few seconds is dropped; progress is not a notification.
        #expect(notes.map(\.body) == ["Needs your approval", "All done"])
        #expect(notes.first?.title == "Claude Code" && notes.last?.title == nil)
        #expect(notes.allSatisfy { $0.sessionID == s.id })
        _ = ctl.waitEvent(timeout: 0.6) { if case .agentNotification(let n) = $0 { notes.append(n) }; return false }
        #expect(notes.count == 2)

        let shown = d.queue.sync { String(decoding: d.live[s.id]?.ring.contents() ?? Data(), as: UTF8.self) }
        #expect(shown.contains("TP=ghostty TV=\(TerminalIdentity.programVersion) T="), "\(shown.prefix(80))")
    }
}
