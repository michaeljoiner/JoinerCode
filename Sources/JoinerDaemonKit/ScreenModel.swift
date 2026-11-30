import Foundation

// A per-session model of the terminal screen, fed from PTY output. The daemon's default path is the
// raw ring plus `ScreenTracker` and `ProgramStatusScanner` (AttachReplay.swift, StatusOSC.swift). A
// `ScreenModel` is the alternative: one real VT per session (libghostty-vt, in GhosttyVTScreen.swift,
// the only file that touches its C API) that can hand a new terminal a compact snapshot of the
// visible screen and its modes instead of up to 512 KB of replayed bytes, and gives the status
// heuristics the screen's text without stripping escape codes.
//
// Off by default (see `ScreenModelConfig`). The ring stays the source for transcripts and for the
// fallback whenever a model is absent or fails.

/// What the daemon needs from a screen model. Not thread safe: callers use it on the daemon queue.
protocol ScreenModel: AnyObject {
    /// Feeds PTY output. Never fails; malformed input is the model's problem.
    func feed(_ data: Data)
    /// Follows the PTY's window size.
    func resize(cols: Int, rows: Int)
    /// VT bytes that repaint the visible screen and restore the input modes (alternate screen, mouse,
    /// bracketed paste, kitty keys, cursor, colours), for a terminal that just attached. Nil when
    /// the model cannot produce one; callers then fall back to ring replay.
    func attachSnapshot() -> Data?
    /// The visible screen as plain text, one line per row, trailing blanks trimmed.
    func screenText() -> String
    /// The newest root `OSC 7501` report, if the program sent one since the last `takeStatus()`.
    func takeStatus() -> ProgramStatus?
    /// Bytes of memory the model holds (for measurements and budgets).
    var memoryBytes: Int { get }
}

/// How the daemon runs screen models. Every session gets one for reading the screen (prompt cards,
/// PromptSync.swift); `JOINER_SCREEN_MODEL=off` turns that off. Attach snapshots in place of ring
/// replay stay opt-in (`JOINER_SCREEN_MODEL=vt`) until they carry scrollback.
enum ScreenModelConfig {
    static var enabled: Bool { ProcessInfo.processInfo.environment["JOINER_SCREEN_MODEL"] != "off" }
    static var snapshots: Bool { ProcessInfo.processInfo.environment["JOINER_SCREEN_MODEL"] == "vt" }

    /// A model for a new session, or nil when the feature is off or the engine failed to start.
    static func make(cols: Int, rows: Int) -> (any ScreenModel)? {
        guard enabled else { return nil }
        return VTScreenModel(cols: cols, rows: rows)
    }
}
