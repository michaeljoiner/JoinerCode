import Foundation
import JoinerProtocol

/// Working or idle, read off the screen, for a TUI that reports neither: no hooks, no `OSC 7501`, no
/// event stream. OpenCode 2 in a terminal is one. Without this its first output marked it working and
/// nothing ever marked it idle, so every message to it (a coordinator's `message_send`, the phone's)
/// waited in the delivery queue for good while the sender was told it was sent.
enum ScreenStatus {
    /// Harnesses whose status comes from here.
    static let harnesses: Set<HarnessID> = ["opencode2"]
    /// While output streams, the screen is read at most this often (a turn starting).
    static let readEvery: TimeInterval = 0.5
    /// And once output has paused this long (a turn ending: the spinner stops).
    static let quiet: TimeInterval = 0.4
    /// Only the last rows hold the footer.
    static let footerRows = 4

    /// OpenCode 2 (beta-19271, 2026-12-14): during a turn the footer reads "esc interrupt" (one press in,
    /// "esc again to interrupt"); at its prompt it reads "shift+tab agents  ctrl+p commands" and has no
    /// interrupt hint. Nil when the screen shows neither (a dialog, a startup screen): no change.
    static func state(harness: HarnessID, lines: [String]) -> ProgramStatus.State? {
        guard harness == "opencode2" else { return nil }
        let footer = lines.reversed()
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(footerRows)
            .map { $0.lowercased() }
        if footer.contains(where: { $0.contains("esc interrupt") || $0.contains("to interrupt") }) { return .working }
        if footer.contains(where: { $0.contains("ctrl+p commands") }) { return .idle }
        return nil
    }
}

extension Daemon {
    /// From the output path: reads the screen now if it hasn't lately, and once more when output pauses.
    func screenStatusOnOutput(_ sid: SessionID) {
        guard let s = sessions[sid], s.chatMode != true, ScreenStatus.harnesses.contains(s.harnessID) else { return }
        let now = Date()
        var st = status.sessions[sid, default: SessionStatusState()]
        let readNow = now.timeIntervalSince(st.screenStatusReadAt) >= ScreenStatus.readEvery
        if readNow { st.screenStatusReadAt = now }
        let schedule = !st.screenStatusScheduled
        if schedule { st.screenStatusScheduled = true }
        status.sessions[sid] = st
        if readNow { readScreenStatus(sid) }
        if schedule {
            queue.asyncAfter(deadline: .now() + ScreenStatus.quiet) { [weak self] in self?.screenStatusQuietFire(sid) }
        }
    }

    private func screenStatusQuietFire(_ sid: SessionID) {
        let last = promptSync[sid]?.lastOutputAt ?? .distantPast
        let wait = ScreenStatus.quiet - Date().timeIntervalSince(last)
        if wait > 0.02 {
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.screenStatusQuietFire(sid) }
            return
        }
        status.sessions[sid]?.screenStatusScheduled = false
        readScreenStatus(sid)
    }

    /// Applies what the screen says as a status report, only when it changes, so a card a report
    /// resolved isn't resolved again by every redraw.
    private func readScreenStatus(_ sid: SessionID) {
        guard let l = live[sid], !l.exited, let m = l.model, let s = sessions[sid], s.state != .exited,
              let state = ScreenStatus.state(harness: s.harnessID, lines: m.screenText().components(separatedBy: "\n"))
        else { return }
        guard status.sessions[sid]?.screenStatus != state else { return }
        status.sessions[sid, default: SessionStatusState()].screenStatus = state
        // The report goes through the OSC path; its "first OSC 7501 status" line would mislead.
        if status.oscLogged.insert(sid).inserted { log("session \(sid): status read from the screen (\(s.harnessID))") }
        applyProgramStatus(ProgramStatus(state: state), sessionID: sid)
    }
}
