import Foundation

/// What an agent's PTY says its terminal is. The Mac app shows every agent in a Ghostty surface, so
/// agents are told so: Claude Code only sends OSC 777 notifications, progress reports and terminal
/// images to terminals it recognizes, and it recognizes them by `TERM_PROGRAM`.
///
/// `TERM` stays `xterm-256color` unless the `xterm-ghostty` terminfo entry is where any program will
/// find it. Naming a terminal type with no entry breaks every curses program in the session, and the
/// phones' terminals and plain `joiner attach` render the xterm sequences either way.
enum TerminalIdentity {
    static let program = "ghostty"
    /// The Ghostty release the app's terminal engine is built from (`GHOSTTY_REF` in
    /// Vendor/libghostty-spm/ENGINE; a test keeps the two in step).
    static let programVersion = "1.4.0"
    static let fallbackTerm = "xterm-256color"
    static let ghosttyTerm = "xterm-ghostty"

    /// Sets the terminal variables on an agent's environment. `fileExists` is injected for tests.
    static func apply(to env: inout [String: String], home: String = NSHomeDirectory(),
                      fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        env["TERM_PROGRAM"] = program
        env["TERM_PROGRAM_VERSION"] = programVersion
        env["COLORTERM"] = "truecolor"
        env["TERM"] = terminfoDirectories(env: env, home: home).contains { hasGhosttyEntry($0, fileExists) } ? ghosttyTerm : fallbackTerm
    }

    /// Where ncurses looks for an entry, in its order: `TERMINFO`, the user's own folder,
    /// `TERMINFO_DIRS`, then the system's.
    static func terminfoDirectories(env: [String: String], home: String) -> [String] {
        var dirs: [String] = []
        if let t = env["TERMINFO"], !t.isEmpty { dirs.append(t) }
        dirs.append(home + "/.terminfo")
        dirs += (env["TERMINFO_DIRS"] ?? "").split(separator: ":").map(String.init)
        dirs.append("/usr/share/terminfo")
        return dirs
    }

    /// Entries sit under their first letter, written as a letter or (on macOS) as its hex code.
    private static func hasGhosttyEntry(_ dir: String, _ fileExists: (String) -> Bool) -> Bool {
        fileExists("\(dir)/78/\(ghosttyTerm)") || fileExists("\(dir)/x/\(ghosttyTerm)")
    }
}
